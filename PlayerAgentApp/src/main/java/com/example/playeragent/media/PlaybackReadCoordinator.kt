package com.example.playeragent.media

import java.util.concurrent.Executor
import java.util.concurrent.RejectedExecutionException

/** One read in flight. Requests arriving during a read share it unless a media event invalidates it. */
internal class PlaybackReadCoordinator<T>(
    private val executor: Executor,
    private val read: () -> T,
    private val failed: (Exception) -> Unit,
    private val copyForPeer: (T) -> T = { it },
    private val measured: ((Long, Long, List<String>) -> Unit)? = null
) {
    private val pending = linkedMapOf<String, (T) -> Unit>()
    private var revision = 0L
    private var running = false

    @Synchronized fun invalidate() { revision++ }

    @Synchronized fun clear() {
        revision++
        pending.clear()
    }

    fun request(key: String, consume: (T) -> Unit) {
        synchronized(this) {
            pending[key] = consume
            if (running) return
            running = true
        }
        try {
            executor.execute(::drain)
        } catch (e: RejectedExecutionException) {
            synchronized(this) { running = false; pending.clear() }
            failed(e)
        }
    }

    private fun drain() {
        while (true) {
            val start = synchronized(this) {
                if (pending.isEmpty()) {
                    running = false
                    return
                }
                revision
            }
            val startedAt = System.nanoTime()
            val value = try { read() } catch (e: Exception) {
                synchronized(this) { if (revision == start) pending.clear() }
                failed(e)
                continue
            }
            val elapsed = System.nanoTime() - startedAt
            val consumers = synchronized(this) {
                if (start != revision) emptyMap()
                else pending.toMap().also { pending.clear() }
            }
            measured?.invoke(start, elapsed, consumers.keys.map { it.substringBefore(':') })
            // Hand ownership to the last consumer. The common single-poll path makes no copy.
            var remaining = consumers.size
            for (consume in consumers.values) {
                try {
                    consume(if (--remaining == 0) value else copyForPeer(value))
                } catch (e: Exception) {
                    failed(e)
                }
            }
        }
    }
}
