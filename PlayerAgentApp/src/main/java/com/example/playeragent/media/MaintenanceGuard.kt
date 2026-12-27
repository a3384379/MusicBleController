package com.example.playeragent.media

import java.util.concurrent.CopyOnWriteArrayList

data class MaintenanceGuardSnapshot(
    val realtimeWindowActive: Boolean,
    val activeTrackId: String?,
    val windowReason: String?,
    val windowStartedAt: Long,
    val protectedUntil: Long,
    val pausedTasks: List<String>,
    val deferredTasks: List<String>,
    val maintenanceBusy: Boolean,
    val blockingTask: String?,
    val lastPauseAt: Long,
    val lastResumeAt: Long,
    val realtimeWindowCount: Int,
    val maintenancePausedCount: Int,
    val maintenanceDeferredCount: Int,
    val maintenanceBlockedCount: Int
)

private val windowTimer by lazy {
    java.util.concurrent.ScheduledThreadPoolExecutor(1) { task ->
        Thread(task, "MaintenanceWindow").apply { isDaemon = true }
    }.apply { removeOnCancelPolicy = true }
}

object MaintenanceGuard : MaintenanceWindows(
    { System.nanoTime() / 1_000_000L },
    { delay, task ->
        val future = windowTimer.schedule(Runnable { task() }, delay, java.util.concurrent.TimeUnit.MILLISECONDS)
        val cancel: () -> Unit = { future.cancel(false) }
        cancel
    }
)

open class MaintenanceWindows internal constructor(
    private val clock: () -> Long,
    private val schedule: (Long, () -> Unit) -> (() -> Unit)
) {
    private var timerRevision = 0L
    private var cancelTimer: (() -> Unit)? = null
    private var parseToken: Any? = null

    private val TRACK_CHANGED_WINDOW_MS = 8_000L
    private val FULL_LYRICS_WINDOW_MS = 5_000L
    private val YIELD_SLEEP_MS = 250L

    private val lock = Any()
    private val pausedTasks = linkedSetOf<String>()
    private val deferredTasks = linkedSetOf<String>()
    private val finishListeners = CopyOnWriteArrayList<() -> Unit>()

    private var activeTrackId: String? = null
    private var windowReason: String? = null
    private var windowStartedAt: Long = 0L
    private var protectedUntil: Long = 0L
    private var currentParseTrackId: String? = null
    private var blockingTask: String? = null
    private var lastPauseAt: Long = 0L
    private var lastResumeAt: Long = 0L
    private var realtimeWindowCount: Int = 0
    private var maintenancePausedCount: Int = 0
    private var maintenanceDeferredCount: Int = 0
    private var maintenanceBlockedCount: Int = 0

    fun onTrackChanged(trackId: String, logger: (String) -> Unit) {
        startRealtimeWindow("track_changed", trackId, TRACK_CHANGED_WINDOW_MS, logger)
    }

    fun onFullLyricsRequested(trackId: String, logger: (String) -> Unit) {
        startRealtimeWindow("get_full_lyrics", trackId, FULL_LYRICS_WINDOW_MS, logger)
    }

    fun onCurrentTrackParseStart(trackId: String, logger: (String) -> Unit): Any {
        val token = Any()
        synchronized(lock) {
            if (activeTrackId != null && !trackIdMatchesLocked(trackId, activeTrackId)) return token
            val now = clock()
            if (!isActiveLocked(now)) {
                startRealtimeWindowLocked("lyrics_parse", trackId, TRACK_CHANGED_WINDOW_MS, now, logger)
            }
            parseToken = token
            currentParseTrackId = trackId
        }
        logger("[MaintenanceGuard] current track parse priority=high trackId=$trackId")
        return token
    }

    fun onCurrentTrackParseEnd(token: Any, lyricsReady: Boolean, logger: (String) -> Unit) {
        val listeners = synchronized(lock) {
            if (token !== parseToken) return
            parseToken = null
            currentParseTrackId = null
            if (lyricsReady) endRealtimeWindowLocked("lyrics_ready", activeTrackId.orEmpty(), logger)
            else expireIfNeededLocked(logger).orEmpty()
        }
        listeners.forEach { it.invokeSafely() }
    }

    private fun armLocked(logger: (String) -> Unit) {
        cancelTimer?.invoke()
        val revision = ++timerRevision
        cancelTimer = schedule((protectedUntil - clock()).coerceAtLeast(0)) expiry@{
            val callbacks = synchronized(lock) {
                if (revision != timerRevision) return@expiry
                if (clock() < protectedUntil) armLocked(logger)
                expireIfNeededLocked(logger)
            }
            callbacks?.forEach { it.invokeSafely() }
        }
    }

    fun shouldDeferMaintenance(
        task: MaintenanceTaskType,
        logger: (String) -> Unit
    ): Boolean {
        val listenersToRun = synchronized(lock) {
            expireIfNeededLocked(logger)
        }
        listenersToRun?.forEach { it.invokeSafely() }
        synchronized(lock) {
            val now = clock()
            if (!isActiveLocked(now)) {
                return false
            }
            val taskName = task.name
            deferredTasks += taskName
            blockingTask = taskName
            maintenanceDeferredCount += 1
            maintenanceBlockedCount += 1
            logger("[MaintenanceGuard] defer task=$taskName reason=realtime_window")
            logger("[MaintenanceGuard] block maintenance task=$taskName reason=current_track_priority")
            return true
        }
    }

    fun currentTrackHasPriority(trackId: String, songKey: String = ""): Boolean {
        synchronized(lock) {
            val now = clock()
            if (!isActiveLocked(now)) {
                return false
            }
            val identity = trackId.ifBlank { songKey }
            return identity.isBlank() || trackIdMatchesLocked(identity, activeTrackId)
        }
    }

    fun yieldIfRealtimeWindow(
        task: MaintenanceTaskType,
        token: MaintenanceToken?,
        logger: (String) -> Unit
    ): Boolean {
        var pausedLogged = false
        while (true) {
            if (token?.cancelled == true) {
                return false
            }
            val listenersToRun = synchronized(lock) {
                expireIfNeededLocked(logger)
            }
            listenersToRun?.forEach { it.invokeSafely() }
            val shouldPause = synchronized(lock) {
                isActiveLocked(clock())
            }
            if (!shouldPause) {
                if (pausedLogged) {
                    synchronized(lock) {
                        pausedTasks -= task.name
                        lastResumeAt = clock()
                    }
                    logger("[MaintenanceGuard] resume task=${task.name} reason=realtime_window_end")
                }
                return true
            }
            if (!pausedLogged) {
                pausedLogged = true
                synchronized(lock) {
                    pausedTasks += task.name
                    blockingTask = task.name
                    lastPauseAt = clock()
                    maintenancePausedCount += 1
                }
                logger("[MaintenanceGuard] pause task=${task.name} reason=realtime_window")
            }
            try {
                Thread.sleep(YIELD_SLEEP_MS)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                return false
            }
        }
    }

    fun snapshot(maintenanceBusy: Boolean = QrcMaintenanceCoordinator.isRunning()): MaintenanceGuardSnapshot {
        synchronized(lock) {
            val wallOffset = System.currentTimeMillis() - clock()
            return MaintenanceGuardSnapshot(
                realtimeWindowActive = isActiveLocked(clock()),
                activeTrackId = activeTrackId,
                windowReason = windowReason,
                windowStartedAt = if (windowStartedAt == 0L) 0L else windowStartedAt + wallOffset,
                protectedUntil = if (protectedUntil == 0L) 0L else protectedUntil + wallOffset,
                pausedTasks = pausedTasks.toList(),
                deferredTasks = deferredTasks.toList(),
                maintenanceBusy = maintenanceBusy,
                blockingTask = blockingTask,
                lastPauseAt = if (lastPauseAt == 0L) 0L else lastPauseAt + wallOffset,
                lastResumeAt = if (lastResumeAt == 0L) 0L else lastResumeAt + wallOffset,
                realtimeWindowCount = realtimeWindowCount,
                maintenancePausedCount = maintenancePausedCount,
                maintenanceDeferredCount = maintenanceDeferredCount,
                maintenanceBlockedCount = maintenanceBlockedCount
            )
        }
    }

    fun addWindowEndListener(listener: () -> Unit) {
        finishListeners.addIfAbsent(listener)
    }

    fun removeWindowEndListener(listener: () -> Unit) {
        finishListeners -= listener
    }

    private fun startRealtimeWindow(
        reason: String,
        trackId: String,
        durationMs: Long,
        logger: (String) -> Unit
    ) {
        synchronized(lock) {
            startRealtimeWindowLocked(reason, trackId, durationMs, clock(), logger)
        }
    }

    private fun startRealtimeWindowLocked(
        reason: String,
        trackId: String,
        durationMs: Long,
        now: Long,
        logger: (String) -> Unit
    ) {
        if (reason == "track_changed") {
            currentParseTrackId = null
            parseToken = null
            protectedUntil = 0
        }
        val wasActive = isActiveLocked(now)
        val previousTrackId = activeTrackId
        val normalizedTrackId = trackId.ifBlank { activeTrackId.orEmpty() }
        activeTrackId = normalizedTrackId.ifBlank { null }
        windowReason = reason
        if (!wasActive || !trackIdMatchesLocked(previousTrackId, normalizedTrackId)) {
            windowStartedAt = now
            realtimeWindowCount += 1
            logger("[MaintenanceGuard] realtime window start reason=$reason trackId=$normalizedTrackId")
        }
        protectedUntil = maxOf(protectedUntil, now + durationMs)
        armLocked(logger)
    }

    private fun expireIfNeededLocked(logger: (String) -> Unit): List<() -> Unit>? {
        val now = clock()
        if (windowReason == null) {
            return null
        }
        if (now >= protectedUntil && parseToken == null) {
            return endRealtimeWindowLocked("timeout", activeTrackId.orEmpty(), logger)
        }
        return null
    }

    private fun endRealtimeWindowLocked(
        reason: String,
        trackId: String,
        logger: (String) -> Unit
    ): List<() -> Unit> {
        if (windowReason == null) return emptyList()
        timerRevision++
        cancelTimer?.invoke()
        cancelTimer = null
        val endedTrackId = trackId.ifBlank { activeTrackId.orEmpty() }
        logger("[MaintenanceGuard] realtime window end reason=$reason trackId=$endedTrackId")
        activeTrackId = null
        windowReason = null
        windowStartedAt = 0L
        protectedUntil = 0L
        currentParseTrackId = null
        blockingTask = null
        return finishListeners.toList()
    }

    private fun isActiveLocked(now: Long): Boolean {
        return (windowReason != null && protectedUntil > now) || parseToken != null
    }

    private fun trackIdMatchesLocked(left: String?, right: String?): Boolean {
        if (left.isNullOrBlank() || right.isNullOrBlank()) {
            return true
        }
        return left == right || left.startsWith(right) || right.startsWith(left)
    }

    private fun (() -> Unit).invokeSafely() {
        runCatching { invoke() }
    }
}
