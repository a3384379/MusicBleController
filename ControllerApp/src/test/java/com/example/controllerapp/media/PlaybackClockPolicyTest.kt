package com.example.controllerapp.media

import com.example.controllerapp.model.PlaybackPerformanceMode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.collectLatest

class PlaybackClockPolicyTest {
    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test fun timerStopsAndResumesOnDemand() = kotlinx.coroutines.test.runTest {
        val interval = kotlinx.coroutines.flow.MutableStateFlow<Long?>(null)
        var ticks = 0
        val job = launch {
            interval.collectLatest { delay ->
                if (delay != null) PlaybackClockPolicy.tick(delay) { ticks++ }
            }
        }
        advanceTimeBy(60_000)
        assertEquals(0, ticks)
        interval.value = 100
        advanceTimeBy(1000)
        assertEquals(10, ticks)
        interval.value = null
        runCurrent()
        val paused = ticks
        advanceTimeBy(60_000)
        assertEquals(paused, ticks)
        interval.value = 200
        advanceTimeBy(1000)
        assertEquals(paused + 5, ticks)
        job.cancel()
    }

    @Test
    fun `clock is suspended while paused or UI is hidden`() {
        assertNull(
            PlaybackClockPolicy.refreshIntervalMs(
                uiVisible = false,
                isPlaying = true,
                performanceMode = PlaybackPerformanceMode.SMOOTH
            )
        )
        assertNull(
            PlaybackClockPolicy.refreshIntervalMs(
                uiVisible = true,
                isPlaying = false,
                performanceMode = PlaybackPerformanceMode.AUTOMATIC
            )
        )
    }

    @Test
    fun `visible playback respects performance mode`() {
        assertEquals(
            50L,
            PlaybackClockPolicy.refreshIntervalMs(
                true,
                true,
                PlaybackPerformanceMode.SMOOTH
            )
        )
        assertEquals(
            100L,
            PlaybackClockPolicy.refreshIntervalMs(
                true,
                true,
                PlaybackPerformanceMode.AUTOMATIC
            )
        )
        assertEquals(
            200L,
            PlaybackClockPolicy.refreshIntervalMs(
                true,
                true,
                PlaybackPerformanceMode.POWER_SAVING
            )
        )
        assertEquals(
            200L,
            PlaybackClockPolicy.refreshIntervalMs(
                true,
                true,
                PlaybackPerformanceMode.AUTOMATIC,
                systemPowerSaveMode = true
            )
        )
    }

    @Test
    fun `automatic mode respects battery saver and reduced motion`() {
        assertEquals(
            false,
            PlaybackClockPolicy.animationsEnabled(
                PlaybackPerformanceMode.AUTOMATIC,
                systemPowerSaveMode = true,
                systemAnimationsEnabled = true
            )
        )
        assertEquals(
            false,
            PlaybackClockPolicy.animationsEnabled(
                PlaybackPerformanceMode.SMOOTH,
                systemPowerSaveMode = false,
                systemAnimationsEnabled = false
            )
        )
    }
}
