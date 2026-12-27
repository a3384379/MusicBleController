package com.example.playeragent.media

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

class PlayerAgentExecutionHubTest {

    @Test
    fun blockedArtworkCannotDelayCommandsOrGrowTheQueueWithoutLimit() {
        PlayerAgentExecutionHub("ArtworkTest").use { hub ->
            val started = CountDownLatch(1)
            val release = CountDownLatch(1)
            try {
                hub.artwork.execute {
                    started.countDown()
                    release.await(5, TimeUnit.SECONDS)
                }
                assertTrue(started.await(2, TimeUnit.SECONDS))
                val stale = List(8) { Runnable {} }
                stale.forEach(hub.artwork::execute)
                val rejected = runCatching { hub.artwork.execute {} }.exceptionOrNull()
                assertTrue(rejected is java.util.concurrent.RejectedExecutionException)
                stale.forEach { assertTrue(hub.removeQueuedArtwork(it)) }
                val latest = hub.artwork.submit<String> { "latest" }
                val command = hub.realtime.submit<String> { Thread.currentThread().name }
                assertEquals("ArtworkTest-Realtime", command.get(2, TimeUnit.SECONDS))
                release.countDown()
                assertEquals("latest", latest.get(2, TimeUnit.SECONDS))
            } finally {
                release.countDown()
            }
        }
    }

    @Test
    fun lanesUseBoundedNamedThreadsAndCloseTogether() {
        val hub = PlayerAgentExecutionHub("HubTest")
        val names = mutableListOf<String>()
        val latch = CountDownLatch(5)
        listOf(
            hub.realtime,
            hub.foregroundIO,
            hub.scheduled,
            hub.currentWord,
            hub.maintenance
        ).forEach { executor ->
            executor.execute {
                synchronized(names) { names += Thread.currentThread().name }
                latch.countDown()
            }
        }
        assertTrue(latch.await(2, TimeUnit.SECONDS))
        assertEquals(5, names.size)
        assertTrue(names.all { it.startsWith("HubTest-") })
        assertTrue(names.any { it == "HubTest-CurrentWord" })

        hub.close()
        assertTrue(hub.isShutdown())
    }
}
