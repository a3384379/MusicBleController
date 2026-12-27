package com.example.playeragent.debug

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import com.example.playeragent.ble.SecondaryPacer
import com.example.playeragent.service.PlayerAgentForegroundService

/** Shell-only, debug-only, process-local pilot. Never cold-start playback. */
class SecondaryPacingReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != PlayerAgentForegroundService.ACTION_SECONDARY_PACING ||
            !PlayerAgentForegroundService.isRunning()) return
        val mode = SecondaryPacer.Mode.entries.firstOrNull { it.name == intent.getStringExtra("mode") } ?: return
        context.startService(Intent(context, PlayerAgentForegroundService::class.java)
            .setAction(intent.action).putExtra("mode", mode.name))
    }
}
