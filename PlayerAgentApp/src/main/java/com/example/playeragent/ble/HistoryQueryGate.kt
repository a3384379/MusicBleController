package com.example.playeragent.ble

import java.util.IdentityHashMap
import java.util.concurrent.Executor
import java.util.concurrent.RejectedExecutionException

/** One response in flight plus one waiter per subscription. Never call out under the lock. */
internal class HistoryQueryGate(private val executor: Executor, private val now: () -> Long) {
    private class Work(val id: String, val type: String, val at: Long,
        val reject: (String) -> Unit, val run: (Ticket) -> Unit)

    class Ticket(val queuedMs: Long, val current: () -> Boolean, val finish: () -> Unit)
    private val pending = IdentityHashMap<Any, MutableList<Work>>()

    fun submit(link: Any, id: String, type: String, at: Long = now(),
               reject: (String) -> Unit, run: (Ticket) -> Unit) {
        val work = Work(id, type, at, reject, run)
        val busy = synchronized(this) {
            val list = pending.getOrPut(link) { mutableListOf() }
            if (list.any { it.id == id && it.type == type }) return
            if (list.size >= 2) true else {
                list.add(work)
                if (list.size > 1) return
                false
            }
        }
        if (busy) reject("history busy") else dispatch(link, work)
    }

    private fun dispatch(link: Any, work: Work) {
        fun current() = synchronized(this) { pending[link]?.firstOrNull() === work }
        fun finish() {
            val next = synchronized(this) {
                val list = pending[link] ?: return
                if (list.firstOrNull() !== work) return
                list.removeAt(0)
                if (list.isEmpty()) pending.remove(link)
                list.firstOrNull()
            }
            if (next != null) dispatch(link, next)
        }
        fun fail(reason: String) {
            try { if (current()) work.reject(reason) } finally { finish() }
        }
        try {
            executor.execute {
                if (!current()) return@execute
                val waited = now() - work.at
                if (waited >= 1000L) return@execute fail("history queue expired")
                try {
                    work.run(Ticket(waited, ::current, ::finish))
                } catch (e: Exception) {
                    fail(e.message ?: "query failed")
                }
            }
        } catch (_: RejectedExecutionException) {
            fail("history busy")
        }
    }

    @Synchronized fun invalidate(link: Any) { pending.remove(link) }
    @Synchronized fun clear() { pending.clear() }
}
