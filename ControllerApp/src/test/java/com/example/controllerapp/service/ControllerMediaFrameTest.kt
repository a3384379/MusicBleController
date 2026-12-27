package com.example.controllerapp.service

import com.example.controllerapp.model.ConnectionHealth
import com.example.controllerapp.model.ConnectionPhase
import com.example.controllerapp.model.ConnectionState
import com.example.controllerapp.model.PlaybackState
import com.example.controllerapp.service.NotifyWatchdog.Action
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ControllerMediaFrameTest {
    private val connected = ConnectionState(phase = ConnectionPhase.CONNECTED, characteristicReady = true)
    private val song = PlaybackState(title = "Title", artist = "Artist", album = "Album",
        durationMs = 5000L, positionMs = 500L, receivedAtElapsedMs = 100L, isPlaying = true)
    private fun frame(playback: PlaybackState = song, connection: ConnectionState = connected) =
        ControllerMediaFrame(connection, playback, null)

    @Test
    fun notificationAndMetadataUpdateIndependentlyOfMediaPosition() {
        val previous = frame()
        assertEquals(MediaChanges(true, true, true), previous.changesSince(null))
        assertFalse(frame(song.copy(volumeCurrent = 5),
            connected.copy(health = ConnectionHealth.SUSPECT)).changesSince(previous).any)
        assertEquals(MediaChanges(true, false, false), frame(song.copy(positionMs = 2000L)).changesSince(previous))
        assertEquals(MediaChanges(true, false, true), frame(song.copy(isPlaying = false)).changesSince(previous))
        assertEquals(MediaChanges(false, true, false), frame(song.copy(album = "New")).changesSince(previous))
        assertEquals(MediaChanges(false, true, true), frame(song.copy(title = "New")).changesSince(previous))
        assertEquals(MediaChanges(true, false, true), frame(connection = ConnectionState()).changesSince(previous))
        assertEquals(620L, song.displayedPositionMs(220))
        assertEquals(5000L, song.displayedPositionMs(5200))
        assertEquals(500L, song.copy(isPlaying = false).displayedPositionMs(1200))
    }

    @Test
    fun frozenPlaybackIsStableAndReconnectOnlyRestoresControls() {
        val frozen = song.freezeAt(250L)
        assertEquals(650L, frozen.positionMs)
        assertEquals(0L, frozen.receivedAtElapsedMs)
        assertFalse(frozen.isPlaying)
        assertTrue(frozen.freezeAt(60_000L) === frozen)
        assertEquals(650L, frozen.displayedPositionMs(60_000L))
        assertEquals(song.durationMs, song.freezeAt(20_000L).positionMs)
        val offline = frame(frozen, ConnectionState())
        val online = frame(frozen)
        assertFalse(online.notification.isPlaying)
        assertEquals(MediaChanges(true, false, true), online.changesSince(offline))
        assertEquals(MediaChanges(true, false, true), offline.changesSince(online))
        val scanning = frame(frozen, ConnectionState(phase = ConnectionPhase.SCANNING))
        assertFalse(scanning.changesSince(offline).any)
    }

    @Test
    fun fallbackTextTracksVisibleConnectionPhaseOnly() {
        val blank = PlaybackState()
        val scanning = frame(blank, ConnectionState(phase = ConnectionPhase.SCANNING))
        assertEquals("正在查找 Sony", scanning.notification.subtitle)
        assertEquals("Sony 未连接", scanning.notification.title)
        assertEquals("等待 QQ 音乐播放", frame(blank).notification.title)
        val connecting = frame(blank, ConnectionState(phase = ConnectionPhase.CONNECTING))
        val discovering = frame(blank, ConnectionState(phase = ConnectionPhase.DISCOVERING))
        assertTrue(connecting.changesSince(scanning).notification)
        assertFalse(discovering.changesSince(connecting).notification)
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun continuousProgressCannotStarvePauseOrRebuildMetadata() = runTest {
        val times = mutableListOf<Long>()
        val notifications = mutableListOf<Long>()
        var metadata = 0
        var finalPosition = -1L
        flow {
            repeat(101) { tick ->
                emit(frame(song.copy(positionMs = tick.toLong(), isPlaying = tick < 51)))
                kotlinx.coroutines.delay(10L)
            }
        }.collectMediaChanges { frame, changes ->
            times += currentTime
            if (changes.notification) notifications += currentTime
            if (changes.metadata) metadata++
            finalPosition = frame.playback.positionMs
        }
        assertEquals(0L, times.first())
        assertTrue(times.size in 5..6)
        assertTrue(times.zipWithNext().all { (a, b) -> b - a >= 250L })
        assertEquals(2, notifications.size)
        assertTrue(notifications.last() in 510L..760L)
        assertEquals(1, metadata)
        assertEquals(100L, finalPosition)
    }

    @Test
    fun watchdogPreservesThresholdsAndRequiresTwoFailedProbes() {
        for (playing in listOf(true, false)) {
            val watchdog = NotifyWatchdog()
            val threshold = if (playing) 15_000L else 30_000L
            fun poll(time: Long, heartbeat: Long = 1L) = watchdog.poll(connected, playing, heartbeat, time)
            assertEquals(Action.NONE, poll(threshold))
            assertEquals(Action.PROBE, poll(threshold + 1))
            assertEquals(Action.NONE, poll(threshold + 5000))
            assertEquals(Action.RETRY, poll(threshold + 5001))
            assertEquals(Action.RECONNECT, poll(threshold + 10001))
            assertEquals(Action.NONE, poll(threshold + 10002, threshold + 10001))
        }
    }

    @Test
    fun heartbeatAndReconnectClearProbeDebtEvenAfterSuspension() {
        val watchdog = NotifyWatchdog()
        assertEquals(Action.PROBE, watchdog.poll(connected, true, 1L, 15001L))
        assertEquals(Action.RETRY, watchdog.poll(connected, true, 1L, 20001L))
        assertEquals(Action.PROBE, watchdog.poll(connected, true, 20003L, 38000L))
        assertEquals(Action.PROBE, watchdog.poll(connected.copy(generation = 2), true, 20003L, 48000L))
        assertEquals(Action.NONE, watchdog.poll(ConnectionState(), true, 0, 50000L))
    }
}
