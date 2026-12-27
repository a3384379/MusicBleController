package com.example.playeragent.ble

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothStatusCodes
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import com.example.playeragent.diagnostics.RealtimeTrace
import com.example.playeragent.logging.LogConfig
import org.json.JSONObject
import java.util.ArrayDeque
import java.util.LinkedHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

internal class BleQueueTerminalCallbackGate {
    private val dispatched = AtomicBoolean(false)

    fun dispatch(
        post: ((() -> Unit) -> Unit),
        callback: (() -> Unit)?
    ): Boolean {
        if (!dispatched.compareAndSet(false, true)) {
            return false
        }
        callback?.let(post)
        return true
    }
}

data class NotifyTraceContext(
    val trackId: String? = null,
    val generation: Long? = null,
    val handoffId: String? = null,
    val triggerType: String? = null,
    val positionAnchorMs: Long? = null,
    val lineIndex: Int? = null,
    val wordTimingStatus: String? = null,
    val hasCurrentLyric: Boolean = false
)

internal class CommandResponseQuietWindows(
    private val quietWindowMs: Long
) {
    private val quietUntilMsByAddress = LinkedHashMap<String, Long>()

    /** Keep the first deadline so a command burst cannot extend the window forever. */
    fun reserve(deviceAddress: String, nowMs: Long): Long {
        if (deviceAddress.isBlank()) return 0L
        val existing = quietUntilMsByAddress[deviceAddress]
        if (existing != null && existing > nowMs) {
            return existing
        }
        return (nowMs + quietWindowMs).also {
            quietUntilMsByAddress[deviceAddress] = it
        }
    }

    fun remainingDelayMs(
        deviceAddress: String,
        packetType: String,
        nowMs: Long
    ): Long {
        if (!BleNotifyQueue.isCommandResponseSensitivePacket(packetType)) {
            return 0L
        }
        val quietUntilMs = quietUntilMsByAddress[deviceAddress] ?: return 0L
        if (quietUntilMs <= nowMs) {
            quietUntilMsByAddress.remove(deviceAddress)
            return 0L
        }
        return quietUntilMs - nowMs
    }

    fun remove(deviceAddress: String) {
        quietUntilMsByAddress.remove(deviceAddress)
    }

    fun clear() {
        quietUntilMsByAddress.clear()
    }
}

class BleNotifyQueue(
    private val serverProvider: () -> BluetoothGattServer?,
    private val characteristicProvider: () -> BluetoothGattCharacteristic?,
    private val logger: (String) -> Unit,
    private val localOnlyLogger: (String) -> Unit,
    private val verboseLogger: (String) -> Unit,
    private val packetSender: ((BluetoothDevice, ByteArray) -> Boolean)? = null,
    private val onNotifySuccess: (deviceAddress: String, type: String) -> Unit = { _, _ -> },
    private val onNotifyFailure: (
        deviceAddress: String,
        type: String,
        status: Int,
        reason: String
    ) -> Unit = { _, _, _, _ -> }
) {

    private val handlerThread = HandlerThread("BleNotifyQueue").apply { start() }
    private val handler = Handler(handlerThread.looper)
    private val jobs = ArrayDeque<SendJob>()
    private val linkProfiles = LinkedHashMap<String, SecondaryPacer>()
    private var secondaryMode = SecondaryPacer.Mode.OFF
    private var sendingLink: SecondaryPacer? = null
    private var submittedMs = 0L
    private var pacingWake: Runnable? = null
    private var wakeAt = Long.MAX_VALUE
    internal var pacingClock: () -> Long = SystemClock::elapsedRealtime

    internal var schedulePacing: (Runnable, Long) -> Unit = { task, delay -> handler.postDelayed(task, delay) }

    @Synchronized internal fun secondaryState(address: String) = linkProfiles[address]?.let {
        Triple(it.mode, it.disabledForEpoch, it.dueMs)
    }

    private fun newLink(mtu: Int) = SecondaryPacer(mtu, secondaryMode)
    private fun link(address: String) = linkProfiles.getOrPut(address) { newLink(DEFAULT_LINK_MTU) }

    internal fun setSecondaryMode(mode: SecondaryPacer.Mode) = runOnQueueThread {
        synchronized(this) {
            if (mode != secondaryMode) {
                secondaryMode = mode
                val now = pacingClock()
                for (entry in linkProfiles.entries) {
                    val old = entry.value
                    if (old.mtu != 185) continue
                    val next = newLink(old.mtu)
                    next.inheritGuard(old, now)
                    entry.setValue(next)
                }
                invalidateWake()
                handler.post { sendNextPacket() }
                localOnlyLogger("[SecondaryPacing] mode=$mode")
            }
        }
    }

    internal fun stopSecondaryPilot(address: String) = runOnQueueThread {
        synchronized(this) { linkProfiles[address]?.stop(pacingClock()) }
    }

    private fun invalidateWake() {
        pacingWake?.let(handler::removeCallbacks)
        pacingWake = null
        wakeAt = Long.MAX_VALUE
    }

    private fun wakeAtDeadline(now: Long, delay: Long) {
        if (wakeAt <= now + delay) return
        invalidateWake()
        val task = object : Runnable {
            override fun run() {
                synchronized(this@BleNotifyQueue) {
                    if (pacingWake !== this) return
                    pacingWake = null
                    wakeAt = Long.MAX_VALUE
                    sendNextPacket()
                }
            }
        }
        pacingWake = task
        wakeAt = now + delay
        schedulePacing(task, delay)
    }
    private val lastServedDeviceByPriority = LinkedHashMap<Priority, String>()
    private var activeJob: SendJob? = null
    private var activePacketIndex = 0
    private var activeJobStartedAtMs = 0L
    private var notificationInFlight = false
    private var interleavedPacketInFlight = false
    private var interleavedPacketType: String? = null
    private var interleavedDelayAfterMs = SHORT_MESSAGE_DELAY_MS
    private val latestInterleavedPackets = LinkedHashMap<String, InterleavedPacket>()
    private var lastInterleavedSavedLogAtMs = 0L
    private var lastInterleavedFlushedLogAtMs = 0L
    private var activeRequestId = 0L
    private var activeRequestType: String? = null
    private var notifyTimeoutRunnable: Runnable? = null
    private var drainingCancelledCallback = false
    private var drainingAddress: String? = null
    private var cancelledCallbackDrainRunnable: Runnable? = null
    private val commandResponseQuietWindows =
        CommandResponseQuietWindows(COMMAND_RESPONSE_QUIET_MS)
    private var activeNotifyStartedAtMs = 0L
    private var activeGattCallUs: Long? = null
    private var activeNotifyDeviceAddress: String? = null
    private var activeNotifyPacketType: String? = null
    private var activeNotifyTraceContext: NotifyTraceContext? = null

    fun resetLinkProfile(address: String, mtu: Int) {
        runOnQueueThread { resetLinkProfileOnQueue(address, mtu) }
    }

    @Synchronized
    private fun resetLinkProfileOnQueue(address: String, mtu: Int) {
        if (address.isBlank()) return
        commandResponseQuietWindows.remove(address)
        linkProfiles[address] = newLink(mtu)
        if (pacingWake != null) {
            invalidateWake()
            handler.post { sendNextPacket() }
        }
        localOnlyLogger("[BleLink] reset device=$address mtu=$mtu")
    }

    fun updateLinkMtu(address: String, mtu: Int) {
        runOnQueueThread { updateLinkMtuOnQueue(address, mtu) }
    }

    @Synchronized
    private fun updateLinkMtuOnQueue(address: String, mtu: Int) {
        if (address.isBlank() || mtu <= 0) return
        if (linkProfiles[address]?.mtu == mtu) return
        linkProfiles[address] = newLink(mtu)
        if (pacingWake != null) {
            invalidateWake()
            handler.post { sendNextPacket() }
        }
        localOnlyLogger("[BleLink] mtu device=$address mtu=$mtu pacing reset")
    }

    fun enqueueShort(
        device: BluetoothDevice,
        type: String,
        value: ByteArray,
        delayAfterMs: Long = SHORT_MESSAGE_DELAY_MS,
        traceContext: NotifyTraceContext? = null,
        shouldCancel: (() -> Boolean)? = null,
        firstSubmission: AtomicBoolean? = null,
        historyKey: HistoryResponseKey? = null,
        onComplete: (() -> Unit)? = null,
        onFailure: (() -> Unit)? = null
    ) {
        enqueueJob(
            SendJob(
                type = type,
                device = device,
                packets = listOf(
                    Packet(
                        type = type,
                        value = value,
                        delayAfterMs = delayAfterMs
                    )
                ),
                isLongJob = false,
                historyKey = historyKey,
                onComplete = onComplete, onFailure = onFailure,
                priority = if (type == "playHistoryError") priorityFor(type) else Priority.P0_REALTIME,
                firstSubmission = firstSubmission,
                shouldCancel = shouldCancel,
                traceContext = traceContext
            )
        )
    }

    /**
     * Gives the ATT write response a short radio window before the next notification packet.
     * Older Sony Bluetooth stacks can otherwise acknowledge sendResponse() locally while the
     * iOS client never receives its write callback during a dense album-art transfer.
     */
    fun onCommandWriteReceived(deviceAddress: String): Long? {
        val start = if (RealtimeTrace.enabled) SystemClock.elapsedRealtimeNanos() else 0L
        return synchronized(this) {
            // Sample at entry, before bookkeeping, without changing the monitor or quiet window.
            val waited = if (start == 0L) null else (SystemClock.elapsedRealtimeNanos() - start) / 1_000L
            reserveCommandResponseWindow(deviceAddress, SystemClock.elapsedRealtime())
            waited
        }
    }

    @Synchronized
    fun onCommandResponseSent(deviceAddress: String) {
        reserveCommandResponseWindow(deviceAddress, SystemClock.elapsedRealtime())
    }

    private fun reserveCommandResponseWindow(deviceAddress: String, nowMs: Long) {
        if (deviceAddress.isBlank()) return
        val quietUntilMs = commandResponseQuietWindows.reserve(deviceAddress, nowMs)
        if (!notificationInFlight && !drainingCancelledCallback) {
            handler.postDelayed(
                { sendNextPacket() },
                (quietUntilMs - nowMs).coerceAtLeast(0L)
            )
        }
    }

    @Synchronized
    fun onMediaGenerationChanged() {
        commandResponseQuietWindows.clear()
        handler.post { sendNextPacket() }
    }

    fun enqueueLongJob(
        type: String,
        device: BluetoothDevice,
        packets: List<Packet>,
        priority: Priority = priorityFor(type),
        maxSendDurationMs: Long? = null,
        shouldPause: (() -> Boolean)? = null,
        firstSubmission: AtomicBoolean? = null,
        shouldCancel: (() -> Boolean)? = null,
        onComplete: (() -> Unit)? = null,
        onFailure: (() -> Unit)? = null,
        traceContext: NotifyTraceContext? = null,
        secondaryTransferId: String? = null
    ) {
        if (packets.isEmpty()) {
            return
        }
        enqueueJob(
            SendJob(
                type = type,
                device = device,
                packets = packets,
                secondaryTransferId = secondaryTransferId,
                isLongJob = true,
                priority = priority,
                maxSendDurationMs = maxSendDurationMs,
                shouldPause = shouldPause,
                firstSubmission = firstSubmission,
                shouldCancel = shouldCancel,
                onComplete = onComplete,
                onFailure = onFailure,
                traceContext = traceContext
            )
        )
    }

    fun setLatestInterleavedShort(
        device: BluetoothDevice,
        type: String,
        value: ByteArray,
        delayAfterMs: Long = SHORT_MESSAGE_DELAY_MS,
        traceContext: NotifyTraceContext? = null
    ) {
        runOnQueueThread {
            setLatestInterleavedShortOnQueue(
                device,
                type,
                value,
                delayAfterMs,
                traceContext
            )
        }
    }

    @Synchronized
    private fun setLatestInterleavedShortOnQueue(
        device: BluetoothDevice,
        type: String,
        value: ByteArray,
        delayAfterMs: Long,
        traceContext: NotifyTraceContext?
    ) {
        latestInterleavedPackets[interleavedPacketKey(device.address, type)] = InterleavedPacket(
            device = device,
            packet = Packet(
                type = type,
                value = value,
                delayAfterMs = delayAfterMs
            ),
            traceContext = traceContext
        )
        RealtimeTrace.record(
            stage = "notifyEnqueued",
            payloadType = type,
            chunkCount = 1,
            result = "queued_interleaved",
            trackId = traceContext?.trackId,
            generation = traceContext?.generation,
            handoffId = traceContext?.handoffId,
            triggerType = traceContext?.triggerType,
            positionAnchorMs = traceContext?.positionAnchorMs,
            lineIndex = traceContext?.lineIndex,
            wordTimingStatus = traceContext?.wordTimingStatus
        )
        recordPlaybackSpecificTrace(
            stage = "playbackEnqueued",
            packetType = type,
            context = traceContext,
            result = "queued_interleaved"
        )
        if (type == "playbackState" && traceContext?.hasCurrentLyric == true) {
            recordContextTrace(
                stage = "lyricCurrentLineEnqueued",
                payloadType = "playbackState",
                context = traceContext,
                result = "queued_interleaved"
            )
        }
        logInterleavedEventThrottled(
            isSavedEvent = true,
            message = "[BleNotifyQueue] long job active, $type saved as latest"
        )
    }

    @Synchronized
    fun hasLongJobActiveOrQueued(deviceAddress: String? = null): Boolean {
        return activeJob?.let {
            it.isLongJob && (deviceAddress == null || it.device.address == deviceAddress)
        } == true || jobs.any {
            it.isLongJob && (deviceAddress == null || it.device.address == deviceAddress)
        }
    }

    @Synchronized
    fun hasJobTypeActiveOrQueued(type: String, deviceAddress: String? = null): Boolean {
        return activeJob?.let {
            it.type == type && (deviceAddress == null || it.device.address == deviceAddress)
        } == true || jobs.any {
            it.type == type && (deviceAddress == null || it.device.address == deviceAddress)
        }
    }

    fun cancelJobTypes(
        types: Set<String>,
        reason: String,
        deviceAddress: String? = null
    ) {
        runOnQueueThread { cancelJobTypesOnQueue(types, reason, deviceAddress) }
    }

    @Synchronized
    private fun cancelJobTypesOnQueue(
        types: Set<String>,
        reason: String,
        deviceAddress: String?
    ) {
        val matches: (SendJob) -> Boolean = { job ->
            job.type in types &&
                (deviceAddress == null || job.device.address == deviceAddress)
        }
        val removedJobs = jobs.filter(matches)
        jobs.removeAll(matches)
        latestInterleavedPackets.entries.removeAll { (_, packet) ->
            packet.packet.type in types &&
                (deviceAddress == null || packet.device.address == deviceAddress)
        }
        val current = activeJob
        val activeJobRemoved = current != null && matches(current)
        (removedJobs + listOfNotNull(current.takeIf { activeJobRemoved })).forEach { job ->
            RealtimeTrace.record(
                stage = "notifyCancelled",
                payloadType = job.type,
                queueWaitMs = (SystemClock.elapsedRealtime() - job.enqueuedAtMs).coerceAtLeast(0L),
                result = "cancelled",
                reason = reason
            )
        }
        if (activeJobRemoved) {
            invalidateWake()
            // Never clear the HandlerThread wholesale here: another device
            // may already have queued an enqueue/callback action. The stale
            // sendNext runnables are harmless and the active timeout is the
            // only callback that belongs to this cancelled notification.
            cancelNotifyTimeout()
        }
        removedJobs.forEach { failJob(it, reason) }
        if (activeJobRemoved && current != null) {
            failJob(current, reason)
            activeJob = null
            activePacketIndex = 0
            activeJobStartedAtMs = 0L
            interleavedPacketInFlight = false
            interleavedPacketType = null
            interleavedDelayAfterMs = SHORT_MESSAGE_DELAY_MS
        }
        if (removedJobs.isNotEmpty() || activeJobRemoved) {
            if (activeJobRemoved && notificationInFlight) {
                beginCancelledCallbackDrain("cancelled active notify")
            } else {
                handler.post { sendNextPacket() }
            }
        }
    }

    fun onNotificationSent(deviceAddress: String?, status: Int) {
        val entry = pacingClock()
        runOnQueueThread { onNotificationSentOnQueue(deviceAddress, status, entry) }
    }

    @Synchronized
    private fun onNotificationSentOnQueue(deviceAddress: String?, status: Int, entry: Long) {
        if (drainingCancelledCallback) {
            if (deviceAddress != null && drainingAddress != null && deviceAddress != drainingAddress) return
            logger("[BleNotifyQueue] ignored callback status=$status while draining cancelled notify")
            finishCancelledCallbackDrain()
            return
        }
        val job = activeJob ?: return
        if (!notificationInFlight) {
            return
        }
        val expectedAddress = activeNotifyDeviceAddress ?: job.device.address
        if (!deviceAddress.isNullOrBlank() && deviceAddress != expectedAddress) {
            logger(
                "[BleNotifyQueue] ignored callback from other device " +
                    "expected=$expectedAddress actual=$deviceAddress status=$status"
            )
            return
        }

        cancelNotifyTimeout()
        notificationInFlight = false
        val callbackAddress = deviceAddress
            ?.takeIf { it.isNotBlank() }
            ?: activeNotifyDeviceAddress
            ?: job.device.address
        val callbackNow = pacingClock()
        val submittedAt = submittedMs
        val matched = sendingLink?.takeIf { it === linkProfiles[callbackAddress] }
        val callbackType = activeNotifyPacketType
        val callbackTraceContext = activeNotifyTraceContext
        val callbackRttMs = if (activeNotifyStartedAtMs > 0L) {
            SystemClock.elapsedRealtime() - activeNotifyStartedAtMs
        } else {
            0L
        }
        RealtimeTrace.record(
            stage = "notifyCallback",
            gattCallUs = activeGattCallUs,
            payloadType = callbackType ?: job.type,
            processingMs = callbackRttMs,
            chunkIndex = activePacketIndex,
            chunkCount = job.packets.size,
            result = if (status == BluetoothGatt.GATT_SUCCESS) "success" else "failure",
            reason = if (status == BluetoothGatt.GATT_SUCCESS) null else "callback_failed",
            trackId = callbackTraceContext?.trackId,
            generation = callbackTraceContext?.generation,
            handoffId = callbackTraceContext?.handoffId,
            triggerType = callbackTraceContext?.triggerType,
            positionAnchorMs = callbackTraceContext?.positionAnchorMs,
            lineIndex = callbackTraceContext?.lineIndex,
            wordTimingStatus = callbackTraceContext?.wordTimingStatus
        )
        recordPlaybackSpecificTrace(
            stage = "playbackNotifyCallback",
            packetType = callbackType ?: job.type,
            context = callbackTraceContext,
            processingMs = callbackRttMs,
            result = if (status == BluetoothGatt.GATT_SUCCESS) "success" else "failure",
            reason = if (status == BluetoothGatt.GATT_SUCCESS) null else "callback_failed"
        )
        if (status == BluetoothGatt.GATT_SUCCESS &&
            callbackType == "playbackState" &&
            callbackTraceContext?.hasCurrentLyric == true
        ) {
            recordContextTrace(
                stage = "lyricCurrentLineSent",
                payloadType = "playbackState",
                context = callbackTraceContext,
                processingMs = callbackRttMs,
                result = "sent"
            )
        }
        if (callbackType == "albumArtOffer" && status == BluetoothGatt.GATT_SUCCESS) {
            RealtimeTrace.record(
                stage = "albumArtOfferSent",
                payloadType = "albumArtOffer",
                processingMs = callbackRttMs,
                result = "success"
            )
        }
        clearActiveNotifyMetrics()
        if (interleavedPacketInFlight) {
            val type = interleavedPacketType ?: callbackType ?: job.type
            interleavedPacketInFlight = false
            interleavedPacketType = null
            if (status == BluetoothGatt.GATT_SUCCESS) {
                dispatchNotifySuccess(callbackAddress, type)
                if (matched != null) recordAdaptiveSuccess(type, callbackAddress, callbackRttMs)
            } else {
                if (matched != null) recordAdaptiveFailure(type, callbackAddress)
                logger("[BleNotifyQueue] interleaved notify failed type=$type status=$status")
                dispatchNotifyFailure(callbackAddress, type, status, "callback_failed")
            }
            handler.postDelayed({ sendNextPacket() }, interleavedDelayAfterMs)
            interleavedDelayAfterMs = SHORT_MESSAGE_DELAY_MS
            return
        }
        val packet = job.packets.getOrNull(activePacketIndex)
        if (status != BluetoothGatt.GATT_SUCCESS) {
            val type = packet?.type ?: callbackType ?: job.type
            if (matched != null) recordAdaptiveFailure(type, callbackAddress)
            logger(
                "[BleNotifyQueue] notify failed " +
                    "type=$type status=$status"
            )
            dispatchNotifyFailure(callbackAddress, type, status, "callback_failed")
            abortActiveJob(job, "notify callback failed type=$type status=$status")
            return
        } else {
            dispatchNotifySuccess(callbackAddress, packet?.type ?: job.type)
            if (packet != null && matched != null) {
                val secondary = payloadKind(packet.type) == BleLinkProfile.PayloadKind.SECONDARY
                val wait = if (secondary && matched.enabled) {
                    matched.success(submittedAt, callbackNow)
                } else {
                    recordAdaptiveSuccess(packet.type, callbackAddress, callbackRttMs)
                    if (secondary && matched.mtu == 185) matched.reserve(callbackNow, packet.delayAfterMs)
                    packet.delayAfterMs
                }
                job.pacingStats?.record(
                    submittedAt, callbackNow, if (activePacketIndex < job.packets.lastIndex) wait else 0L,
                    matched.disabledForEpoch, entry
                )
            }
        }
        activePacketIndex += 1
        job.packetsSinceYield += 1
        if (packet != null && payloadKind(packet.type) == BleLinkProfile.PayloadKind.SECONDARY &&
            (matched == null || matched.mtu == 185)
        ) {
            if (matched == null) linkProfiles[callbackAddress]?.guardAfterChange(callbackNow)
            // P0 can use the next slot in every mode. Schedule just one wake
            // for an uninterrupted transfer, rather than draining twice per frame.
            val next = job.packets.getOrNull(activePacketIndex)
            if (matched != null && next != null &&
                payloadKind(next.type) == BleLinkProfile.PayloadKind.SECONDARY &&
                latestInterleavedPackets.isEmpty() && !shouldYieldToPendingJob(job)
            ) {
                val tick = pacingClock()
                val quiet = commandResponseQuietWindows.remainingDelayMs(
                    callbackAddress, next.type, SystemClock.elapsedRealtime()
                )
                if (quiet > 0) job.pacingStats?.quiet(tick, quiet)
                val delay = matched.remaining(tick, quiet)
                if (delay > 0L) {
                    wakeAtDeadline(tick, delay)
                    return
                }
            }
            handler.post { sendNextPacket() }
            return
        }
        val delay = packet?.let {
            adaptiveDelayFor(it, callbackAddress)
        } ?: SHORT_MESSAGE_DELAY_MS
        handler.postDelayed({ sendNextPacket() }, delay)
    }

    fun removeDevice(address: String) {
        runOnQueueThread { removeDeviceOnQueue(address) }
    }

    @Synchronized
    private fun removeDeviceOnQueue(address: String) {
        val removedJobs = jobs.filter { it.device.address == address }
        jobs.removeAll { it.device.address == address }
        latestInterleavedPackets.entries.removeAll { it.value.device.address == address }
        commandResponseQuietWindows.remove(address)
        linkProfiles.remove(address)
        invalidateWake()
        lastServedDeviceByPriority.entries.removeAll { it.value == address }
        val activeDeviceRemoved = activeJob?.device?.address == address ||
            activeNotifyDeviceAddress == address
        if (interleavedPacketInFlight && activeNotifyDeviceAddress == address) {
            interleavedPacketInFlight = false
            interleavedPacketType = null
            interleavedDelayAfterMs = SHORT_MESSAGE_DELAY_MS
        }
        if (activeDeviceRemoved) {
            cancelNotifyTimeout()
        }
        removedJobs.forEach { failJob(it, "device disconnected") }
        if (activeDeviceRemoved) {
            activeJob?.let { failJob(it, "device disconnected") }
            activeJob = null
            activePacketIndex = 0
        }
        if (notificationInFlight && activeDeviceRemoved) {
            beginCancelledCallbackDrain("device disconnected")
        } else {
            handler.post { sendNextPacket() }
        }
    }

    fun clearAllForDisconnect(reason: String) {
        runOnQueueThread { clearAllForDisconnectOnQueue(reason) }
    }

    @Synchronized
    private fun clearAllForDisconnectOnQueue(reason: String) {
        logger("[BleNotifyQueue] clear all reason=$reason")
        handler.removeCallbacksAndMessages(null)
        activeJob?.let { failJob(it, reason) }
        jobs.forEach { failJob(it, reason) }
        jobs.clear()
        latestInterleavedPackets.clear()
        linkProfiles.clear()
        invalidateWake()
        lastServedDeviceByPriority.clear()
        interleavedPacketInFlight = false
        interleavedPacketType = null
        interleavedDelayAfterMs = SHORT_MESSAGE_DELAY_MS
        activeJob = null
        activePacketIndex = 0
        activeJobStartedAtMs = 0L
        notificationInFlight = false
        commandResponseQuietWindows.clear()
        activeRequestType = null
        activeRequestId += 1
        clearActiveNotifyMetrics()
        cancelNotifyTimeout()
        drainingAddress = null
        drainingCancelledCallback = false
        cancelledCallbackDrainRunnable = null
    }

    fun clear() {
        runOnQueueThread { clearOnQueue() }
    }

    @Synchronized
    private fun clearOnQueue() {
        handler.removeCallbacksAndMessages(null)
        activeJob?.let { failJob(it, "queue cleared") }
        jobs.forEach { failJob(it, "queue cleared") }
        jobs.clear()
        latestInterleavedPackets.clear()
        linkProfiles.clear()
        invalidateWake()
        lastServedDeviceByPriority.clear()
        interleavedPacketInFlight = false
        interleavedPacketType = null
        interleavedDelayAfterMs = SHORT_MESSAGE_DELAY_MS
        activeJob = null
        activePacketIndex = 0
        notificationInFlight = false
        commandResponseQuietWindows.clear()
        activeRequestType = null
        activeRequestId += 1
        clearActiveNotifyMetrics()
        cancelNotifyTimeout()
        drainingAddress = null
        drainingCancelledCallback = false
        cancelledCallbackDrainRunnable = null
    }

    @Synchronized
    fun snapshot(): BleNotifyQueueSnapshot {
        return BleNotifyQueueSnapshot(
            notificationInFlight = notificationInFlight,
            pendingJobCount = jobs.size,
            activeJobType = activeJob?.type,
            activeDeviceAddress = activeJob?.device?.address,
            pendingShortMessageCount = latestInterleavedPackets.size
        )
    }

    private fun enqueueJob(job: SendJob) {
        runOnQueueThread { enqueueJobOnQueue(job) }
    }

    @Synchronized
    private fun enqueueJobOnQueue(job: SendJob) {
        val key = job.historyKey
        if (key != null && (activeJob?.historyKey == key || jobs.any { it.historyKey == key })) return
        if (!job.isLongJob && shouldCoalesceShortType(job.type)) {
            val coalesced = jobs.filter {
                !it.isLongJob &&
                    it.type == job.type &&
                    it.device.address == job.device.address
            }
            jobs.removeAll(coalesced.toSet())
            coalesced.forEach {
                RealtimeTrace.record(
                    stage = "notifyPreempted",
                    payloadType = it.type,
                    result = "coalesced",
                    reason = "latest_value_wins"
                )
            }
        }
        jobs.addLast(job)
        RealtimeTrace.record(
            stage = "notifyEnqueued",
            monoMs = job.enqueuedAtMs,
            payloadType = job.type,
            chunkCount = job.packets.size,
            result = "queued",
            trackId = job.traceContext?.trackId,
            generation = job.traceContext?.generation,
            handoffId = job.traceContext?.handoffId,
            triggerType = job.traceContext?.triggerType,
            positionAnchorMs = job.traceContext?.positionAnchorMs,
            lineIndex = job.traceContext?.lineIndex,
            wordTimingStatus = job.traceContext?.wordTimingStatus
        )
        recordPlaybackSpecificTrace(
            stage = "playbackEnqueued",
            packetType = job.type,
            context = job.traceContext,
            result = "queued"
        )
        if (job.type == "playbackState" && job.traceContext?.hasCurrentLyric == true) {
            recordContextTrace(
                stage = "lyricCurrentLineEnqueued",
                payloadType = "playbackState",
                context = job.traceContext,
                result = "queued"
            )
        }
        sendNextPacket()
    }

    @Synchronized
    private fun sendNextPacket() {
        if (notificationInFlight || drainingCancelledCallback) {
            return
        }

        if (activeJob == null) {
            activateJob(pollNextJob() ?: return)
        }

        var job = activeJob ?: return
        // The job may be parked on its very first frame by the previous transfer's guard.
        if (shouldYieldToPendingJob(job)) {
            RealtimeTrace.record(
                stage = "notifyPreempted",
                payloadType = job.type,
                chunkIndex = activePacketIndex,
                chunkCount = job.packets.size,
                result = "yielded",
                reason = "higher_priority_pending"
            )
            job.pacingStats?.defer(pacingClock(), validation = false)
            job.nextPacketIndex = activePacketIndex
            job.packetsSinceYield = 0
            jobs.addFirst(job)
            activeJob = null
            activePacketIndex = 0
            activeJobStartedAtMs = 0L
            activateJob(pollNextJob() ?: return)
            job = activeJob ?: return
        }
        if (activePacketIndex < job.packets.size && job.shouldCancel?.invoke() == true) {
            RealtimeTrace.record(
                stage = "notifyCancelled",
                payloadType = job.type,
                result = "cancelled",
                reason = "stale_generation"
            )
            failJob(job, "cancelled")
            activeJob = null
            activePacketIndex = 0
            activeJobStartedAtMs = 0L
            handler.post { sendNextPacket() }
            return
        }
        if (activePacketIndex < job.packets.size && job.shouldPause?.invoke() == true) {
            job.pacingStats?.defer(pacingClock(), validation = true)
            job.nextPacketIndex = activePacketIndex
            jobs.addLast(job)
            activeJob = null
            activePacketIndex = 0
            activeJobStartedAtMs = 0L
            handler.post { sendNextPacket() }
            return
        }
        val maxSendDurationMs = job.maxSendDurationMs
        if (maxSendDurationMs != null &&
            activePacketIndex < job.packets.size &&
            SystemClock.elapsedRealtime() - activeJobStartedAtMs >
            maxSendDurationMs
        ) {
            if (job.type == "albumArt") {
                logger("[AlbumArt] timeout stop id=${job.albumArtId}")
            }
            failJob(job, "timeout")
            activeJob = null
            activePacketIndex = 0
            activeJobStartedAtMs = 0L
            handler.post { sendNextPacket() }
            return
        }
        job.pacingStats?.resume(pacingClock())
        val interleaveInterval = interleaveIntervalFor(job.type)
        if (interleaveInterval > 0 &&
            activePacketIndex > 0 &&
            activePacketIndex % interleaveInterval == 0
        ) {
            val interleaved = pollInterleavedPacket(job.device.address)
            if (interleaved != null &&
                interleaved.device.address == job.device.address
            ) {
                val server = serverProvider()
                val characteristic = characteristicProvider()
                if (packetSender != null || (server != null && characteristic != null)) {
                    job.pacingStats?.defer(pacingClock(), validation = false)
                    interleavedDelayAfterMs = interleaved.packet.delayAfterMs
                    interleavedPacketInFlight = true
                    interleavedPacketType = interleaved.packet.type
                    notificationInFlight = true
                    markNotifyStarted(
                        interleaved.device.address,
                        interleaved.packet.type,
                        interleaved.traceContext
                    )
                    recordPlaybackSpecificTrace(
                        stage = "playbackNotifyStart",
                        packetType = interleaved.packet.type,
                        context = interleaved.traceContext,
                        result = "requested"
                    )
                    logInterleavedEventThrottled(
                        isSavedEvent = false,
                        message = "[BleNotifyQueue] latest ${interleaved.packet.type} flushed during long job"
                    )
                    val requested = timeSubmission {
                        packetSender?.invoke(interleaved.device, interleaved.packet.value)
                            ?: notify(requireNotNull(server), requireNotNull(characteristic), interleaved.device, interleaved.packet.value)
                    }
                    if (!requested) {
                        recordAdaptiveFailure(interleaved.packet.type, interleaved.device.address)
                        dispatchNotifyFailure(
                            interleaved.device.address,
                            interleaved.packet.type,
                            NOTIFY_REQUEST_REJECTED_STATUS,
                            "request_rejected"
                        )
                        interleavedPacketInFlight = false
                        interleavedPacketType = null
                        notificationInFlight = false
                        clearActiveNotifyMetrics()
                        interleavedDelayAfterMs = SHORT_MESSAGE_DELAY_MS
                        handler.postDelayed(
                            { sendNextPacket() },
                            interleaved.packet.delayAfterMs
                        )
                    } else {
                        startNotifyTimeout(interleaved.packet.type)
                    }
                    return
                } else {
                    latestInterleavedPackets[
                        interleavedPacketKey(interleaved.device.address, interleaved.packet.type)
                    ] = interleaved
                }
            }
        }

        if (activePacketIndex >= job.packets.size) {
            if (job.isLongJob) {
                if (job.failed) {
                    dispatchJobFailure(job)
                } else {
                    when (job.type) {
                        "albumArt" -> logger(
                            "[AlbumArt] send end id=${job.albumArtId} " +
                                "quality=${job.albumArtQuality}"
                        )
                        "remoteLog" -> logger("[RemoteLog] send end")
                        "mediaFieldDump" ->
                            logger("[MediaFieldDump] send end")
                        "fullLyrics" ->
                            logger("[FullLyrics] send end")
                        "trackInfo" ->
                            logger("[TrackInfo] send end")
                        else -> logger("[BleNotifyQueue] job end type=${job.type}")
                    }
                }
            }
            activeJob = null
            activePacketIndex = 0
            activeJobStartedAtMs = 0L
            if (!job.failed && (job.onComplete != null || job.pacingStats != null)) {
                dispatchJobComplete(job)
            }
            // Terminal callbacks can enter BleGattServerManager. Queue the
            // next drain behind them so no callback runs while this monitor
            // is held and callback ordering remains deterministic.
            handler.post { sendNextPacket() }
            return
        }

        val packet = job.packets[activePacketIndex]
        val nowMs = SystemClock.elapsedRealtime()
        // A newly enqueued job or validation completion may wake us early.
        // Keep the current job selected until its normal priority/yield boundary.
        if (payloadKind(packet.type) == BleLinkProfile.PayloadKind.SECONDARY) {
            val pacer = link(job.device.address)
            val tick = pacingClock()
            val remaining = pacer.remaining(tick, 0)
            if (remaining > 0L || pacer.mtu == 185) {
                val quiet = commandResponseQuietWindows.remainingDelayMs(job.device.address, packet.type, nowMs)
                if (quiet > 0L) job.pacingStats?.quiet(tick, quiet)
                if (remaining > 0L || quiet > 0L) {
                    wakeAtDeadline(tick, maxOf(remaining, quiet))
                    return
                }
            }
            if (pacingWake != null) {
                invalidateWake()
            }
        }
        val quietDelayMs = commandResponseQuietWindows.remainingDelayMs(
            deviceAddress = job.device.address,
            packetType = packet.type,
            nowMs = nowMs
        )
        if (quietDelayMs > 0L) {
            // Keep this packet queued, but continue draining realtime state or
            // another controller whose response window is unrelated.
            job.nextPacketIndex = activePacketIndex
            jobs.addFirst(job)
            activeJob = null
            activePacketIndex = 0
            activeJobStartedAtMs = 0L
            val runnable = pollNextJob { candidate ->
                val candidatePacket = candidate.packets.getOrNull(candidate.nextPacketIndex)
                candidatePacket == null ||
                    commandResponseQuietWindows.remainingDelayMs(
                        deviceAddress = candidate.device.address,
                        packetType = candidatePacket.type,
                        nowMs = nowMs
                    ) == 0L
            }
            if (runnable != null) {
                activateJob(runnable)
                handler.post { sendNextPacket() }
            } else {
                handler.postDelayed({ sendNextPacket() }, quietDelayMs)
            }
            return
        }
        val server = serverProvider()
        val characteristic = characteristicProvider()
        if (packetSender == null && (server == null || characteristic == null)) {
            logger("[BleNotifyQueue] send failed: GATT server unavailable")
            failJob(job, "GATT server unavailable")
            activeJob = null
            activePacketIndex = 0
            activeJobStartedAtMs = 0L
            handler.post { sendNextPacket() }
            return
        }

        // A quiet-window deferral is not a send. Repacking is safe until this point.
        job.firstSubmission?.set(true)
        notificationInFlight = true
        activeRequestType = packet.type
        markNotifyStarted(job.device.address, packet.type, job.traceContext)
        RealtimeTrace.record(
            stage = "notifySendStart",
            payloadType = packet.type,
            queueWaitMs = (SystemClock.elapsedRealtime() - job.enqueuedAtMs).coerceAtLeast(0L),
            chunkIndex = activePacketIndex,
            chunkCount = job.packets.size,
            result = "requested",
            trackId = job.traceContext?.trackId,
            generation = job.traceContext?.generation,
            handoffId = job.traceContext?.handoffId,
            triggerType = job.traceContext?.triggerType,
            positionAnchorMs = job.traceContext?.positionAnchorMs,
            lineIndex = job.traceContext?.lineIndex,
            wordTimingStatus = job.traceContext?.wordTimingStatus
        )
        recordPlaybackSpecificTrace(
            stage = "playbackNotifyStart",
            packetType = packet.type,
            context = job.traceContext,
            queueWaitMs = (SystemClock.elapsedRealtime() - job.enqueuedAtMs).coerceAtLeast(0L),
            result = "requested"
        )
        job.pacingStats?.let {
            it.mode = sendingLink?.mode ?: SecondaryPacer.Mode.OFF
            it.mtu = sendingLink?.mtu ?: DEFAULT_LINK_MTU
            it.submitted(pacingClock(), packet.value.size, sendingLink?.trained == true)
        }
        val requested = timeSubmission {
            packetSender?.invoke(job.device, packet.value)
                ?: notify(requireNotNull(server), requireNotNull(characteristic), job.device, packet.value)
        }
        if (requested && job.type == "albumArt") {
            logAlbumArtPacketProgress(job, packet)
        }
        when (packet.type) {
            "mediaFieldDumpChunk" -> Unit
            "logChunk", "albumArtChunk", "albumArtBinaryChunk" -> {
                if (activePacketIndex % CHUNK_PROGRESS_INTERVAL == 0) {
                    localOnlyLogger(
                        "[BleNotifyQueue] send type=${packet.type} bytes=${packet.value.size} " +
                            "index=$activePacketIndex/${job.packets.size}"
                    )
                }
            }
            else -> if (LogConfig.DEBUG_VERBOSE_LOG) {
                verboseLogger("[BleNotifyQueue] send type=${packet.type} bytes=${packet.value.size}")
            }
        }

        if (!requested) {
            notificationInFlight = false
            activeRequestType = null
            clearActiveNotifyMetrics()
            recordAdaptiveFailure(packet.type, job.device.address)
            logger("[BleNotifyQueue] notify request rejected type=${packet.type}")
            dispatchNotifyFailure(
                job.device.address,
                packet.type,
                NOTIFY_REQUEST_REJECTED_STATUS,
                "request_rejected"
            )
            abortActiveJob(job, "notify request rejected type=${packet.type}")
        } else {
            startNotifyTimeout(packet.type)
        }
    }

    private fun abortActiveJob(job: SendJob, reason: String) {
        failJob(job, reason)
        activeJob = null
        activePacketIndex = 0
        activeJobStartedAtMs = 0L
        activeRequestType = null
        clearActiveNotifyMetrics()
        handler.postDelayed({ sendNextPacket() }, SHORT_MESSAGE_DELAY_MS)
    }

    private fun startNotifyTimeout(type: String) {
        cancelNotifyTimeout()
        val requestId = ++activeRequestId
        val timeout = Runnable {
            synchronized(this) {
                if (!notificationInFlight || requestId != activeRequestId) {
                    return@synchronized
                }
                val job = activeJob
                RealtimeTrace.record(
                    stage = "notifyTimeout",
                    gattCallUs = activeGattCallUs,
                    payloadType = type,
                    processingMs = if (activeNotifyStartedAtMs > 0L) {
                        SystemClock.elapsedRealtime() - activeNotifyStartedAtMs
                    } else {
                        NOTIFY_CALLBACK_TIMEOUT_MS
                    },
                    chunkIndex = activePacketIndex,
                    chunkCount = job?.packets?.size,
                    result = "timeout",
                    reason = "callback_timeout"
                )
                logger("[BleNotifyQueue] notify callback timeout type=$type job=${job?.type}")
                val address = activeNotifyDeviceAddress ?: job?.device?.address.orEmpty()
                if (sendingLink === linkProfiles[address]) recordAdaptiveFailure(type, address)
                dispatchNotifyFailure(
                    address,
                    type,
                    NOTIFY_CALLBACK_TIMEOUT_STATUS,
                    "callback_timeout"
                )
                if (job != null) {
                    failJob(job, "notify callback timeout type=$type")
                    activeJob = null
                    activePacketIndex = 0
                    activeJobStartedAtMs = 0L
                }
                notificationInFlight = false
                interleavedPacketInFlight = false
                interleavedPacketType = null
                activeRequestType = null
                beginCancelledCallbackDrain("notify callback timeout")
            }
        }
        notifyTimeoutRunnable = timeout
        handler.postDelayed(timeout, NOTIFY_CALLBACK_TIMEOUT_MS)
    }

    private fun cancelNotifyTimeout() {
        notifyTimeoutRunnable?.let(handler::removeCallbacks)
        notifyTimeoutRunnable = null
        activeRequestId += 1
    }

    private fun beginCancelledCallbackDrain(reason: String) {
        cancelNotifyTimeout()
        drainingAddress = activeNotifyDeviceAddress
        drainingCancelledCallback = true
        notificationInFlight = false
        activeRequestType = null
        clearActiveNotifyMetrics()
        cancelledCallbackDrainRunnable?.let(handler::removeCallbacks)
        val drain = Runnable {
            synchronized(this) {
                if (!drainingCancelledCallback) {
                    return@synchronized
                }
                logger("[BleNotifyQueue] cancelled notify drain elapsed reason=$reason")
                finishCancelledCallbackDrain()
            }
        }
        cancelledCallbackDrainRunnable = drain
        handler.postDelayed(drain, CANCELLED_CALLBACK_DRAIN_MS)
    }

    private fun finishCancelledCallbackDrain() {
        cancelledCallbackDrainRunnable?.let(handler::removeCallbacks)
        cancelledCallbackDrainRunnable = null
        drainingAddress = null
        drainingCancelledCallback = false
        handler.postDelayed({ sendNextPacket() }, SHORT_MESSAGE_DELAY_MS)
    }

    private fun pollInterleavedPacket(deviceAddress: String): InterleavedPacket? {
        if (latestInterleavedPackets.isEmpty()) return null
        for (type in INTERLEAVED_PRIORITY) {
            val key = interleavedPacketKey(deviceAddress, type)
            latestInterleavedPackets.remove(key)?.let { return it }
        }
        val key = latestInterleavedPackets.entries.firstOrNull {
            it.value.device.address == deviceAddress
        }?.key ?: return null
        return latestInterleavedPackets.remove(key)
    }

    private fun markJobFailed(job: SendJob, reason: String) {
        job.failed = true
        if (job.failureLogged) {
            return
        }
        job.failureLogged = true
        when (job.type) {
            "albumArt" -> {
                logger("[AlbumArt][BLE] failed reason=$reason")
                logger(
                    "[AlbumArt-Sony] send cancelled reason=$reason " +
                        "id=${job.albumArtId} quality=${job.albumArtQuality}"
                )
                logger("[AlbumArt-Sony] queue snapshot=${snapshot()}")
            }
            "remoteLog" ->
                logger("[RemoteLog] send failed reason=$reason")
            "mediaFieldDump" ->
                logger("[MediaFieldDump] send failed reason=$reason")
            "fullLyrics" ->
                logger("[FullLyrics] send failed reason=$reason")
            "trackInfo" ->
                logger("[TrackInfo] send failed reason=$reason")
            "playHistory", "playStats" ->
                logger("[HistoryBLE] cancelled reason=$reason")
        }
    }

    private fun logAlbumArtPacketProgress(job: SendJob, packet: Packet) {
        when (packet.type) {
            "albumArtBinaryStart", "albumArtStart" -> {
                logger(
                    "[AlbumArt-Sony] binary start id=${job.albumArtId} " +
                        "quality=${job.albumArtQuality} chunks=${job.chunkCount}"
                )
                logger("[AlbumArt-Sony] queue snapshot=${snapshot()}")
            }
            "albumArtBinaryChunk", "albumArtChunk" -> {
                val sent = ++job.submittedArtChunks
                if (sent == 1 || sent % 20 == 0 || sent == job.chunkCount) {
                    logger(
                        "[AlbumArt-Sony] chunk progress id=${job.albumArtId} " +
                            "sent=$sent/${job.chunkCount}"
                    )
                }
            }
            "albumArtBinaryEnd", "albumArtEnd" -> {
                val costMs = if (activeJobStartedAtMs > 0L) {
                    SystemClock.elapsedRealtime() - activeJobStartedAtMs
                } else {
                    0L
                }
                logger(
                    "[AlbumArt-Sony] binary end id=${job.albumArtId} " +
                        "quality=${job.albumArtQuality} costMs=$costMs"
                )
            }
        }
    }

    private fun failJob(job: SendJob, reason: String) {
        markJobFailed(job, reason)
        dispatchJobFailure(job)
    }

    /**
     * Queue methods use the BleNotifyQueue monitor to serialize state reads
     * from diagnostic and media threads. Never call a manager callback inline
     * while that monitor is held: BleGattServerManager may hold its own monitor
     * while querying this queue, which otherwise creates an AB/BA deadlock.
     */
    private fun dispatchJobComplete(job: SendJob) {
        reportSecondary(job, "complete")
        job.terminalCallbackGate.dispatch(
            post = { callback -> handler.post(callback) },
            callback = job.onComplete
        )
    }

    private fun reportSecondary(job: SendJob, result: String) {
        val stats = job.pacingStats ?: return
        val now = pacingClock()
        stats.resume(now)
        handler.post { localOnlyLogger(stats.summary(job.enqueuedAtMs, now, result, job.secondaryTransferId)) }
    }

    private fun dispatchJobFailure(job: SendJob) {
        reportSecondary(job, "failed")
        job.terminalCallbackGate.dispatch(
            post = { callback -> handler.post(callback) },
            callback = job.onFailure
        )
    }

    private fun dispatchNotifySuccess(deviceAddress: String, type: String) {
        handler.post { onNotifySuccess(deviceAddress, type) }
    }

    private fun dispatchNotifyFailure(
        deviceAddress: String,
        type: String,
        status: Int,
        reason: String
    ) {
        handler.post { onNotifyFailure(deviceAddress, type, status, reason) }
    }

    private fun activateJob(selected: SendJob) {
        activeJob = selected
        activePacketIndex = selected.nextPacketIndex
        activeJobStartedAtMs = selected.startedAtMs
            .takeIf { it > 0L }
            ?: SystemClock.elapsedRealtime()
        selected.startedAtMs = activeJobStartedAtMs
        RealtimeTrace.record(
            stage = "notifyDequeued",
            payloadType = selected.type,
            queueWaitMs = (SystemClock.elapsedRealtime() - selected.enqueuedAtMs)
                .coerceAtLeast(0L),
            chunkIndex = selected.nextPacketIndex,
            chunkCount = selected.packets.size,
            result = "selected",
            trackId = selected.traceContext?.trackId,
            generation = selected.traceContext?.generation,
            handoffId = selected.traceContext?.handoffId,
            triggerType = selected.traceContext?.triggerType,
            positionAnchorMs = selected.traceContext?.positionAnchorMs,
            lineIndex = selected.traceContext?.lineIndex,
            wordTimingStatus = selected.traceContext?.wordTimingStatus
        )
        recordPlaybackSpecificTrace(
            stage = "playbackDequeued",
            packetType = selected.type,
            context = selected.traceContext,
            queueWaitMs = (SystemClock.elapsedRealtime() - selected.enqueuedAtMs)
                .coerceAtLeast(0L),
            result = "selected"
        )
        if (selected.isLongJob && LogConfig.DEBUG_VERBOSE_LOG) {
            verboseLogger(
                "[BleNotifyQueue] job start " +
                    "type=${selected.type} chunks=${selected.chunkCount}"
            )
        }
    }

    fun wakeAfterValidation() { handler.post { sendNextPacket() } }

    private fun pollNextJob(
        eligible: (SendJob) -> Boolean = { true }
    ): SendJob? {
        val candidates = jobs.filter {
            eligible(it) && (it.nextPacketIndex >= it.packets.size || it.shouldPause?.invoke() != true)
        }
        val priority = candidates.minOfOrNull { it.priority.rank } ?: return null
        val priorityValue = Priority.entries.first { it.rank == priority }
        val previousAddress = lastServedDeviceByPriority[priorityValue]
        val selected = candidates.firstOrNull {
            it.priority.rank == priority && it.device.address != previousAddress
        } ?: candidates.firstOrNull { it.priority.rank == priority } ?: return null
        jobs.remove(selected)
        lastServedDeviceByPriority[priorityValue] = selected.device.address
        return selected
    }

    private fun shouldYieldToPendingJob(job: SendJob): Boolean {
        if (activePacketIndex == 0 && job.type == "lyricSecondary" && pacingWake != null &&
            jobs.any { it.priority == Priority.P0_REALTIME && it.shouldPause?.invoke() != true }
        ) return true
        if (activePacketIndex <= 0 || jobs.isEmpty()) {
            return false
        }
        // Lower priorities never preempt this job. Do not evaluate their
        // pause predicates (or allocate a sequence) in the per-frame path.
        var waiting: Priority? = null
        var peerReady = false
        for (candidate in jobs) {
            val priority = candidate.priority
            if (priority.rank > job.priority.rank || candidate.shouldPause?.invoke() == true) continue
            if (priority == Priority.P0_REALTIME && priority.rank < job.priority.rank) {
                return shouldYieldForPriorities(job.priority, priority, job.packetsSinceYield)
            }
            if (waiting == null || priority.rank < waiting.rank) waiting = priority
            if (priority == job.priority && candidate.device.address != job.device.address) peerReady = true
        }
        val next = waiting ?: return false
        return if (next == job.priority) {
            shouldYieldToPeerAtSamePriority(job.priority, job.packetsSinceYield, peerReady)
        } else {
            shouldYieldForPriorities(job.priority, next, job.packetsSinceYield)
        }
    }

    private fun adaptiveDelayFor(packet: Packet, address: String): Long {
        val profile = link(address).profile
        return profile.delayFor(payloadKind(packet.type), packet.delayAfterMs)
    }

    private fun recordAdaptiveSuccess(
        type: String,
        address: String,
        callbackRttMs: Long
    ) {
        if (address.isBlank()) return
        val profile = link(address).profile
        val beforeJson = profile.jsonDelayMs
        val beforeBinary = profile.binaryDelayMs
        val beforeArtwork = profile.artworkDelayMs
        profile.recordSuccess(payloadKind(type), callbackRttMs)
        if (beforeJson != profile.jsonDelayMs ||
            beforeBinary != profile.binaryDelayMs ||
            beforeArtwork != profile.artworkDelayMs ||
            callbackRttMs > CONGESTED_CALLBACK_LOG_RTT_MS
        ) {
            localOnlyLogger(
                "[BleLink] success device=$address type=$type rttMs=$callbackRttMs " +
                    "ewmaMs=${profile.ewmaCallbackRttMs.toInt()} " +
                    "jsonDelayMs=${profile.jsonDelayMs} " +
                    "binaryDelayMs=${profile.binaryDelayMs} " +
                    "artworkDelayMs=${profile.artworkDelayMs}"
            )
        }
    }

    private fun recordAdaptiveFailure(type: String, address: String) {
        if (address.isBlank()) return
        val profile = link(address).profile
        profile.recordFailure(payloadKind(type))
        link(address).stop(pacingClock())
        logger(
            "[BleLink] backoff device=$address type=$type " +
                "jsonDelayMs=${profile.jsonDelayMs} " +
                "binaryDelayMs=${profile.binaryDelayMs} " +
                "artworkDelayMs=${profile.artworkDelayMs} " +
                "failures=${profile.failureCount}"
        )
    }

    private fun payloadKind(type: String): BleLinkProfile.PayloadKind {
        return when {
            type == "fullLyricsBinaryChunk" ->
                BleLinkProfile.PayloadKind.BINARY_LYRIC
            type == "albumArtBinaryChunk" ->
                BleLinkProfile.PayloadKind.BINARY_ARTWORK
            type == "historyPayloadStart" || type == "historyPayloadChunk" ||
                type == "historyPayloadEnd" -> BleLinkProfile.PayloadKind.HISTORY
            type == "lyricSecondaryStart" || type == "lyricSecondaryPart" ||
                type == "lyricSecondaryEnd" -> BleLinkProfile.PayloadKind.SECONDARY
            type in JSON_LYRIC_PACKET_TYPES ->
                BleLinkProfile.PayloadKind.JSON_LYRIC
            else -> BleLinkProfile.PayloadKind.OTHER
        }
    }

    private fun markNotifyStarted(
        address: String,
        type: String,
        traceContext: NotifyTraceContext?
    ) {
        sendingLink = link(address)
        activeNotifyStartedAtMs = SystemClock.elapsedRealtime()
        activeNotifyDeviceAddress = address
        activeNotifyPacketType = type
        activeNotifyTraceContext = traceContext
    }

    // Attach the synchronous submission time to the existing event. Callback RTT
    // includes scheduling and radio time and must not be treated as monitor hold time.
    private inline fun timeSubmission(send: () -> Boolean): Boolean {
        activeGattCallUs = null
        submittedMs = pacingClock()
        if (!RealtimeTrace.enabled) return send()
        val start = SystemClock.elapsedRealtimeNanos()
        val accepted = send()
        activeGattCallUs = (SystemClock.elapsedRealtimeNanos() - start) / 1_000L
        if (!accepted) {
            RealtimeTrace.record(stage = "notifyRejected", payloadType = activeNotifyPacketType,
                gattCallUs = activeGattCallUs, result = "failure", reason = "request_rejected")
        }
        return accepted
    }

    private fun clearActiveNotifyMetrics() {
        activeGattCallUs = null
        sendingLink = null
        activeNotifyStartedAtMs = 0L
        activeNotifyDeviceAddress = null
        activeNotifyPacketType = null
        activeNotifyTraceContext = null
    }

    private fun recordPlaybackSpecificTrace(
        stage: String,
        packetType: String,
        context: NotifyTraceContext?,
        queueWaitMs: Long? = null,
        processingMs: Long? = null,
        result: String,
        reason: String? = null
    ) {
        if (packetType != "playbackState") return
        recordContextTrace(
            stage = stage,
            payloadType = packetType,
            context = context,
            queueWaitMs = queueWaitMs,
            processingMs = processingMs,
            result = result,
            reason = reason
        )
    }

    private fun recordContextTrace(
        stage: String,
        payloadType: String,
        context: NotifyTraceContext?,
        queueWaitMs: Long? = null,
        processingMs: Long? = null,
        result: String,
        reason: String? = null
    ) {
        RealtimeTrace.record(
            stage = stage,
            trackId = context?.trackId,
            generation = context?.generation,
            payloadType = payloadType,
            queueWaitMs = queueWaitMs,
            processingMs = processingMs,
            result = result,
            reason = reason,
            handoffId = context?.handoffId,
            triggerType = context?.triggerType,
            positionAnchorMs = context?.positionAnchorMs,
            lineIndex = context?.lineIndex,
            wordTimingStatus = context?.wordTimingStatus
        )
    }

    private fun interleaveIntervalFor(jobType: String): Int {
        return realtimeInterleaveIntervalFor(jobType)
    }

    private fun logInterleavedEventThrottled(
        isSavedEvent: Boolean,
        message: String
    ) {
        if (LogConfig.DEBUG_VERBOSE_LOG) {
            verboseLogger(message)
            return
        }
        val now = SystemClock.elapsedRealtime()
        val last = if (isSavedEvent) {
            lastInterleavedSavedLogAtMs
        } else {
            lastInterleavedFlushedLogAtMs
        }
        if (now - last < INTERLEAVED_LOG_THROTTLE_MS) {
            return
        }
        if (isSavedEvent) {
            lastInterleavedSavedLogAtMs = now
        } else {
            lastInterleavedFlushedLogAtMs = now
        }
        localOnlyLogger(message)
    }

    @SuppressLint("MissingPermission")
    private fun notify(
        server: BluetoothGattServer,
        characteristic: BluetoothGattCharacteristic,
        device: BluetoothDevice,
        value: ByteArray
    ): Boolean {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                server.notifyCharacteristicChanged(
                    device,
                    characteristic,
                    false,
                    value
                ) == BluetoothStatusCodes.SUCCESS
            } else {
                @Suppress("DEPRECATION")
                characteristic.value = value
                @Suppress("DEPRECATION")
                server.notifyCharacteristicChanged(device, characteristic, false)
            }
        } catch (exception: Exception) {
            logger("[BleNotifyQueue] notify exception=${exception.message}")
            false
        }
    }

    fun shutdown(reason: String) {
        if (Looper.myLooper() == handlerThread.looper) {
            clearAllForDisconnectOnQueue(reason)
            handlerThread.quitSafely()
            return
        }
        val completed = CountDownLatch(1)
        handler.post {
            clearAllForDisconnectOnQueue(reason)
            completed.countDown()
            handlerThread.quitSafely()
        }
        completed.await(2, TimeUnit.SECONDS)
    }

    private fun runOnQueueThread(action: () -> Unit) {
        if (Looper.myLooper() == handlerThread.looper) {
            action()
        } else {
            handler.post(action)
        }
    }

    data class Packet(
        val type: String,
        val value: ByteArray,
        val delayAfterMs: Long
    )

    data class BleNotifyQueueSnapshot(
        val notificationInFlight: Boolean,
        val pendingJobCount: Int,
        val activeJobType: String?,
        val activeDeviceAddress: String?,
        val pendingShortMessageCount: Int
    )

    private data class InterleavedPacket(
        val device: BluetoothDevice,
        val packet: Packet,
        val traceContext: NotifyTraceContext? = null
    )

    private data class SendJob(
        val type: String,
        val device: BluetoothDevice,
        val packets: List<Packet>,
        val isLongJob: Boolean,
        val secondaryTransferId: String? = null,
        val historyKey: HistoryResponseKey? = null,
        val priority: Priority = Priority.P0_REALTIME,
        val maxSendDurationMs: Long? = null,
        val firstSubmission: AtomicBoolean? = null,
        val shouldPause: (() -> Boolean)? = null,
        val shouldCancel: (() -> Boolean)? = null,
        val onComplete: (() -> Unit)? = null,
        val onFailure: (() -> Unit)? = null,
        var failed: Boolean = false,
        var failureLogged: Boolean = false,
        var nextPacketIndex: Int = 0,
        var startedAtMs: Long = 0L,
        var packetsSinceYield: Int = 0,
        val enqueuedAtMs: Long = SystemClock.elapsedRealtime(),
        val terminalCallbackGate: BleQueueTerminalCallbackGate =
            BleQueueTerminalCallbackGate(),
        val traceContext: NotifyTraceContext? = null
    ) {
        val pacingStats = if (type == "lyricSecondary") SecondaryStats() else null
        // Count once when building the job, never walk or copy growing prefixes
        // from the BLE thread. Progress survives a yield and resume.
        var submittedArtChunks = 0
        val chunkCount = if (!isLongJob) 0 else packets.count {
            it.type == "albumArtChunk" || it.type == "logChunk"
                || it.type == "albumArtBinaryChunk"
                || it.type == "mediaFieldDumpChunk"
                || it.type == "trackInfoChunk"
                || it.type == "fullLyricsChunk"
                || it.type == "fullLyricsBinaryChunk"
                || it.type == "historyPayloadChunk" || it.type == "lyricSecondaryPart"
        }
        private val artEnd = if (type == "albumArt") {
            packets.lastOrNull { it.type == "albumArtEnd" || it.type == "albumArtBinaryEnd" }?.let {
                runCatching { JSONObject(it.value.toString(Charsets.UTF_8)) }.getOrNull()
            }
        } else null
        val albumArtId = artEnd?.optString("id").orEmpty()
        val albumArtQuality = artEnd?.optString("quality").orEmpty()
    }

    companion object {
        private const val DEFAULT_LINK_MTU = 23
        private const val SHORT_MESSAGE_DELAY_MS = 20L
        private const val CHUNK_PROGRESS_INTERVAL = 20
        private const val REALTIME_INTERLEAVE_INTERVAL = 1
        private const val INTERLEAVED_LOG_THROTTLE_MS = 10_000L
        private const val NOTIFY_REQUEST_REJECTED_STATUS = -1
        private const val NOTIFY_CALLBACK_TIMEOUT_STATUS = -2
        private const val NOTIFY_CALLBACK_TIMEOUT_MS = 2_000L
        private const val CANCELLED_CALLBACK_DRAIN_MS = 750L
        private const val COMMAND_RESPONSE_QUIET_MS = 25L
        private const val BULK_YIELD_INTERVAL = 4
        private const val BACKGROUND_YIELD_INTERVAL = 1
        private const val CONGESTED_CALLBACK_LOG_RTT_MS = 120L
        private val JSON_LYRIC_PACKET_TYPES = setOf(
            "fullLyricsStart",
            "fullLyricsChunk",
            "fullLyricsEnd",
            "fullLyricsBinaryStart",
            "fullLyricsBinaryEnd",
            "lyricWindowStart",
            "lyricWindowChunk",
            "lyricWindowEnd"
        )
        private val INTERLEAVED_PRIORITY = arrayOf("trackInfo", "playbackState", "volumeState", "currentWord")
        private val COALESCIBLE_SHORT_TYPES = setOf(
            "playbackState",
            "currentWord",
            "volumeState",
            "albumArtOffer"
        )
        private val COMMAND_RESPONSE_SENSITIVE_PACKET_TYPES = setOf(
            "albumArtBinaryChunk",
            "albumArtChunk",
            "fullLyricsBinaryChunk",
            "fullLyricsChunk",
            "lyricSecondaryPart",
            "logChunk",
            "mediaFieldDumpChunk",
            "historyPayloadChunk"
        )

        fun priorityFor(type: String): Priority {
            return when (type) {
                "trackInfo", "playbackState", "currentWord", "pong",
                "volumeState", "controlResponse" -> Priority.P0_REALTIME
                "lyricWindow", "playHistoryError" -> Priority.P1_INTERACTIVE
                "fullLyrics", "lyricSecondary" -> Priority.P2_BULK
                "albumArt", "remoteLog", "mediaFieldDump", "qrcDump",
                "playHistory", "playStats" -> Priority.P3_BACKGROUND
                else -> Priority.P0_REALTIME
            }
        }

        internal fun shouldYieldForPriorities(
            active: Priority,
            waiting: Priority,
            packetsSinceYield: Int
        ): Boolean {
            if (waiting.rank >= active.rank) return false
            return when (active) {
                Priority.P0_REALTIME -> false
                Priority.P1_INTERACTIVE -> true
                Priority.P2_BULK -> {
                    waiting == Priority.P0_REALTIME ||
                        packetsSinceYield >= BULK_YIELD_INTERVAL
                }
                Priority.P3_BACKGROUND -> packetsSinceYield >= BACKGROUND_YIELD_INTERVAL
            }
        }

        internal fun remainingQuietDelayMs(quietUntilMs: Long, nowMs: Long): Long {
            return (quietUntilMs - nowMs).coerceAtLeast(0L)
        }

        internal fun isCommandResponseSensitivePacket(type: String): Boolean {
            return type in COMMAND_RESPONSE_SENSITIVE_PACKET_TYPES
        }

        internal fun realtimeInterleaveIntervalFor(jobType: String): Int {
            return when (jobType) {
                "albumArt", "fullLyrics", "lyricSecondary",
                "remoteLog", "mediaFieldDump", "qrcDump", "playHistory", "playStats" ->
                    REALTIME_INTERLEAVE_INTERVAL
                else -> 0
            }
        }

        internal fun shouldCoalesceShortType(type: String): Boolean {
            return type in COALESCIBLE_SHORT_TYPES
        }

        internal fun interleavedPacketKey(deviceAddress: String, type: String): String {
            return "$deviceAddress|$type"
        }

        internal fun shouldYieldToPeerAtSamePriority(
            priority: Priority,
            packetsSinceYield: Int,
            anotherDeviceWaiting: Boolean
        ): Boolean {
            if (!anotherDeviceWaiting) return false
            return when (priority) {
                Priority.P0_REALTIME -> false
                Priority.P1_INTERACTIVE -> packetsSinceYield >= 1
                Priority.P2_BULK -> packetsSinceYield >= BULK_YIELD_INTERVAL
                Priority.P3_BACKGROUND -> packetsSinceYield >= BACKGROUND_YIELD_INTERVAL
            }
        }
    }

    enum class Priority(val rank: Int) {
        P0_REALTIME(0),
        P1_INTERACTIVE(1),
        P2_BULK(2),
        P3_BACKGROUND(3)
    }
}

// The subscription is unique even when a device reconnects with the same address.
data class HistoryResponseKey(val subscription: Any, val requestId: String)
