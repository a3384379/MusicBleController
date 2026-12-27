package com.example.controllerapp.service

import android.graphics.Bitmap
import com.example.controllerapp.model.ConnectionPhase
import com.example.controllerapp.model.ConnectionState
import com.example.controllerapp.model.PlaybackState
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.conflate

internal data class ControllerNotification(
    val title: String,
    val subtitle: String,
    val connected: Boolean,
    val isPlaying: Boolean,
    val bitmap: Bitmap?
)

internal data class MediaChanges(val playback: Boolean, val metadata: Boolean, val notification: Boolean) {
    val any: Boolean get() = playback || metadata || notification
}

internal class ControllerMediaFrame(connection: ConnectionState, val playback: PlaybackState, val bitmap: Bitmap?) {
    val notification = ControllerNotification(
        playback.title.takeUnless { it == "-" }
            ?: if (connection.connected) "等待 QQ 音乐播放" else "Sony 未连接",
        playback.artist.takeUnless { it == "-" } ?: when (connection.phase) {
            ConnectionPhase.SCANNING -> "正在查找 Sony"
            ConnectionPhase.CONNECTING, ConnectionPhase.DISCOVERING,
            ConnectionPhase.SUBSCRIBING, ConnectionPhase.RECONNECTING -> "正在连接 Sony"
            else -> connection.lastReconnectReason.ifBlank { "点击重新连接" }
        },
        connection.connected,
        connection.connected && playback.isPlaying,
        bitmap
    )

    fun changesSince(previous: ControllerMediaFrame?): MediaChanges {
        if (previous == null) return MediaChanges(true, true, true)
        val old = previous.playback
        return MediaChanges(
            playback = previous.notification.connected != notification.connected ||
                old.isPlaying != playback.isPlaying || old.positionMs != playback.positionMs ||
                old.receivedAtElapsedMs != playback.receivedAtElapsedMs || old.durationMs != playback.durationMs ||
                old.trackId != playback.trackId || old.generation != playback.generation,
            metadata = old.title != playback.title || old.artist != playback.artist || old.album != playback.album ||
                old.durationMs != playback.durationMs || previous.bitmap !== bitmap,
            notification = previous.notification != notification
        )
    }
}

// Emit the first update immediately. Keep only the newest complete snapshot
// while the service is busy. Continuous progress must never starve controls.
internal suspend fun Flow<ControllerMediaFrame>.collectMediaChanges(
    publish: (ControllerMediaFrame, MediaChanges) -> Unit
) {
    var previous: ControllerMediaFrame? = null
    conflate().collect { frame ->
        val changes = frame.changesSince(previous)
        if (changes.any) {
            publish(frame, changes)
            previous = frame
            delay(250L)
        }
    }
}
