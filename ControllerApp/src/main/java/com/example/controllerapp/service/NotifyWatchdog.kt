package com.example.controllerapp.service

import com.example.controllerapp.model.ConnectionState

internal class NotifyWatchdog {
    enum class Action { NONE, PROBE, RETRY, RECONNECT }

    private var generation = 0L
    private var lastHeartbeat = 0L
    private var probeAtMs: Long? = null
    private var failures = 0

    fun poll(connection: ConnectionState, playing: Boolean, heartbeat: Long, now: Long): Action {
        val threshold = if (playing) 15_000L else 30_000L
        val fresh = !connection.connected || now - heartbeat < threshold
        if (fresh || generation != connection.generation || lastHeartbeat != heartbeat) {
            generation = connection.generation
            lastHeartbeat = heartbeat
            probeAtMs = null
            failures = 0
        }
        if (fresh) return Action.NONE
        val probe = probeAtMs
        if (probe != null && now - probe < 5_000L) return Action.NONE
        probeAtMs = now
        if (probe == null) return Action.PROBE
        failures++
        return if (failures >= 2) Action.RECONNECT else Action.RETRY
    }
}
