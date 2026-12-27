package com.example.playeragent.ble

/**
 * Opt-in secondary-only lane. One instance per connection and MTU
 * epoch, confined to the queue thread. The caller must fence stale callbacks.
 * The existing BleLinkProfile owns the 20-success adaptation. Do not feed it twice.
 */
internal class SecondaryPacer(
    val mtu: Int,
    val mode: Mode = Mode.OFF,
    private val fallbackMs: Long = 20L
) {
    enum class Mode { OFF, WINDOW, TARGET }

    val enabled = mtu == 185 && mode != Mode.OFF
    var profile = BleLinkProfile(mtu, accelerateSecondary = enabled)
        private set
    private val kind = BleLinkProfile.PayloadKind.SECONDARY
    var disabledForEpoch = false
        private set
    var trained = false
        private set
    var dueMs = 0L
        private set

    fun guardAfterChange(nowMs: Long) = reserve(nowMs, fallbackMs)

    // OFF keeps its full post-callback gap on this address. A control may
    // use the queue in the meantime without making the next bulk frame early.
    fun reserve(nowMs: Long, gapMs: Long) {
        dueMs = maxOf(dueMs, nowMs + gapMs)
    }

    fun inheritGuard(old: SecondaryPacer, nowMs: Long) {
        profile = old.profile
        profile.resetSecondary(enabled)
        dueMs = old.dueMs
        disabledForEpoch = old.disabledForEpoch
        if (old.enabled) guardAfterChange(nowMs)
    }

    // Call only on matched, successful SECONDARY callbacks. Times are elapsedRealtime.
    fun success(sentAtMs: Long, callbackAtMs: Long): Long {
        if (!enabled) return fallbackMs
        val rtt = callbackAtMs - sentAtMs
        profile.recordSuccess(kind, rtt)
        val target = profile.delayFor(kind, fallbackMs)
        if (disabledForEpoch || rtt !in 0L..59L || target > fallbackMs) {
            stop(callbackAtMs)
            return dueMs - callbackAtMs
        }
        trained = true
        val delay = when (mode) {
            Mode.WINDOW -> target
            Mode.TARGET -> (target - rtt).coerceAtLeast(2L)
            Mode.OFF -> fallbackMs
        }
        dueMs = callbackAtMs + delay
        return delay
    }

    // Used on submit rejection, callback failure, timeout or an explicit safety signal.
    // Does not complete, retry or release an in-flight job.
    fun stop(nowMs: Long) {
        if (enabled) {
            disabledForEpoch = true
            dueMs = maxOf(dueMs, nowMs + maxOf(fallbackMs, profile.delayFor(kind, fallbackMs)))
        }
    }

    // Apply only to the next secondary packet at this address. Keep the independent
    // ATT gate, including the existing packet-type filter, in the queue.
    fun remaining(nowMs: Long, quietRemainingMs: Long): Long =
        maxOf(0L, dueMs - nowMs, quietRemainingMs)
}

/** Queue-thread counters only. Format once after the transfer leaves the monitor. */
internal class SecondaryStats {
    private var count = 0
    private var bytes = 0L
    private var first = 0L
    private var last = 0L
    private var callbackMs = 0L
    private var plannedMs = 0L
    private var backedOff = false
    private var plannedUntil = 0L
    private var lastCallback: Long? = null
    private var maxRttMs = 0L
    private var maxEntryMs = 0L
    private var maxDispatchMs = 0L
    private var firstBackoffFrame = 0
    private var firstBackoffEntryMs = 0L
    private var firstBackoffDispatchMs = 0L
    private var lastBlockEnd = 0L
    private var blockedMs = 0L
    private var quietMs = 0L
    private var deferredAt: Long? = null
    private var validation = false
    private var validationMs = 0L
    private var otherMs = 0L
    private var lateMs = 0L
    private var maxGapMs = 0L
    private var warm = false
    var mtu = 0
    var mode = SecondaryPacer.Mode.OFF

    // Intervals arrive in start-time order. Count their union once, including
    // a peer occupying time already reserved for pacing or ATT responses.
    private fun blocked(start: Long, end: Long) {
        blockedMs += (end - maxOf(start, lastBlockEnd)).coerceAtLeast(0L)
        lastBlockEnd = maxOf(lastBlockEnd, end)
    }

    fun quiet(now: Long, delay: Long) {
        quietMs += (now + delay - maxOf(now, quietUntil)).coerceAtLeast(0L)
        quietUntil = maxOf(quietUntil, now + delay)
        blocked(now, now + delay)
    }
    private var quietUntil = 0L

    fun defer(now: Long, validation: Boolean) {
        if (deferredAt != null) return
        deferredAt = now
        this.validation = validation
    }

    fun resume(now: Long) {
        val start = deferredAt ?: return
        deferredAt = null
        if (validation) validationMs += now - start else otherMs += now - start
        blocked(start, now)
    }

    fun submitted(now: Long, size: Int, trained: Boolean) {
        if (count++ == 0) {
            first = now
            warm = trained
        } else {
            maxGapMs = maxOf(maxGapMs, now - last)
            if (plannedUntil > 0) lateMs += (now - plannedUntil).coerceAtLeast(0L)
        }
        plannedUntil = 0L
        last = now
        bytes += size
    }

    fun record(start: Long, end: Long, wait: Long, stopped: Boolean, entry: Long = end) {
        // Keep the complete RTT for safety. Split it only for diagnostics,
        // so a delayed queue drain cannot masquerade as a slow radio.
        val beforeQueue = (entry - start).coerceAtLeast(0L)
        val inQueue = (end - entry).coerceAtLeast(0L)
        maxRttMs = maxOf(maxRttMs, end - start)
        maxEntryMs = maxOf(maxEntryMs, beforeQueue)
        maxDispatchMs = maxOf(maxDispatchMs, inQueue)
        if (stopped && !backedOff) {
            firstBackoffFrame = count
            firstBackoffEntryMs = beforeQueue
            firstBackoffDispatchMs = inQueue
        }
        lastCallback = end
        if (wait > 0) {
            plannedUntil = end + wait
            blocked(end, plannedUntil)
        }
        callbackMs += (end - start).coerceAtLeast(0)
        plannedMs += wait
        backedOff = backedOff || stopped
    }

    fun summary(enqueued: Long, now: Long, result: String, id: String?) =
        "[SecondaryPacing] result=$result transfer=$id policy=$mode mtu=$mtu warm=$warm frames=$count bytes=$bytes " +
            "queueMs=${if (count == 0) -1 else first - enqueued} spanMs=${last - first} " +
            "lastCallbackMs=${lastCallback?.minus(enqueued)} maxGapMs=$maxGapMs lateMs=$lateMs " +
            "quietMs=$quietMs parkedValidationMs=$validationMs otherMs=$otherMs " +
            "waitUnionMs=${blockedMs - (lastBlockEnd-now).coerceAtLeast(0)} " +
            "maxRttMs=$maxRttMs maxEntryMs=$maxEntryMs maxDispatchMs=$maxDispatchMs " +
            "backoffFrame=$firstBackoffFrame backoffEntryMs=$firstBackoffEntryMs backoffDispatchMs=$firstBackoffDispatchMs " +
            "rttSumMs=$callbackMs plannedMs=$plannedMs backedOff=$backedOff totalMs=${now - enqueued}"
}
