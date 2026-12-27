package com.example.playeragent.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.FutureTask
import java.util.concurrent.RejectedExecutionException

class PlaybackPollSchedulerTest {
    private class Event(val at: Long, val body: Runnable) {
        val future = FutureTask(body, Unit)
    }

    private class Clock {
        var now = 0L
        val events = mutableListOf<Event>()
        val polls = mutableListOf<Long>()
        val scheduler = PlaybackPollScheduler(
            now = { now },
            schedule = { body, delay ->
                Event(now + delay, body).also { events += it }.future
            },
            poll = { polls += now }
        )

        fun fire(at: Long) {
            val event = events.last()
            assertTrue(event.at <= at)
            now = at
            event.future.run()
        }
    }

    @Test fun pausedPollsWakeAtFiveSecondsAndResumeImmediatelyOnNotification() {
        val clock = Clock()
        val timer = clock.scheduler
        timer.start()
        timer.start()
        assertEquals(1, clock.events.size)
        clock.fire(0)
        val old = clock.events.last()
        assertEquals(1_000L, old.at)
        clock.now = 150L
        timer.updatePlaying(false)
        assertTrue(old.future.isCancelled)
        assertEquals(5_000L, clock.events.last().at)
        old.body.run() // callback already dequeued when the cadence changed
        assertEquals(listOf(0L), clock.polls)
        clock.fire(5_000)
        assertEquals(10_000L, clock.events.last().at)
        val before = clock.events.size
        clock.now = 5_200
        repeat(362) { timer.noteImmediateRead() }
        assertEquals(before, clock.events.size)
        timer.updatePlaying(true)
        assertEquals(6_200L, clock.events.last().at)
        clock.fire(6_200)
        assertEquals(listOf(0L, 5_000L, 6_200L), clock.polls)
    }

    @Test fun missedDeadlinesDoNotReplayAndOldTimerCannotReadOnNewLink() {
        val clock = Clock()
        val timer = clock.scheduler
        timer.start()
        clock.fire(0)
        clock.fire(65_000)
        assertEquals(listOf(0L, 65_000L), clock.polls)
        assertEquals(66_000L, clock.events.last().at)
        clock.now = 65_999
        timer.noteImmediateRead()
        clock.fire(66_000)
        assertEquals(66_999L, clock.events.last().at)
        assertEquals(2, clock.polls.size)
        timer.updatePlaying(false)
        timer.updatePlaying(null)
        assertEquals(66_999L, clock.events.last().at)
        val old = clock.events.last()
        timer.stop()
        timer.noteImmediateRead()
        timer.updatePlaying(false)
        old.body.run()
        assertTrue(old.future.isCancelled)
        assertEquals(2, clock.polls.size)
    }

    @Test fun executorShutdownDuringRearmStopsCleanly() {
        var attempts = 0
        val timer = PlaybackPollScheduler({ 0L }, { _, _ ->
            attempts++
            throw RejectedExecutionException()
        }, { error("shutdown queue must not poll") })
        timer.start()
        timer.start()
        timer.stop()
        assertEquals(1, attempts)
    }
}
