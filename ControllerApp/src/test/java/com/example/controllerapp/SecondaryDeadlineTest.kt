package com.example.controllerapp

import com.example.controllerapp.media.SecondaryDeadline
import org.junit.Assert.*
import org.junit.Test

class SecondaryDeadlineTest {
    @Test fun allBoundariesRejectAtAndAfterExpiry() {
        for (delta in -1L..1L) {
            assertEquals(delta < 0, SecondaryDeadline(0).progress(3000 + delta))
            val idle = SecondaryDeadline(0)
            assertTrue(idle.progress(500))
            assertEquals(delta < 0, idle.progress(3500 + delta))
            val absolute = SecondaryDeadline(0)
            for (i in 1L..14L) assertTrue(absolute.progress(i*1000))
            assertEquals(delta < 0, absolute.progress(15000 + delta))
        }
    }

    @Test fun progressOutlivesSixSecondsButNeverExtendsAbsoluteDeadline() {
        val deadline = SecondaryDeadline(100)
        for (time in 1100L..14100L step 1000) assertTrue(deadline.progress(time))
        assertEquals(1L, deadline.remaining(15099))
        assertFalse(deadline.progress(15100))
        assertFalse(SecondaryDeadline(0).progress(3000))
    }
}
