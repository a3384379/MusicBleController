package com.example.playeragent.ble

import java.util.concurrent.Future
import java.util.concurrent.RejectedExecutionException

/**
 * One outstanding poll per subscription lifetime. A delayed tick schedules
 * from the actual read and never replays missed periods. Media notifications
 * already make an immediate read, so they only move the next deadline.
 */
internal class PlaybackPollScheduler(
    private val now: () -> Long,
    private val schedule: (Runnable, Long) -> Future<*>,
    private val poll: (PlaybackPollScheduler) -> Unit
) {
    private var task: Future<*>? = null
    private var revision = 0L
    private var stopped = false
    private var lastRead: Long? = null
    private var interval = BleGattServerManager.autoPushPollIntervalMs(null)

    @Synchronized fun start() {
        if (!stopped && task == null) arm(0)
    }

    @Synchronized fun stop() {
        stopped = true
        revision++
        task?.cancel(false)
        task = null
    }

    @Synchronized fun noteImmediateRead() {
        // Do not allocate a new timer on every notification in a burst.
        if (!stopped) lastRead = now()
    }

    @Synchronized fun updatePlaying(playing: Boolean?) {
        val currentInterval = BleGattServerManager.autoPushPollIntervalMs(playing)
        if (stopped || currentInterval == interval) return
        interval = currentInterval
        val last = lastRead ?: return
        arm((last + interval - now()).coerceAtLeast(0))
    }

    private fun arm(delayMs: Long) {
        val ticket = ++revision
        task?.cancel(false)
        task = try {
            schedule(Runnable { tick(ticket) }, delayMs)
        } catch (_: RejectedExecutionException) {
            // The owning service has already closed its scheduled executor.
            stopped = true
            null
        }
    }

    private fun tick(ticket: Long) {
        synchronized(this) {
            if (stopped || revision != ticket) return
            task = null
            val time = now()
            val remaining = lastRead?.let { it + interval - time } ?: 0L
            if (remaining > 0) {
                arm(remaining)
                return
            }
            lastRead = time
            arm(interval)
        }
        // No manager lock or media callback while the timer is locked.
        poll(this)
    }
}
