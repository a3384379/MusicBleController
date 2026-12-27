package com.example.playeragent.media

import org.junit.Assert.*
import org.junit.Test

class MaintenanceGuardTest {
    private var now = 0L
    private val tasks = mutableListOf<() -> Unit>()
    private var events = 0
    private val windows = MaintenanceWindows({ now }) { _, task ->
        tasks.add(task)
        val cancel: () -> Unit = {} // deliver stale timer callbacks deliberately
        cancel
    }.apply { addWindowEndListener { events++ } }

    @Test fun expiresOnceAtBoundary() {
        windows.onTrackChanged("a") {}
        now = 7999
        assertTrue(windows.shouldDeferMaintenance(MaintenanceTaskType.CACHE_REPAIR) {})
        now++
        tasks.last()()
        now++
        tasks.last()()
        assertFalse(windows.shouldDeferMaintenance(MaintenanceTaskType.CACHE_REPAIR) {})
        assertNull(windows.snapshot(false).activeTrackId)
        assertEquals(1, events)
    }

    @Test fun oldParseAndTimerCannotClearReplacement() {
        windows.onTrackChanged("a") {}
        val old = windows.onCurrentTrackParseStart("a") {}
        windows.onTrackChanged("b") {}
        windows.onTrackChanged("a") {}
        val current = windows.onCurrentTrackParseStart("a") {}
        now = 8001
        tasks.forEach { it() }
        windows.onCurrentTrackParseEnd(old, true) {}
        assertEquals(0, events)
        windows.onCurrentTrackParseEnd(current, false) {}
        assertEquals(1, events)
    }

    @Test fun extensionAndEarlySuccessInvalidateTimers() {
        windows.onTrackChanged("a") {}
        now = 7000
        windows.onFullLyricsRequested("a") {}
        now = 8000
        tasks.first()()
        assertEquals(0, events)
        val token = windows.onCurrentTrackParseStart("a") {}
        windows.onCurrentTrackParseEnd(token, true) {}
        now = 13000
        tasks.last()()
        assertEquals(1, events)
    }
}
