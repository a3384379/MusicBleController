package com.example.controllerapp.service

import android.app.Notification
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.support.v4.media.session.MediaSessionCompat
import androidx.core.app.NotificationCompat
import com.example.controllerapp.MainActivity

internal class ControllerNotificationFactory(private val context: Context) {
    companion object {
        const val CHANNEL_ID = "sony_controller_connection"
    }

    private val openIntent = PendingIntent.getActivity(
        context, 0, Intent(context, MainActivity::class.java),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
    )
    private val previous by lazy { actionIntent(ControllerConnectionService.ACTION_PREVIOUS, 1) }
    private val playPause by lazy { actionIntent(ControllerConnectionService.ACTION_PLAY_PAUSE, 2) }
    private val next by lazy { actionIntent(ControllerConnectionService.ACTION_NEXT, 3) }
    private val reconnect by lazy { actionIntent(ControllerConnectionService.ACTION_RECONNECT, 4) }

    fun build(content: ControllerNotification, sessionToken: MediaSessionCompat.Token): Notification {
        val style = androidx.media.app.NotificationCompat.MediaStyle().setMediaSession(sessionToken)
        // RemoteViews rejects any index outside the actual action list.
        if (content.connected) style.setShowActionsInCompactView(0, 1, 2)
        else style.setShowActionsInCompactView(0)
        val builder = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
            .setContentTitle(content.title)
            .setContentText(content.subtitle)
            .setContentIntent(openIntent)
            .setOnlyAlertOnce(true)
            .setOngoing(true)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setCategory(NotificationCompat.CATEGORY_TRANSPORT)
            .setStyle(style)
        content.bitmap?.let(builder::setLargeIcon)
        if (content.connected) {
            builder
                .addAction(android.R.drawable.ic_media_previous, "上一首", previous)
                .addAction(
                    if (content.isPlaying) android.R.drawable.ic_media_pause
                    else android.R.drawable.ic_media_play,
                    if (content.isPlaying) "暂停" else "播放",
                    playPause
                )
                .addAction(android.R.drawable.ic_media_next, "下一首", next)
        } else {
            builder.addAction(android.R.drawable.stat_sys_data_bluetooth, "重新连接", reconnect)
        }
        return builder.build()
    }

    fun bootstrap(): Notification = NotificationCompat.Builder(context, CHANNEL_ID)
        .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
        .setContentTitle("正在连接 Sony")
        .setContentText("QQ 音乐控制服务正在启动")
        .setContentIntent(openIntent)
        .setOnlyAlertOnce(true)
        .setOngoing(true)
        .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
        .setCategory(NotificationCompat.CATEGORY_TRANSPORT)
        .build()

    private fun actionIntent(action: String, requestCode: Int): PendingIntent =
        PendingIntent.getService(
            context,
            requestCode,
            Intent(context, ControllerConnectionService::class.java).setAction(action),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
}
