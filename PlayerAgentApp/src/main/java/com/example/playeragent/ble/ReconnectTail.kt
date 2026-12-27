package com.example.playeragent.ble

/** Delay secondary pushes without occupying a control or media worker. */
internal class ReconnectTail(
    private val now: () -> Long,
    private val post: (Any, Long, Runnable) -> Boolean,
    private val cancel: (Any) -> Unit
) {
    fun schedule(subscription: Any, valid: () -> Boolean, publish: () -> Unit): Boolean {
        cancel(subscription)
        return post(subscription, now() + DELAY_MS, Runnable {
            if (valid()) publish()
        })
    }

    companion object {
        const val DELAY_MS = 350L
    }
}
