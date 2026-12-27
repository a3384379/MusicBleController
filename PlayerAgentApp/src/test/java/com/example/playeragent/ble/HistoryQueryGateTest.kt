package com.example.playeragent.ble

import com.example.playeragent.media.PlayerAgentExecutionHub
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.RejectedExecutionException
import org.junit.Assert.*
import org.junit.Test

class HistoryQueryGateTest {
    @Test fun independentLanesAndGracefulFlush() {
        val release = CountDownLatch(1)
        val entered = CountDownLatch(1)
        val done = CountDownLatch(2)
        val flushed = CountDownLatch(1)
        val hub = PlayerAgentExecutionHub()
        try {
            hub.maintenance.execute { entered.countDown(); release.await() }
            assertTrue(entered.await(2, TimeUnit.SECONDS))
            HistoryQueryGate(hub.historyQuery) { 0 }.submit(Any(), "id", "since", reject = { fail(it) }) {
                done.countDown()
                it.finish()
            }
            hub.historySample.execute { done.countDown() }
            assertTrue(done.await(2, TimeUnit.SECONDS))
            hub.historySample.execute { flushed.countDown() }
        } finally {
            release.countDown()
            hub.close()
        }
        assertEquals(0L, flushed.count)
        assertTrue(hub.isShutdown())
    }

    @Test fun dedupAndSubscriptionIsolation() {
        var now = 0L
        val gate = HistoryQueryGate({ it.run() }) { now }
        val a = Any()
        val b = Any()
        val tickets = mutableListOf<HistoryQueryGate.Ticket>()
        val errors = mutableListOf<String>()
        fun send(link: Any, id: String) = gate.submit(link, id, "page", reject = { errors.add(it) }) { tickets.add(it) }
        send(a, "1")
        send(a, "1")
        send(a, "2")
        send(a, "3")
        send(b, "1")
        assertEquals(2, tickets.size)
        assertEquals(listOf("history busy"), errors)
        now = 1000
        tickets.first().finish()
        assertEquals("history queue expired", errors.last())
        gate.invalidate(a)
        send(a, "1")
        tickets.first().finish()
        assertTrue(tickets.last().current())
        gate.clear()
        assertFalse(tickets.last().current())
        HistoryQueryGate({ throw RejectedExecutionException() }) { now }
            .submit(a, "1", "page", reject = { errors.add(it) }) { fail() }
        assertEquals(3, errors.size)
    }

    @Test fun segmentationAlwaysAdvancesAndReassembles() {
        val random = kotlin.random.Random(42)
        for (size in listOf(1, 9, 10, 99, 100, 301, 10000, 32000)) {
            val src = random.nextBytes(size)
            for (cap in listOf(1, 30, 182, 244, 512)) {
                val chunks = HistoryPacketizer.chunks(src, cap) { i, start, n ->
                    ByteArray(10 + i.toString().length) + src.copyOfRange(start, start+n)
                }
                if (cap == 1) assertNull(chunks) else {
                    val out = java.io.ByteArrayOutputStream()
                    requireNotNull(chunks).forEachIndexed { i, chunk ->
                        assertTrue(chunk.size <= cap)
                        val header = 10 + i.toString().length
                        out.write(chunk, header, chunk.size - header)
                    }
                    assertArrayEquals(src, out.toByteArray())
                }
            }
        }
    }
}
