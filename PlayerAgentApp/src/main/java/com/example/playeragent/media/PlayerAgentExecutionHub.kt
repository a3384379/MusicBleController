package com.example.playeragent.media

import java.io.Closeable
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/** Service-scoped bounded execution lanes for Sony PlayerAgent work. */
class PlayerAgentExecutionHub(
    threadNamePrefix: String = "PlayerAgent"
) : Closeable {
    private val foregroundIndex = AtomicInteger(0)
    private val closed = AtomicBoolean(false)

    val realtime: ExecutorService = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "$threadNamePrefix-Realtime")
    }
    // Keep JPEG work off the control and lyric lanes. Bound retained bitmaps.
    val artwork = java.util.concurrent.ThreadPoolExecutor(
        1, 1, 0L, TimeUnit.MILLISECONDS, java.util.concurrent.ArrayBlockingQueue(8),
        java.util.concurrent.ThreadFactory { Thread(it, "$threadNamePrefix-Artwork") }
    )
    val foregroundIO: ExecutorService = Executors.newFixedThreadPool(2) { runnable ->
        Thread(runnable, "$threadNamePrefix-ForegroundIO-${foregroundIndex.incrementAndGet()}")
    }
    val scheduled: ScheduledExecutorService = Executors.newSingleThreadScheduledExecutor { runnable ->
        Thread(runnable, "$threadNamePrefix-Scheduled")
    }
    val currentWord: ScheduledExecutorService =
        Executors.newSingleThreadScheduledExecutor { runnable ->
            Thread(runnable, "$threadNamePrefix-CurrentWord")
        }
    // The two controllers must not serialize behind a stalled media session read.
    private val secondaryIndex = AtomicInteger()
    val secondary = java.util.concurrent.ThreadPoolExecutor(
        2, 2, 0L, TimeUnit.MILLISECONDS, java.util.concurrent.ArrayBlockingQueue(4),
        java.util.concurrent.ThreadFactory { Thread(it, "$threadNamePrefix-Secondary-${secondaryIndex.incrementAndGet()}") }
    )
    val historyQuery = java.util.concurrent.ThreadPoolExecutor(
        1, 1, 0L, TimeUnit.MILLISECONDS, java.util.concurrent.ArrayBlockingQueue(4),
        java.util.concurrent.ThreadFactory { Thread(it, "$threadNamePrefix-HistoryQuery") }
    )
    val historySample: ExecutorService = Executors.newSingleThreadExecutor {
        Thread(it, "$threadNamePrefix-HistorySample")
    }
    val maintenance: ExecutorService = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "$threadNamePrefix-Maintenance").apply {
            priority = Thread.MIN_PRIORITY
        }
    }

    fun removeQueuedArtwork(task: Runnable): Boolean = artwork.remove(task)

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        historySample.shutdown() // preserve the last queued session write
        executors().filterNot { it === historySample }.forEach(ExecutorService::shutdownNow)
        val deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(SHUTDOWN_WAIT_MS)
        executors().forEach { executor ->
            val remaining = deadline - System.nanoTime()
            if (remaining > 0L) {
                runCatching { executor.awaitTermination(remaining, TimeUnit.NANOSECONDS) }
            }
        }
        if (!historySample.isTerminated) {
            // The worker keeps draining after the shared shutdown budget expires.
            System.err.println("[History] flush pending after shutdown budget")
        }
    }

    fun isShutdown(): Boolean = executors().all(ExecutorService::isShutdown)

    private fun executors(): List<ExecutorService> =
        listOf(historySample, historyQuery, secondary, realtime, artwork, foregroundIO, scheduled, currentWord, maintenance)

    companion object {
        private const val SHUTDOWN_WAIT_MS = 1_500L
    }
}
