package com.example.playeragent.media

import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.Executor
import java.util.concurrent.RejectedExecutionException

class PlaybackReadCoordinatorTest {
    @Test
    fun sharedReadPreservesDeviceResponsesAndFollowsAnEventOnce() {
        val tasks = ArrayDeque<Runnable>()
        val received = mutableListOf<String>()
        var reads = 0
        lateinit var gate: PlaybackReadCoordinator<Int>
        gate = PlaybackReadCoordinator(Executor { tasks.addLast(it) }, {
            if (++reads == 1) {
                repeat(10) {
                    gate.invalidate()
                    gate.request("ui") { received.add("ui$it") }
                }
            }
            reads
        }, { throw it })
        for (key in listOf("auto", "direct:A", "reconnect:B")) {
            gate.request(key) { received.add("$key$it") }
        }
        assertEquals(1, tasks.size)
        tasks.removeFirst().run()
        assertEquals(2, reads)
        assertEquals(listOf("auto2", "direct:A2", "reconnect:B2", "ui2"), received)
        gate.request("auto") { fail("cleared callback") }
        gate.clear()
        tasks.removeFirst().run()
        assertEquals(2, reads)
    }

    @Test
    fun consumersHaveIndependentSnapshotsWithoutCopyingSoloReads() {
        val tasks = ArrayDeque<Runnable>()
        var copies = 0
        var reasons = emptyList<String>()
        val coordinator = PlaybackReadCoordinator(
            Executor { tasks.addLast(it) }, { mutableListOf(1) }, { throw it },
            copyForPeer = { copies++; it.toMutableList() },
            measured = { _, _, callers -> reasons = callers }
        )
        coordinator.request("auto") { it.clear() }
        tasks.removeFirst().run()
        assertEquals(0, copies)
        coordinator.request("ui") { it.clear() }
        coordinator.request("direct:private-address") { assertEquals(listOf(1), it) }
        tasks.removeFirst().run()
        assertEquals(1, copies)
        assertEquals(listOf("ui", "direct"), reasons)
    }

    @Test
    fun readerAndConsumerFailuresDoNotStrandOtherDevices() {
        var calls = 0
        var errors = 0
        val tasks = ArrayDeque<Runnable>()
        val gate = PlaybackReadCoordinator(Executor { tasks.addLast(it) }, {
            if (++calls == 1) error("injected")
            calls
        }, { errors++ })
        gate.request("one") { fail() }
        tasks.removeFirst().run()
        gate.request("one") { error("consumer") }
        var second = 0
        gate.request("two") { second = it }
        tasks.removeFirst().run()
        assertEquals(2, second)
        assertEquals(2, errors)
        val closing = PlaybackReadCoordinator(Executor { throw RejectedExecutionException() }, { 1 }, { errors++ })
        repeat(2) { closing.request("closed") { fail() } }
        assertEquals(4, errors)
    }
}
