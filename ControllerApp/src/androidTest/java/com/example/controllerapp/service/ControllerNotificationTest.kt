package com.example.controllerapp.service

import android.app.Notification
import android.content.Context
import android.os.Build
import android.support.v4.media.session.MediaSessionCompat
import android.support.v4.media.session.PlaybackStateCompat
import com.example.controllerapp.model.ConnectionPhase
import com.example.controllerapp.model.ConnectionState
import com.example.controllerapp.model.PlaybackState
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class ControllerNotificationTest {
    @Test fun sessionDropsOldControlsAndSpeedBeforeRestoringCommandsOnReconnect() {
        val online = ConnectionState(phase = ConnectionPhase.CONNECTED, characteristicReady = true)
        val playing = PlaybackState(isPlaying = true, positionMs = 500L, durationMs = 60_000L,
            receivedAtElapsedMs = 100L)
        val live = ControllerMediaFrame(online, playing, null).sessionState(200L)
        assertEquals(PlaybackStateCompat.STATE_PLAYING, live.state)
        assertEquals(1f, live.playbackSpeed, 0f)
        assertEquals(600L, live.position)
        assertEquals(PlaybackStateCompat.ACTION_SEEK_TO, live.actions and PlaybackStateCompat.ACTION_SEEK_TO)
        // combine can deliver connection loss before its matching playback emission.
        val offline = ControllerMediaFrame(ConnectionState(), playing, null).sessionState(210L)
        assertEquals(PlaybackStateCompat.STATE_PAUSED, offline.state)
        assertEquals(0f, offline.playbackSpeed, 0f)
        assertEquals(0L, offline.actions)
        val held = playing.freezeAt(210L)
        val reconnected = ControllerMediaFrame(online, held, null).sessionState(45_000L)
        assertEquals(PlaybackStateCompat.STATE_PAUSED, reconnected.state)
        assertEquals(0f, reconnected.playbackSpeed, 0f)
        assertEquals(610L, reconnected.position)
        assertEquals(live.actions, reconnected.actions)
    }

    @Test fun compactActionsCanBeInflatedBeforeConnectionAndAfterDisconnect() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            val session = MediaSessionCompat(context, "test-controller-notifications")
            try {
                val factory = ControllerNotificationFactory(context)
                for ((connected, playing) in listOf(false to false, true to false, true to true, false to false)) {
                    val notification = factory.build(
                        ControllerNotification("Title", "Artist", connected, playing, null), session.sessionToken)
                    val expected = if (connected) intArrayOf(0, 1, 2) else intArrayOf(0)
                    assertEquals(expected.size, notification.actions.size)
                    assertArrayEquals(expected, notification.extras.getIntArray(Notification.EXTRA_COMPACT_ACTIONS))
                    val action = if (!connected) "重新连接" else if (playing) "暂停" else "播放"
                    assertEquals(action, notification.actions[if (connected) 1 else 0].title.toString())
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                        val builder = Notification.Builder.recoverBuilder(context, notification)
                        assertNotNull(builder.createContentView())
                    }
                }
            } finally {
                session.release()
            }
        }
    }
}
