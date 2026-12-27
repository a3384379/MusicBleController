package com.example.playeragent.ble

import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothGatt
import com.example.playeragent.diagnostics.RealtimeTrace
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

class HistoryQueueTest {
    @Test fun submitTimeAndWriteLockWaitExcludeCallbackAndAreOptIn() {
        val device = BluetoothAdapter.getDefaultAdapter().getRemoteDevice("00:11:22:33:44:55")
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        val writer = java.util.concurrent.Executors.newSingleThreadExecutor()
        val previous = RealtimeTrace.enabled
        var closed = false
        val queue = BleNotifyQueue({ null }, { null }, {}, {}, {}, packetSender = { _, _ ->
            entered.countDown()
            release.await(3, TimeUnit.SECONDS)
        })
        try {
            RealtimeTrace.enabled = false
            assertNull(queue.onCommandWriteReceived(device.address))
            RealtimeTrace.enabled = true
            queue.enqueueShort(device, "probeTiming", byteArrayOf(1))
            assertTrue(entered.await(3, TimeUnit.SECONDS))
            val worker = java.util.concurrent.atomic.AtomicReference<Thread>()
            val wait = writer.submit<Long?> {
                worker.set(Thread.currentThread())
                queue.onCommandWriteReceived(device.address)
            }
            val deadline = android.os.SystemClock.elapsedRealtime() + 2_000
            while (worker.get()?.state != Thread.State.BLOCKED && android.os.SystemClock.elapsedRealtime() < deadline) {
                Thread.sleep(1)
            }
            assertEquals(Thread.State.BLOCKED, worker.get()?.state)
            release.countDown()
            val waitedUs = requireNotNull(wait.get(2, TimeUnit.SECONDS))
            assertTrue(waitedUs > 0)
            queue.onNotificationSent(device.address, BluetoothGatt.GATT_SUCCESS)
            queue.shutdown("flush")
            closed = true
            val trace = RealtimeTrace.snapshot().last { it.stage == "notifyCallback" && it.payloadType == "probeTiming" }
            assertTrue(requireNotNull(trace.gattCallUs) > 0)
            assertTrue(trace.logLine().contains("gattCallUs="))
        } finally {
            release.countDown()
            writer.shutdownNow()
            if (!closed) queue.shutdown("failure")
            RealtimeTrace.enabled = previous
        }
    }

    @Test fun shrinkBeforeFirstSubmissionAndDisconnectAfterStart() {
        val device = BluetoothAdapter.getDefaultAdapter().getRemoteDevice("00:11:22:33:44:55")
        val sent = LinkedBlockingQueue<Int>()
        val queue = BleNotifyQueue({ null }, { null }, {}, {}, {},
            packetSender = { _, bytes -> sent.offer(bytes.size) })
        try {
            val failed = CountDownLatch(1)
            val submitted = java.util.concurrent.atomic.AtomicBoolean()
            val bytes = ByteArray(2400) { 0xff.toByte() }
            val old = requireNotNull(HistoryPacketizer.frames("h", "playHistorySince", bytes, 244))
            queue.enqueueLongJob("playHistory", device, old, firstSubmission = submitted,
                shouldCancel = { old.any { it.value.size > 182 } }, onFailure = { failed.countDown() })
            assertTrue(failed.await(3, TimeUnit.SECONDS))
            assertFalse(submitted.get())
            assertTrue(sent.isEmpty())
            val next = requireNotNull(HistoryPacketizer.frames("h", "playHistorySince", bytes, 182))
            val ended = CountDownLatch(1)
            val count = AtomicInteger()
            queue.enqueueLongJob("playHistory", device, next, firstSubmission = submitted,
                shouldCancel = { submitted.get() }, onFailure = { count.incrementAndGet(); ended.countDown() })
            assertEquals(next.first().value.size, sent.poll(3, TimeUnit.SECONDS))
            queue.onNotificationSent(device.address, BluetoothGatt.GATT_SUCCESS)
            assertTrue(ended.await(3, TimeUnit.SECONDS))
            assertEquals(1, count.get())
            assertTrue(sent.isEmpty())
        } finally { queue.shutdown("done") }
    }

    @Test fun longSecondaryYieldsToControlAndCompletesBeforeHistory() {
        val device = BluetoothAdapter.getDefaultAdapter().getRemoteDevice("00:11:22:33:44:55")
        val events = LinkedBlockingQueue<ByteArray>()
        val queue = BleNotifyQueue({ null }, { null }, {}, {}, {},
            packetSender = { _, bytes -> events.offer(bytes) })
        try {
            for (mtu in listOf(185, 247, 517)) {
                val cap = BleGattPayloadPolicy.maximumNotificationPayload(mtu)
                val text = "在海边看星空".repeat(4)
                val track = "0123456789ab"
                val packets = mutableListOf<BleNotifyQueue.Packet>()
                fun envelope(type: String) = org.json.JSONObject().put("type", type)
                    .put("trackId", track).put("transferId", "01234567").put("mode", "translation")
                fun add(json: org.json.JSONObject) {
                    val bytes = json.toString().toByteArray()
                    assertTrue(bytes.size <= cap)
                    packets += BleNotifyQueue.Packet(json.getString("type"), bytes, 20)
                }
                add(envelope("lyricSecondaryStart").put("lineCount", 120).put("itemCount", 120))
                val packetizer = SecondaryPacketizer(track, "01234567", "translation", cap)
                repeat(120) { line ->
                    val parts = packetizer.splitLyricSecondaryText(line, text)
                    parts.forEachIndexed { index, piece ->
                        add(org.json.JSONObject(SecondaryPacketizer.buildLyricSecondaryPartJson(
                            track, "01234567", "translation", line, index, parts.size, piece)))
                    }
                }
                add(envelope("lyricSecondaryEnd"))
                val lines = Array(120) { StringBuilder() }
                queue.enqueueLongJob("lyricSecondary", device, packets)
                var control = 0
                var start = 0L
                repeat(packets.size + 2) { index ->
                    val bytes = requireNotNull(events.poll(3, TimeUnit.SECONDS))
                    if (index == 0) {
                        start = android.os.SystemClock.elapsedRealtime()
                        queue.enqueueLongJob("playHistory", device,
                            listOf(BleNotifyQueue.Packet("historyPayloadChunk", byteArrayOf(2), 0)))
                    }
                    if (index == 5) {
                        queue.onCommandWriteReceived(device.address)
                        queue.enqueueShort(device, "controlResponse", byteArrayOf(1), 0)
                        queue.onCommandResponseSent(device.address)
                    }
                    if (bytes.size == 1) {
                        if (bytes[0].toInt() == 1) { control++; assertTrue(index in 6..10) }
                        else assertEquals(packets.size + 1, index)
                    } else {
                        val obj = org.json.JSONObject(String(bytes))
                        if (obj.getString("type") == "lyricSecondaryPart") {
                            lines[obj.getInt("lineIndex")].append(obj.getString("text"))
                        } else if (obj.getString("type") == "lyricSecondaryEnd") {
                            val ms = android.os.SystemClock.elapsedRealtime() - start
                            android.util.Log.i("Round4", "mtu=$mtu packets=${packets.size} elapsedMs=$ms")
                        }
                    }
                    queue.onNotificationSent(device.address, BluetoothGatt.GATT_SUCCESS)
                }
                assertEquals(1, control)
                assertTrue(lines.all { it.toString() == text })
            }
        } finally { queue.shutdown("done") }
    }

    @Test fun pausedSecondaryYieldsToControlWithoutBlockingQueueOrMaintenance() {
        val hub = com.example.playeragent.media.PlayerAgentExecutionHub()
        val device = BluetoothAdapter.getDefaultAdapter().getRemoteDevice("00:11:22:33:44:55")
        val release = CountDownLatch(1)
        val blocked = CountDownLatch(2)
        val done = CountDownLatch(2)
        val events = LinkedBlockingQueue<Int>()
        val queue = BleNotifyQueue({ null }, { null }, {}, {}, {},
            packetSender = { _, bytes -> events.offer(bytes.first().toInt()) })
        try {
            hub.maintenance.execute { blocked.countDown(); runCatching { release.await(6, TimeUnit.SECONDS) } }
            hub.secondary.execute { blocked.countDown(); runCatching { release.await(6, TimeUnit.SECONDS) } }
            assertTrue(blocked.await(3, TimeUnit.SECONDS))
            hub.historyQuery.execute { done.countDown() }
            hub.historySample.execute { done.countDown() }
            queue.enqueueLongJob("lyricSecondary", device,
                listOf(BleNotifyQueue.Packet("lyricSecondaryPart", byteArrayOf(9), 0)),
                shouldPause = { release.count > 0 })
            for (id in 1..3) {
                hub.realtime.execute { queue.enqueueShort(device, "controlResponse", byteArrayOf(id.toByte()), 0) }
                assertEquals(id, events.poll(2, TimeUnit.SECONDS))
                queue.onNotificationSent(device.address, BluetoothGatt.GATT_SUCCESS)
            }
            assertTrue(done.await(2, TimeUnit.SECONDS))
            queue.onCommandWriteReceived(device.address)
            queue.snapshot()
            release.countDown()
            queue.wakeAfterValidation()
            assertEquals(9, events.poll(2, TimeUnit.SECONDS))
            queue.onNotificationSent(device.address, BluetoothGatt.GATT_SUCCESS)
            assertNull(events.poll(100, TimeUnit.MILLISECONDS))
        } finally {
            release.countDown()
            hub.close()
            queue.shutdown("done")
        }
    }

    // No radio connection: inject packet acknowledgements into the production queue.
    @Test
    fun realtimeInterruptsAtEachBoundaryAndResumesWithoutDuplicates() {
        val device = BluetoothAdapter.getDefaultAdapter().getRemoteDevice("00:11:22:33:44:55")
        val events = LinkedBlockingQueue<Int>()
        val complete = CountDownLatch(1)
        val queue = BleNotifyQueue({ null }, { null }, {}, {}, {},
            packetSender = { _, bytes -> events.offer(bytes.first().toInt()) })
        try {
            queue.enqueueLongJob("playHistory", device,
                (1..5).map { BleNotifyQueue.Packet("historyPayloadChunk", byteArrayOf(it.toByte()), 0) },
                onComplete = { complete.countDown() })
            for (index in 1..5) {
                assertEquals(index, events.poll(3, TimeUnit.SECONDS))
                if (index % 2 == 1) {
                    queue.enqueueShort(device, "controlResponse", byteArrayOf(99), 0)
                    queue.onNotificationSent(device.address, BluetoothGatt.GATT_SUCCESS)
                    assertEquals(99, events.poll(3, TimeUnit.SECONDS))
                }
                queue.onNotificationSent(device.address, BluetoothGatt.GATT_SUCCESS)
            }
            assertTrue(complete.await(3, TimeUnit.SECONDS))
            assertTrue(events.isEmpty())
        } finally { queue.shutdown("test complete") }
    }

    @Test
    fun failureOnceAndDuplicateErrorDoesNotSuppressOtherRequestsOrSubscriptions() {
        val adapter = BluetoothAdapter.getDefaultAdapter()
        val device = adapter.getRemoteDevice("00:11:22:33:44:55")
        val peer = adapter.getRemoteDevice("00:11:22:33:44:66")
        val events = LinkedBlockingQueue<Int>()
        val failures = AtomicInteger()
        val queue = BleNotifyQueue({ null }, { null }, {}, {}, {},
            packetSender = { _, bytes -> if (bytes.first().toInt() == 0) false else events.offer(bytes.first().toInt()) })
        try {
            val link = Any()
            queue.enqueueLongJob("playHistory", device,
                listOf(BleNotifyQueue.Packet("historyPayloadChunk", byteArrayOf(0), 0)),
                onFailure = {
                    failures.incrementAndGet()
                    repeat(2) {
                        queue.enqueueShort(device, "playHistoryError", byteArrayOf(1), 0,
                            historyKey = HistoryResponseKey(link, "one"))
                    }
                    queue.enqueueShort(device, "playHistoryError", byteArrayOf(2), 0,
                        historyKey = HistoryResponseKey(link, "two"))
                    queue.enqueueShort(peer, "playHistoryError", byteArrayOf(3), 0,
                        historyKey = HistoryResponseKey(Any(), "one"))
                    queue.enqueueShort(device, "playHistoryError", byteArrayOf(4), 0,
                        shouldCancel = { true }, historyKey = HistoryResponseKey(Any(), "obsolete"))
                })
            val sent = mutableSetOf<Int>()
            repeat(3) {
                val value = requireNotNull(events.poll(3, TimeUnit.SECONDS))
                sent.add(value)
                queue.onNotificationSent(if (value == 3) peer.address else device.address, BluetoothGatt.GATT_SUCCESS)
            }
            assertEquals(setOf(1, 2, 3), sent)
            assertNull(events.poll(200, TimeUnit.MILLISECONDS))
            assertEquals(1, failures.get())
        } finally { queue.shutdown("test complete") }
    }

    @Test fun default185LetsControlPassWithoutConsumingSecondaryGuard() {
        val a = BluetoothAdapter.getDefaultAdapter().getRemoteDevice("00:11:22:33:44:55")
        val now = java.util.concurrent.atomic.AtomicLong(1000)
        val sent = LinkedBlockingQueue<Int>()
        val timers = LinkedBlockingQueue<Pair<Runnable, Long>>()
        val q = BleNotifyQueue({null}, {null}, {}, {}, {},
            packetSender = { _, data -> sent.offer(data.first().toInt()) })
        q.pacingClock = now::get
        q.schedulePacing = { task, delay -> timers.offer(task to delay) }
        fun ack() = q.onNotificationSent(a.address, BluetoothGatt.GATT_SUCCESS)
        try {
            q.resetLinkProfile(a.address,185)
            q.enqueueLongJob("lyricSecondary",a, (1..2).map {
                BleNotifyQueue.Packet("lyricSecondaryPart", byteArrayOf(it.toByte()),1500)
            })
            assertEquals(1, sent.poll(2, TimeUnit.SECONDS))
            q.enqueueShort(a,"controlResponse",byteArrayOf(9),0)
            ack()
            assertEquals(9, sent.poll(1, TimeUnit.SECONDS))
            ack()
            val (first, gap) = requireNotNull(timers.poll(2, TimeUnit.SECONDS))
            assertEquals(1500L, gap)
            now.addAndGet(1499)
            first.run()
            val (next, remaining) = requireNotNull(timers.poll(2, TimeUnit.SECONDS))
            assertEquals(1L, remaining)
            assertTrue(sent.isEmpty())
            now.incrementAndGet()
            next.run()
            assertEquals(2, sent.poll(2, TimeUnit.SECONDS))
            ack()
            assertNull(sent.poll(50, TimeUnit.MILLISECONDS))
        } finally { q.shutdown("test") }
    }

    @Test fun albumArtProgressIsLinearAndSurvivesPreemption() {
        val device = BluetoothAdapter.getDefaultAdapter().getRemoteDevice("00:11:22:33:44:55")
        val reads = AtomicInteger()
        val count = 81
        val logs = LinkedBlockingQueue<String>()
        val sent = LinkedBlockingQueue<Int>()
        val q = BleNotifyQueue({null}, {null},
            { if (it.contains("chunk progress")) logs.offer(it.substringAfter("sent=")) }, {}, {},
            packetSender = { _, data -> sent.offer(data.first().toInt()) })
        val frames = object : AbstractList<BleNotifyQueue.Packet>() {
            override val size = count + 2
            override fun get(index: Int): BleNotifyQueue.Packet {
                reads.incrementAndGet()
                return when (index) {
                    0 -> BleNotifyQueue.Packet("albumArtBinaryStart",byteArrayOf(0),0)
                    count + 1 -> BleNotifyQueue.Packet("albumArtBinaryEnd","{}".toByteArray(),0)
                    else -> BleNotifyQueue.Packet("albumArtBinaryChunk",byteArrayOf(index.toByte()),0)
                }
            }
        }
        fun expect(index: Int) {
            assertEquals(index, sent.poll(2, TimeUnit.SECONDS))
            if (index == 20) q.enqueueShort(device,"controlResponse",byteArrayOf(-1),0)
            q.onNotificationSent(device.address, BluetoothGatt.GATT_SUCCESS)
        }
        try {
            q.enqueueLongJob("albumArt", device, frames)
            for (index in 0..count) {
                expect(index)
                if (index == 20) expect(-1)
            }
            expect('{'.code)
            assertEquals(listOf(1,20,40,60,80,81).map { "$it/$count" },logs.toList())
            assertTrue("reads=${reads.get()}", reads.get() < 12 * frames.size)
        } finally { q.shutdown("test") }
    }

    @Test fun earlyWakesControlOverrideAndSwitchDoNotDuplicateOrBypassPacing() {
        val a = BluetoothAdapter.getDefaultAdapter().getRemoteDevice("00:11:22:33:44:55")
        val b = BluetoothAdapter.getDefaultAdapter().getRemoteDevice("00:11:22:33:44:66")
        val now = java.util.concurrent.atomic.AtomicLong(1000)
        val sent = LinkedBlockingQueue<Int>()
        val timers = LinkedBlockingQueue<Pair<Runnable, Long>>()
        val q = BleNotifyQueue({null}, {null}, {}, {}, {},
            packetSender = { _, data -> sent.offer(data.first().toInt()) })
        q.pacingClock = now::get
        q.schedulePacing = { task, delay -> timers.offer(task to delay) }
        fun part(n: Int) = BleNotifyQueue.Packet("lyricSecondaryPart", byteArrayOf(n.toByte()),20)
        fun take(n: Int) = assertEquals(n, sent.poll(2, TimeUnit.SECONDS))
        fun blocked() = assertNull(sent.poll(55, TimeUnit.MILLISECONDS))
        fun ack() = q.onNotificationSent(a.address, BluetoothGatt.GATT_SUCCESS)
        try {
            q.resetLinkProfile(a.address,185)
            q.resetLinkProfile(b.address,247)
            q.enqueueLongJob("lyricSecondary",a, listOf(part(1),part(2),part(3),part(4)))
            take(1)
            assertEquals(SecondaryPacer.Mode.OFF, q.secondaryState(a.address)?.first)
            q.setSecondaryMode(SecondaryPacer.Mode.WINDOW)
            q.enqueueLongJob("albumArt", b, listOf(part(7)))
            q.cancelJobTypes(setOf("albumArt"),"replace",b.address)
            q.enqueueLongJob("playHistory",a, listOf(BleNotifyQueue.Packet("historyPayloadChunk",byteArrayOf(8),0)))
            q.onNotificationSent(b.address,0)
            repeat(4) { q.wakeAfterValidation() }
            blocked()
            ack()
            val stale = requireNotNull(timers.poll(2,TimeUnit.SECONDS))
            assertEquals(20L, stale.second)
            q.enqueueShort(b,"controlResponse",byteArrayOf(9),0)
            take(9)
            q.onNotificationSent(b.address,0)
            repeat(10) { q.wakeAfterValidation() }
            blocked()
            assertTrue(timers.isEmpty())
            now.addAndGet(20)
            stale.first.run()
            take(2)
            q.setSecondaryMode(SecondaryPacer.Mode.TARGET)
            now.addAndGet(8)
            ack()
            val guard = requireNotNull(timers.poll(2,TimeUnit.SECONDS))
            assertEquals(20L, guard.second)
            now.addAndGet(19)
            stale.first.run()
            q.wakeAfterValidation()
            blocked()
            now.incrementAndGet()
            guard.first.run()
            take(3)
            now.addAndGet(8)
            ack()
            val fast = requireNotNull(timers.poll(2,TimeUnit.SECONDS))
            assertEquals(12L, fast.second)
            q.setSecondaryMode(SecondaryPacer.Mode.OFF)
            val normal = requireNotNull(timers.poll(2,TimeUnit.SECONDS))
            assertEquals(20L, normal.second)
            now.addAndGet(12)
            fast.first.run()
            blocked()
            now.addAndGet(8)
            normal.first.run()
            take(4)
            ack()
            take(8)
            ack()
            blocked()
        } finally { q.shutdown("test") }
    }

    @Test fun failureAndCancellationDrainExactlyOnceAndReconnectionResetsBreaker() {
        val device = BluetoothAdapter.getDefaultAdapter().getRemoteDevice("00:11:22:33:44:55")
        val address = device.address
        for (kind in listOf("submit", "status", "timeout", "cancel", "disconnect", "epoch")) {
            val sent = LinkedBlockingQueue<Int>()
            val terminal = LinkedBlockingQueue<String>()
            val queue = BleNotifyQueue({null}, {null}, {}, {}, {},
                packetSender = { _, data -> sent.offer(data.first().toInt()) &&
                    (kind != "submit" || data.first().toInt() != 1) })
            try {
                queue.setSecondaryMode(SecondaryPacer.Mode.TARGET)
                queue.resetLinkProfile(address,185)
                queue.enqueueLongJob("lyricSecondary",device,
                    listOf(BleNotifyQueue.Packet("lyricSecondaryPart", byteArrayOf(1),20)),
                    onComplete = { terminal.offer("complete") }, onFailure = { terminal.offer("failed") })
                assertEquals(1,sent.poll(2,TimeUnit.SECONDS))
                when (kind) {
                    "status" -> queue.onNotificationSent(address, 133)
                    "cancel" -> queue.cancelJobTypes(setOf("lyricSecondary"),"test", address)
                    "disconnect" -> queue.removeDevice(address)
                    "epoch" -> {
                        queue.updateLinkMtu(address,247)
                        queue.updateLinkMtu(address,185)
                        queue.onNotificationSent(address,133)
                    }
                }
                assertEquals(kind,"failed",terminal.poll(4,TimeUnit.SECONDS))
                assertEquals(kind,kind in listOf("submit","status","timeout"),
                    queue.secondaryState(address)?.second == true)
                queue.resetLinkProfile(address,185)
                queue.enqueueShort(device,"controlResponse",byteArrayOf(2),0)
                if (kind in listOf("cancel","disconnect","timeout")) {
                    queue.onNotificationSent("00:11:22:33:44:66",0)
                    assertNull(sent.poll(80,TimeUnit.MILLISECONDS))
                    queue.onNotificationSent(address,0)
                }
                assertEquals(2,sent.poll(2,TimeUnit.SECONDS))
                assertEquals(false,queue.secondaryState(address)?.second)
                queue.onNotificationSent(address,0)
                assertNull(terminal.poll(80,TimeUnit.MILLISECONDS))
            } finally { queue.shutdown("done") }
        }
    }

    @Test fun mixedPeersPreserveRoundRobinAndInterleavedCallbacks() {
        val a = BluetoothAdapter.getDefaultAdapter().getRemoteDevice("00:11:22:33:44:55")
        val b = BluetoothAdapter.getDefaultAdapter().getRemoteDevice("00:11:22:33:44:66")
        val sent = LinkedBlockingQueue<Pair<String,Int>>()
        val q = BleNotifyQueue({null}, {null}, {}, {}, {},
            packetSender = { device,data -> sent.offer(device.address to data.first().toInt()) })
        fun packet(n: Int, type: String) = BleNotifyQueue.Packet(type,byteArrayOf(n.toByte()),20)
        try {
            q.setSecondaryMode(SecondaryPacer.Mode.WINDOW)
            q.resetLinkProfile(a.address,185)
            q.resetLinkProfile(b.address,247)
            q.enqueueLongJob("lyricSecondary",a,(1..8).map { packet(it,"lyricSecondaryPart") })
            assertEquals(a.address to 1, sent.poll(2,TimeUnit.SECONDS))
            q.setLatestInterleavedShort(a,"currentWord",byteArrayOf(11),0)
            q.setLatestInterleavedShort(a,"volumeState",byteArrayOf(12),0)
            q.enqueueLongJob("fullLyrics",b,listOf(packet(13,"fullLyricsChunk")))
            q.enqueueLongJob("lyricWindow",b,listOf(packet(14,"lyricWindowStart")))
            q.enqueueLongJob("albumArt",a,listOf(packet(15,"albumArtChunk")))
            q.enqueueLongJob("playHistory",a,listOf(packet(16,"historyPayloadChunk")))
            q.enqueueShort(b,"controlResponse",byteArrayOf(17),0)
            q.onNotificationSent(a.address,0)
            val seen = mutableListOf<Int>()
            repeat(14) {
                val (address,n) = requireNotNull(sent.poll(2,TimeUnit.SECONDS)) { seen.toString() }
                assertEquals(if (n in listOf(13,14,17)) b.address else a.address,address)
                seen.add(n)
                q.onNotificationSent(address,0)
            }
            // P0 breaks the active run. Selection then restarts at P1, followed
            // by the other P2 peer, before this peer's saved latest updates.
            assertEquals(listOf(17,14,13,12,11),seen.take(5))
            assertEquals((2..8).toList(), seen.filter { it < 9 })
            assertTrue(seen.takeLast(2).toSet() == setOf(15,16))
            assertNull(sent.poll(80,TimeUnit.MILLISECONDS))
        } finally { q.shutdown("done") }
    }
}
