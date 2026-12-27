package com.example.playeragent.media

internal class QueueObservation {
    data class Key(val session: Any, val track: PredictiveMediaTrack, val generation: Long, val active: Long)
    @Volatile var revision = 0L
        private set
    private var last: Key? = null
    private var at = 0L
    private var logged: Key? = null
    private var loggedAt = 0L
    var reads = 0L
        private set
    var elapsedMs = 0L
        private set
    var nonEmpty = 0L
        private set
    var withActiveId = 0L
        private set
    var hits = 0L
        private set

    @Synchronized fun invalidate() {
        revision++
        last = null
        logged = null
    }

    inline fun diagnose(enabled: Boolean, key: Key, now: Long, inspect: () -> Unit) {
        if (enabled && shouldLog(key, now)) inspect()
    }

    @Synchronized fun shouldLog(key: Key, now: Long): Boolean {
        if (logged == key && now - loggedAt in 0 until 60_000L) return false
        logged = key
        loggedAt = now
        return true
    }

    @Synchronized fun reusable(key: Key, now: Long) =
        key == last && key.active >= 0L && now - at in 0 until 2_000L

    @Synchronized fun summary() = "reads=$reads elapsedMs=$elapsedMs nonEmpty=$nonEmpty " +
        "activeIds=$withActiveId candidates=$hits"

    @Synchronized fun record(key: Key, now: Long, elapsed: Long, present: Boolean, hit: Boolean) {
        last = key
        at = now
        reads++
        elapsedMs += elapsed
        if (present) nonEmpty++
        if (key.active >= 0L) withActiveId++
        if (hit) hits++
    }
}
