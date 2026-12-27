package com.example.playeragent.ble

import org.junit.Assert.*
import org.junit.Test

class SecondaryPacerTest {
    @Test fun guardAndQuietAndPreemptionOverlapOnlyOnce() {
        val stats = SecondaryStats()
        stats.submitted(100, 150, false)
        stats.record(100, 108, 12, false)
        stats.quiet(109, 25)
        stats.quiet(110, 24)
        stats.defer(112, false)
        stats.resume(140)
        stats.submitted(140, 170, true)
        stats.record(140, 148, 0, false)
        val line = stats.summary(85, 148, "complete", "id")
        for (value in listOf("queueMs=15", "spanMs=40", "quietMs=25", "waitUnionMs=32",
            "frames=2", "plannedMs=12", "rttSumMs=16", "lastCallbackMs=63", "warm=false")) {
            assertTrue(line, line.contains(value))
        }
    }

    @Test fun changingPolicyDoesNotResetUnrelatedLanesOrExistingBackoff() {
        val old = SecondaryPacer(185, SecondaryPacer.Mode.WINDOW)
        old.profile.recordFailure(BleLinkProfile.PayloadKind.JSON_LYRIC)
        val next = SecondaryPacer(185, SecondaryPacer.Mode.TARGET)
        next.inheritGuard(old, 50)
        assertEquals(10L, next.profile.jsonDelayMs)
        next.profile.recordFailure(BleLinkProfile.PayloadKind.SECONDARY)
        assertEquals(25L, next.success(100,108))
        assertTrue(next.disabledForEpoch)
    }

    private val window = SecondaryPacer.Mode.WINDOW
    private val target = SecondaryPacer.Mode.TARGET

    private fun total(mode: SecondaryPacer.Mode, lag: Long): Long {
        val p = SecondaryPacer(185, mode)
        var t = 0L
        repeat(361) { t += lag + p.success(t, t + lag) }
        return t
    }

    @Test fun offByDefaultAndNon185Unchanged() {
        for (p in listOf(SecondaryPacer(185), SecondaryPacer(184, target),
                         SecondaryPacer(186, target), SecondaryPacer(247, window),
                         SecondaryPacer(517, target), SecondaryPacer(23, target))) {
            repeat(140) { assertEquals(20L, p.success(0, 8)) }
            assertEquals(0L, p.dueMs)
        }
    }

    @Test fun callbackEntryAndQueueTimeNeverReduceTheSafetyRtt() {
        val p = SecondaryPacer(185, target)
        val stats = SecondaryStats()
        for (i in 0L..2L) {
            val start = 100 * i
            val end = start + listOf(8L,60L,97L)[i.toInt()]
            val entry = start + listOf(6L,8L,93L)[i.toInt()]
            stats.submitted(start, 182, p.trained)
            stats.record(start, end, p.success(start, end), p.disabledForEpoch, entry)
        }
        assertTrue(p.disabledForEpoch)
        val summary = stats.summary(0, 300, "complete", "id")
        assertTrue(summary, summary.contains("maxRttMs=97 maxEntryMs=93 maxDispatchMs=52"))
        assertTrue(summary, summary.contains("backoffFrame=2 backoffEntryMs=8 backoffDispatchMs=52"))
    }

    @Test fun firstWindowAndFloor() {
        val p = SecondaryPacer(185, window)
        repeat(19) { assertEquals(20L, p.success(0, 1)) }
        assertEquals(18L, p.success(0, 1))
        repeat(80) { p.success(0, 1) }
        assertEquals(10L, p.success(0, 1))
    }

    @Test fun fixedBudget() {
        assertEquals(7220L, total(SecondaryPacer.Mode.OFF, 0))
        assertEquals(10108L, total(SecondaryPacer.Mode.OFF, 8))
        assertEquals(14440L, total(SecondaryPacer.Mode.OFF, 20))
    }

    @Test fun windowBudget() {
        assertEquals(4200L, total(window, 0))
        assertEquals(7088L, total(window, 8))
        assertEquals(11420L, total(window, 20))
    }

    @Test fun targetBudget() {
        assertEquals(4200L, total(target, 0))
        assertEquals(4200L, total(target, 8))
        assertEquals(7942L, total(target, 20))
    }

    @Test fun quietWindowCannotBeShortenedOrAddedTwice() {
        val p = SecondaryPacer(185, target)
        assertEquals(12L, p.success(100, 108))
        assertEquals(25L, p.remaining(108, 25))
        assertEquals(11L, p.remaining(109, 1))
        assertEquals(0L, p.remaining(120, 0))
        assertEquals(0L, p.remaining(270, 0))
    }

    @Test fun earlyWakeDoesNotConsumeBudget() {
        val p = SecondaryPacer(185, target)
        p.success(100, 108)
        repeat(10) { assertEquals(3L, p.remaining(117, 0)) }
        assertEquals(120L, p.dueMs)
    }

    @Test fun stopDoesNotAffectPeerAndRecreationRestartsCold() {
        val a = SecondaryPacer(185, target)
        val b = SecondaryPacer(185, target)
        repeat(100) { a.success(0, 8); b.success(0, 8) }
        a.stop(10)
        assertTrue(a.disabledForEpoch)
        assertEquals(20L, a.remaining(10, 0))
        assertEquals(20L, a.success(45, 53))
        assertEquals(2L, b.success(45, 53))
        assertEquals(12L, SecondaryPacer(185, target).success(45, 53))
    }

    @Test fun slowOrInvalidCallbackCannotAccelerate() {
        val p = SecondaryPacer(185, target)
        assertEquals(2L, p.success(0, 59))
        assertFalse(p.disabledForEpoch)
        for (lag in listOf(-1L, 60L, 120L, 121L)) {
            val q = SecondaryPacer(185, target)
            assertEquals(if (lag > 120) 25L else 20L, q.success(100, 100+lag))
            assertTrue(q.disabledForEpoch)
            repeat(120) { assertTrue(q.success(400, 401) >= 20L) }
        }
    }
}
