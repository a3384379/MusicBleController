package com.example.playeragent.media

import android.content.Context
import android.media.AudioManager
import android.media.session.MediaSessionManager
import android.os.SystemClock
import com.example.playeragent.service.PlayerNotificationListenerService
import android.content.ComponentName
import android.media.session.PlaybackState
import org.json.JSONObject

interface PlaybackControls {
    fun execute(cmd: String, seq: String? = null)
    fun seekTo(positionMs: Long, seq: String? = null)
    fun setVolume(requestedVolume: Int): JSONObject
    fun createVolumeState(): JSONObject
}

class MediaCommandExecutor(
    context: Context,
    private val logger: (String) -> Unit,
    private val sendLine: (String) -> Unit = {}
) : PlaybackControls {

    private val audioManager = context.getSystemService(AudioManager::class.java)
    private val appContext = context.applicationContext
    private val mediaSessionManager = appContext.getSystemService(MediaSessionManager::class.java)

    override fun execute(cmd: String, seq: String?) {
        logger("Execute command: $cmd")

        when (cmd) {
            "PLAY_PAUSE" -> playPause(seq)
            "NEXT" -> next(seq)
            "PREVIOUS" -> previous(seq)
            "VOLUME_UP" -> volumeUp(seq)
            "VOLUME_DOWN" -> volumeDown(seq)
            "PING" -> logger("PING received")
            else -> logger("Unknown command: $cmd")
        }
    }

    fun playPause(seq: String? = null) {
        val start = SystemClock.elapsedRealtime()
        logger("[CTRL-Sony] media key begin seq=${seq.orUnknown()} key=PLAY_PAUSE")
        val controller = findActiveMediaController()
        if (controller == null) {
            logQqSessionUnavailable("PLAY_PAUSE", seq, start)
            return
        }
        if (controller.playbackState?.state == PlaybackState.STATE_PLAYING) {
            controller.transportControls.pause()
        } else {
            controller.transportControls.play()
        }
        logger(
            "[CTRL-Sony] media key end seq=${seq.orUnknown()} " +
                "key=PLAY_PAUSE costMs=${SystemClock.elapsedRealtime() - start}"
        )
    }

    fun next(seq: String? = null) {
        val start = SystemClock.elapsedRealtime()
        logger("[CTRL-Sony] media key begin seq=${seq.orUnknown()} key=NEXT")
        val controller = findActiveMediaController()
        if (controller == null) {
            logQqSessionUnavailable("NEXT", seq, start)
            return
        }
        controller.transportControls.skipToNext()
        logger(
            "[CTRL-Sony] media key end seq=${seq.orUnknown()} " +
                "key=NEXT costMs=${SystemClock.elapsedRealtime() - start}"
        )
    }

    fun previous(seq: String? = null) {
        val start = SystemClock.elapsedRealtime()
        logger("[CTRL-Sony] media key begin seq=${seq.orUnknown()} key=PREVIOUS")
        val controller = findActiveMediaController()
        if (controller == null) {
            logQqSessionUnavailable("PREVIOUS", seq, start)
            return
        }
        controller.transportControls.skipToPrevious()
        logger(
            "[CTRL-Sony] media key end seq=${seq.orUnknown()} " +
                "key=PREVIOUS costMs=${SystemClock.elapsedRealtime() - start}"
        )
    }

    fun volumeUp(seq: String? = null) {
        executeVolumeCommand(
            command = "VOLUME_UP",
            direction = AudioManager.ADJUST_RAISE,
            seq = seq
        )
    }

    fun volumeDown(seq: String? = null) {
        executeVolumeCommand(
            command = "VOLUME_DOWN",
            direction = AudioManager.ADJUST_LOWER,
            seq = seq
        )
    }

    override fun setVolume(requestedVolume: Int): JSONObject {
        val maxVolume = audioManager.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
        val clampedVolume = requestedVolume.coerceIn(0, maxVolume)

        audioManager.setStreamVolume(
            AudioManager.STREAM_MUSIC,
            clampedVolume,
            AudioManager.FLAG_SHOW_UI
        )

        return createVolumeState()
    }

    override fun seekTo(positionMs: Long, seq: String?) {
        val start = SystemClock.elapsedRealtime()
        logger("[CTRL-Sony] seek begin seq=${seq.orUnknown()} positionMs=$positionMs")
        logger("[Seek]\nreceived position=$positionMs")

        val controller = findActiveMediaController()
        if (controller == null) {
            logger("[Seek]\nno active MediaController")
            logger(
                "[CTRL-Sony] seek end seq=${seq.orUnknown()} " +
                    "costMs=${SystemClock.elapsedRealtime() - start}"
            )
            return
        }

        controller.transportControls.seekTo(positionMs.coerceAtLeast(0L))
        logger("[Seek]\ntransportControls.seekTo()")
        logger(
            "[CTRL-Sony] seek end seq=${seq.orUnknown()} " +
                "costMs=${SystemClock.elapsedRealtime() - start}"
        )
    }

    private fun logQqSessionUnavailable(command: String, seq: String?, start: Long) {
        logger("[CTRL-Sony] $command ignored: QQ Music session unavailable")
        logger(
            "[CTRL-Sony] media key end seq=${seq.orUnknown()} " +
                "key=$command costMs=${SystemClock.elapsedRealtime() - start}"
        )
    }

    private fun executeVolumeCommand(
        command: String,
        direction: Int,
        seq: String? = null
    ) {
        val start = SystemClock.elapsedRealtime()
        logger("[CTRL-Sony] volume begin seq=${seq.orUnknown()} cmd=$command")
        logger("[VolumeControl] command=$command")

        val before = audioManager.getStreamVolume(AudioManager.STREAM_MUSIC)
        logger("[VolumeControl] before=$before")

        audioManager.adjustStreamVolume(
            AudioManager.STREAM_MUSIC,
            direction,
            AudioManager.FLAG_SHOW_UI
        )

        val after = audioManager.getStreamVolume(AudioManager.STREAM_MUSIC)
        val max = audioManager.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
        logger("[VolumeControl] after=$after")
        logger("[VolumeControl] max=$max")

        sendVolumeState()
        logger(
            "[CTRL-Sony] volume end seq=${seq.orUnknown()} " +
                "cmd=$command costMs=${SystemClock.elapsedRealtime() - start}"
        )
    }

    fun sendVolumeState() {
        val state = createVolumeState()
        sendLine(state.toString())
        logger("[VolumeControl] sent volumeState")
    }

    override fun createVolumeState(): JSONObject {
        return JSONObject()
            .put("type", "volumeState")
            .put("current", audioManager.getStreamVolume(AudioManager.STREAM_MUSIC))
            .put("max", audioManager.getStreamMaxVolume(AudioManager.STREAM_MUSIC))
    }

    private fun findActiveMediaController(): android.media.session.MediaController? {
        val manager = mediaSessionManager ?: return null
        val listenerComponent = ComponentName(
            appContext,
            PlayerNotificationListenerService::class.java
        )

        val controllers = try {
            manager.getActiveSessions(listenerComponent)
        } catch (exception: Exception) {
            logger("[Seek]\ngetActiveSessions failed=${exception.message}")
            return null
        }

        val qqControllers = controllers.filter { it.packageName == QQ_MUSIC_PACKAGE }
        return qqControllers.firstOrNull {
            it.playbackState?.state == PlaybackState.STATE_PLAYING
        } ?: qqControllers.firstOrNull()
    }

    private fun String?.orUnknown(): String = this?.takeIf { it.isNotBlank() } ?: "unknown"

    private companion object {
        private const val QQ_MUSIC_PACKAGE = "com.tencent.qqmusic"
    }
}
