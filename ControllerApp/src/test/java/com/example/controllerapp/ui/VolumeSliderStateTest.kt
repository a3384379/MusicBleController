package com.example.controllerapp.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class VolumeSliderStateTest {
    @Test
    fun delayedRemoteAckDoesNotOverwriteDragOrFinalCommand() {
        val state = VolumeSliderState()
        assertEquals(5f, state.displayedValue(5, 15), 0.001f)
        state.drag(8f)
        state.drag(12f)
        assertEquals(12f, state.displayedValue(8, 15), 0.001f)
        assertEquals(12, state.finish(8, 15))
        assertNull(state.draggedValue)
        assertEquals(12f, state.displayedValue(12, 15), 0.001f)
        assertNull(state.finish(12, 15))
    }

    @Test fun matchingPreviewAndReleaseSendOnceAndIgnoreDelayedEcho() {
        val state = VolumeSliderState()
        val sent = mutableListOf<Int>()
        val accept: (Int) -> Boolean = { sent.add(it) }
        state.drag(12.1f)
        state.preview(12,15,accept)
        state.drag(12.8f)
        state.preview(12,15,accept)
        assertEquals(12, state.finish(3,15,accept))
        state.preview(12,15,accept)
        assertEquals(listOf(12), sent)
        val old = requireNotNull(state.pending)
        assertEquals(12f, state.displayedValue(8,15), 0.01f)
        state.drag(11f)
        state.finish(8,15,accept)
        state.clearPending(old)
        assertEquals(11f, state.displayedValue(8,15), 0.01f)
        state.clearPending(requireNotNull(state.pending))
        assertEquals(8f, state.displayedValue(8,15), 0.01f)
    }

    @Test fun rejectedPreviewCanBeRetriedAndCancelledDebounceCannotWrite() {
        val state = VolumeSliderState()
        val sent = mutableListOf<Int>()
        state.drag(7f)
        state.preview(7,10) { sent += it; false }
        state.finish(2,10) { sent += it; true }
        assertEquals(listOf(7,7), sent)
        state.drag(8f)
        state.drag(9f)
        state.preview(8,10) { error("stale preview") }
        state.cancel()
        state.preview(9,10) { error("cancelled preview") }
        assertNull(state.pending)
        assertNull(state.finish(2,10))
        state.drag(Float.NaN)
        assertNull(state.target(15))
    }

    @Test fun releaseCommitsANewTargetEvenAfterPreview() {
        val state = VolumeSliderState()
        val sent = mutableListOf<Int>()
        state.drag(14f)
        state.preview(14,15) { sent.add(it) }
        state.finish(4,8) { sent.add(it) }
        assertEquals(listOf(14,8),sent)
    }

    @Test
    fun changedMaximumClampsFinalValueAndDisconnectCancelsEdit() {
        val state = VolumeSliderState()
        state.drag(14f)
        assertEquals(7f, state.displayedValue(3, 7), 0.001f)
        assertEquals(7, state.finish(3, 7))
        state.drag(9f)
        state.cancel()
        assertEquals(3f, state.displayedValue(3, 15), 0.001f)
        assertNull(state.finish(3, 15))
        assertEquals(0f, state.displayedValue(3, 0), 0.001f)
    }
}
