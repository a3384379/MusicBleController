package com.example.playeragent.media

import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

class MaintenanceResumeTest {
    @Test fun deferredSliceRechecksForegroundAndNeverClaimsTwice() {
        val hub = PlayerAgentExecutionHub()
        val live = java.util.concurrent.atomic.AtomicReference("none")
        val order = java.util.concurrent.CopyOnWriteArrayList<String>()
        val done = CountDownLatch(12)
        val manager = QrcIncrementalPrebuildManager(ApplicationProvider.getApplicationContext(),
            logger = {}, statusListener = {}, executionHub = hub, groupProcessor = { id, _ -> order.add(id) },
            foregroundMatch = { it == live.get() }, onBatchProcessed = { ids -> ids.forEach { _ -> done.countDown() } })
        fun finish() {
            val token = MaintenanceGuard.onCurrentTrackParseStart("fixture") {}
            MaintenanceGuard.onCurrentTrackParseEnd(token, true) {}
        }
        try {
            MaintenanceGuard.onTrackChanged("fixture") {}
            manager.processGroups((1..12).map { "group$it" }.toSet())
            hub.maintenance.submit {}.get(2, TimeUnit.SECONDS)
            assertTrue(order.isEmpty())
            live.set("group12")
            manager.processGroups(setOf("group12"))
            finish()
            assertTrue(done.await(3, TimeUnit.SECONDS))
            assertEquals("group12", order.first())
            assertEquals(12, order.size)
            assertEquals(12, order.distinct().size)
        } finally { manager.stop(); finish(); hub.close() }
    }

    @Test fun throttleResumesOnceAndStopSuppressesOldWakeup() {
        val hub = PlayerAgentExecutionHub()
        val handled = java.util.concurrent.CopyOnWriteArrayList<String>()
        val firstTen = CountDownLatch(1)
        val all = CountDownLatch(12)
        val manager = QrcIncrementalPrebuildManager(ApplicationProvider.getApplicationContext(),
            logger = {}, statusListener = {}, executionHub = hub, groupProcessor = { id, _ ->
                handled.add(id)
                if (handled.size == 10) {
                    MaintenanceGuard.onTrackChanged("fixture") {}
                    firstTen.countDown()
                }
            }, onBatchProcessed = { ids -> ids.forEach { _ -> all.countDown() } })
        fun finish() {
            val token = MaintenanceGuard.onCurrentTrackParseStart("fixture") {}
            MaintenanceGuard.onCurrentTrackParseEnd(token, true) {}
        }
        try {
            manager.processGroups((1..12).map { "group$it" }.toSet())
            assertTrue(firstTen.await(3, TimeUnit.SECONDS))
            hub.scheduled.schedule({}, 400, TimeUnit.MILLISECONDS).get(2, TimeUnit.SECONDS)
            hub.maintenance.submit {}.get(2, TimeUnit.SECONDS)
            assertEquals(10, handled.size)
            manager.processGroups(setOf("group11", "group12"))
            finish()
            assertTrue(all.await(3, TimeUnit.SECONDS))
            assertEquals(12, handled.distinct().size)
            assertEquals(12, handled.size)
            MaintenanceGuard.onTrackChanged("fixture") {}
            manager.processGroups(setOf("cancel"))
            hub.maintenance.submit {}.get(2, TimeUnit.SECONDS)
            manager.stop()
            finish()
            hub.maintenance.submit {}.get(2, TimeUnit.SECONDS)
            assertEquals(12, handled.size)
        } finally { manager.stop(); finish(); hub.close() }
    }
}
