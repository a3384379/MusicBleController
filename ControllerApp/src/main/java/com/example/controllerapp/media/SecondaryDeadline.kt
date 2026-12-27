package com.example.controllerapp.media

/** One wakeup for the earlier of two independent monotonic deadlines. */
internal class SecondaryDeadline(val startedAt: Long) {
    private val absolute = startedAt + 15_000L
    private var idle = startedAt + 3_000L
    fun remaining(now: Long) = (minOf(absolute, idle) - now).coerceAtLeast(0L)
    fun progress(now: Long): Boolean {
        if (remaining(now) == 0L) return false
        idle = now + 3_000L
        return true
    }
}
