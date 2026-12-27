package com.example.controllerapp

import android.content.Context
import android.graphics.Bitmap
import com.example.controllerapp.media.ArtworkCache
import com.example.controllerapp.model.ArtworkQuality
import com.example.controllerapp.model.LyricDisplayMode
import com.example.controllerapp.model.SecondaryPhase
import com.example.controllerapp.model.ConnectionPhase
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import android.content.ContextWrapper
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.example.controllerapp.data.ControllerLogStore
import com.example.controllerapp.data.ControllerPreferences
import com.example.controllerapp.data.NowPlayingSnapshotStore
import com.example.controllerapp.model.PlaybackState
import kotlinx.coroutines.CoroutineDispatcher
import java.util.concurrent.LinkedBlockingQueue
import kotlin.coroutines.CoroutineContext
import com.example.controllerapp.data.PlaybackHistoryDatabase
import com.example.controllerapp.model.ConnectionHealth
import com.example.controllerapp.protocol.ControllerProtocolCodec
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.Collections
import java.util.zip.Deflater

@RunWith(AndroidJUnit4::class)
class ControllerRepositoryProtocolTest {
    @Test
    fun linkLossStopsTheClockUntilNewPlaybackEvenWithQueuedNotifications() = runBlocking {
        repository.onTransportReady("Sony", "00:11:22:33:44:55", 185)
        liveTrack("same")
        fun playingAt(position: Long) = repository.handleNotification(
            json("type" to "playbackState", "playing" to true, "position" to position, "duration" to 180_000L)
        )
        playingAt(2000L)
        await { repository.playback.value.isPlaying && repository.playback.value.trackId == "same" }

        // Occupy the real media reducer while the link changes. Neither stopping
        // the clock nor sealing the old callbacks can depend on that queue draining.
        val blocked = CountDownLatch(1)
        val release = CountDownLatch(1)
        repository.attachTransport { payload ->
            val command = JSONObject(String(payload, Charsets.UTF_8))
            commands += command
            if (command.optString("cmd") == "GET_LOGS") {
                blocked.countDown()
                check(release.await(5, TimeUnit.SECONDS))
            }
            true
        }
        val frozen: Long
        try {
            repository.requestSonyLogs()
            assertTrue(blocked.await(5, TimeUnit.SECONDS))
            playingAt(90_000L)
            val now = android.os.SystemClock.elapsedRealtime()
            val before = repository.displayedPositionMs(now)
            repository.updateConnectionPhase(ConnectionPhase.RECONNECTING)
            val stopped = repository.playback.value
            assertFalse("clock still running after link loss", stopped.isPlaying)
            frozen = stopped.positionMs
            assertTrue(frozen >= before)
            assertEquals(frozen, repository.displayedPositionMs(now + 60_000L))
            assertEquals("same", stopped.trackId)
            repository.updateConnectionPhase(ConnectionPhase.DISCONNECTED)
            repository.onTransportReady("Sony", "00:11:22:33:44:55", 185)
            liveTrack("same", "fresh metadata")
        } finally {
            release.countDown()
        }
        await { repository.playback.value.title == "fresh metadata" }
        assertFalse(repository.playback.value.isPlaying)
        assertEquals(frozen, repository.displayedPositionMs(android.os.SystemClock.elapsedRealtime() + 60_000L))
        playingAt(7000L)
        await { repository.playback.value.isPlaying && repository.playback.value.positionMs == 7000L }
        val anchor = repository.playback.value.receivedAtElapsedMs
        assertEquals(8000L, repository.displayedPositionMs(anchor + 1000L))
    }

    @Test
    fun transportReplacementWithoutAnIntermediateDisconnectAlsoFreezesPlayback() = runBlocking {
        repository.onTransportReady("Sony", "00:11:22:33:44:55", 185)
        repository.handleNotification(json("type" to "playbackState", "playing" to true,
            "position" to 44_999L, "duration" to 45_000L))
        await { repository.playback.value.isPlaying }
        val link = repository.connection.value.generation
        repository.onTransportReady("Sony", "00:11:22:33:44:55", 185)
        assertEquals(link + 1, repository.connection.value.generation)
        assertFalse("old playback survived link replacement", repository.playback.value.isPlaying)
        assertTrue(repository.playback.value.positionMs in 44_999L..45_000L)
        playAt(123L)
        await { repository.playback.value.positionMs == 123L }
        repository.updateConnectionPhase(ConnectionPhase.DISCONNECTED)
        assertEquals(123L, repository.displayedPositionMs(Long.MAX_VALUE))
    }

    @Test
    fun healthyPacketBurstUpdatesHeartbeatWithoutRepublishingConnectionAndRecoversOnce() = runBlocking {
        repository.onTransportReady("Sony", "00:11:22:33:44:55", 185)
        await { auditCount("CLIENT_CAPABILITIES") == 1 }
        val initial = repository.connection.value
        val heartbeat = repository.lastNotifyElapsedMs
        delay(5)
        val chunk = json("type" to "lyricSecondaryPart", "transferId" to "stale")
        repeat(362) { repository.handleNotification(chunk) }
        assertTrue(repository.lastNotifyElapsedMs > heartbeat)
        assertTrue(initial === repository.connection.value)
        repository.markHealth(ConnectionHealth.SUSPECT)
        repository.handleNotification(chunk)
        val recovered = repository.connection.value
        assertEquals(ConnectionHealth.HEALTHY, recovered.health)
        repository.handleNotification(chunk)
        assertTrue(recovered === repository.connection.value)
        repository.updateConnectionPhase(ConnectionPhase.DISCONNECTED)
        val last = repository.lastNotifyElapsedMs
        delay(5)
        repository.handleNotification(chunk)
        assertEquals(last, repository.lastNotifyElapsedMs)
        assertEquals(ConnectionHealth.DISCONNECTED, repository.connection.value.health)
    }

    private fun auditCount(type: String) = synchronized(commands) {
        commands.count { it.optString("cmd") == type }
    }
    @Test
    fun missingAckFallsBackAndLateAckDoesNotDuplicate() = runBlocking {
        repository.onTransportReady("Sony", "00:11:22:33:44:55", 517)
        repository.handleNotification(json("type" to "trackInfo", "trackId" to "fixture",
            "generation" to 1L, "title" to "Fixture", "artist" to "Artist"))
        await { repository.playback.value.trackId == "fixture" }
        await { auditCount("GET_FULL_LYRICS") == 1 }
        val request = synchronized(commands) { commands.first { it.optString("cmd") == "GET_FULL_LYRICS" } }
        assertTrue(!request.has("format"))
        repository.handleNotification(json("type" to "clientCapabilitiesAck", "protocolVersion" to 2, "fullLyricsZlib" to true))
        delay(150)
        assertEquals(1, auditCount("GET_FULL_LYRICS"))
    }

    @Test
    fun reconnectAndDuplicateAckDoNotReplayOldLinkRequests() = runBlocking {
        repository.onTransportReady("Sony", "00:11:22:33:44:55", 517)
        await { auditCount("CLIENT_CAPABILITIES") == 1 }
        repository.onTransportReady("Sony", "00:11:22:33:44:55", 517)
        await { auditCount("CLIENT_CAPABILITIES") == 2 }
        repeat(2) {
            repository.handleNotification(json("type" to "clientCapabilitiesAck",
                "protocolVersion" to 2, "fullLyricsZlib" to true))
        }
        delay(400)
        assertEquals(0, auditCount("GET_FULL_LYRICS"))
        repository.handleNotification(json("type" to "trackInfo", "trackId" to "live", "generation" to 2L))
        await { auditCount("GET_FULL_LYRICS") == 1 }
        val request = synchronized(commands) { commands.first { it.optString("cmd") == "GET_FULL_LYRICS" } }
        assertEquals("zlib-json-v1", request.getString("format"))
    }

    @Test
    fun stalledDiskCannotBlockMemoryHitAndFailedWriteDoesNotStopQueue() = runBlocking {
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        var calls = 0
        val isolated = object : ContextWrapper(ApplicationProvider.getApplicationContext<Context>()) {
            override fun getFilesDir() = root
        }
        val cache = ArtworkCache(isolated) {
            if (++calls == 1) {
                started.countDown()
                check(release.await(4, TimeUnit.SECONDS))
                throw java.io.IOException("injected")
            }
        }
        val image = Bitmap.createBitmap(64, 64, Bitmap.Config.ARGB_8888)
        val bytes = ByteArrayOutputStream().also { image.compress(Bitmap.CompressFormat.JPEG, 95, it) }.toByteArray()
        try {
            cache.store(this, "first", ArtworkQuality.HQ, bytes, image, 780)
            assertTrue(started.await(2, TimeUnit.SECONDS))
            assertTrue(cache.peekBest("first", 780)?.bitmap === image)
            repeat(5) { cache.store(this, "next", ArtworkQuality.HQ, bytes, image, 780) }
        } finally {
            release.countDown()
        }
        await { File(root, "album_art_cache").listFiles().orEmpty().any { it.extension == "json" } }
        cache.remove("next")
        assertEquals(2, calls)
        assertEquals(0, cache.cacheStats().first)
        assertTrue(File(root, "album_art_cache").listFiles().orEmpty().none { it.extension == "tmp" })
    }

    @Test
    fun rejectedCapabilityWriteStillAllowsFallbackAndExplicitRetry() = runBlocking {
        repository.attachTransport { bytes ->
            val message = JSONObject(String(bytes, Charsets.UTF_8))
            commands += message
            message.optString("cmd") != "CLIENT_CAPABILITIES"
        }
        repository.onTransportReady("Sony", "00:11:22:33:44:55", 517)
        repository.handleNotification(json("type" to "trackInfo", "trackId" to "live", "generation" to 1L))
        await { auditCount("GET_FULL_LYRICS") == 1 }
        repository.retryLyrics()
        await { auditCount("GET_FULL_LYRICS") == 2 }
        assertTrue(synchronized(commands) {
            commands.filter { it.optString("cmd") == "GET_FULL_LYRICS" }.all { !it.has("format") }
        })
    }

    private lateinit var database: PlaybackHistoryDatabase
    private lateinit var preferences: ControllerPreferences
    private var originalMode: LyricDisplayMode? = null
    private lateinit var repository: ControllerRepository
    private lateinit var logStore: ControllerLogStore
    private lateinit var root: File
    private lateinit var isolated: Context
    private val commands = Collections.synchronizedList(mutableListOf<JSONObject>())

    @Before
    fun setUp() {
        val base = ApplicationProvider.getApplicationContext<Context>()
        root = File(base.cacheDir, "repository-protocol-test-${System.nanoTime()}").apply {
            mkdirs()
        }
        isolated = object : ContextWrapper(base) {
            override fun getApplicationContext(): Context = this
            override fun getFilesDir(): File = root
        }
        database = Room.inMemoryDatabaseBuilder(
            base,
            PlaybackHistoryDatabase::class.java
        ).build()
        logStore = ControllerLogStore(isolated)
        preferences = ControllerPreferences(isolated)
        repository = ControllerRepository(
            isolated,
            preferences,
            database.historyDao(),
            logStore
        )
        repository.attachTransport { bytes ->
            commands += JSONObject(String(bytes, Charsets.UTF_8))
            true
        }
    }

    @After
    fun tearDown() {
        repository.close()
        originalMode?.let { runBlocking { preferences.setLyricDisplayMode(it) } }
        database.close()
        logStore.close()
        assertTrue("log worker did not stop", logStore.awaitClosed(5_000L))
        root.deleteRecursively()
    }

    private class HeldDisk : CoroutineDispatcher() {
        val pending = LinkedBlockingQueue<Runnable>()
        override fun dispatch(context: CoroutineContext, block: Runnable) {
            pending.add(block)
        }

        fun finishOne() {
            checkNotNull(pending.poll(3L, TimeUnit.SECONDS)) { "no disk request" }.run()
        }
    }

    private fun liveTrack(id: String, title: String = id) {
        repository.handleNotification(json("type" to "trackInfo", "trackId" to id,
            "generation" to 7L, "title" to title))
    }

    private fun playAt(position: Long) {
        repository.handleNotification(json("type" to "playbackState", "playing" to false,
            "position" to position, "duration" to 45_000L))
    }

    @Test
    fun delayedRestoreCannotOverwriteLiveAndSlowWritesCoalesceToLastSnapshot() = runBlocking {
        repository.close()
        val store = NowPlayingSnapshotStore(isolated)
        store.save(PlaybackState(trackId = "old", title = "old"), emptyList(), "old")
        val disk = HeldDisk()
        repository = ControllerRepository(isolated, preferences, database.historyDao(), logStore,
            snapshotDispatcher = disk)
        await { disk.pending.isNotEmpty() } // suspend the startup read
        repository.onTransportReady("Sony", "00:11:22:33:44:55", 185)
        liveTrack("song-1", "initial")
        liveTrack("song-1", "corrected")
        playAt(2_000L)
        await { repository.playback.value.positionMs == 2_000L }
        disk.finishOne()
        await { disk.pending.isNotEmpty() } // first save blocked in IO
        assertEquals("corrected", repository.playback.value.title)
        assertFalse(repository.playback.value.restoredSnapshot)
        liveTrack("song-2")
        playAt(5_000L)
        playAt(6_000L)
        await { repository.playback.value.positionMs == 6_000L }
        assertEquals(1, disk.pending.size)
        disk.finishOne()
        assertEquals("corrected", store.load()?.playback?.title)
        disk.finishOne()
        val saved = checkNotNull(store.load())
        assertEquals("song-2", saved.playback.trackId)
        assertEquals(6_000L, saved.playback.positionMs)
        playAt(6_000L)
        delay(550L)
        assertTrue("unchanged paused state caused disk IO", disk.pending.isEmpty())
        liveTrack("")
        disk.finishOne()
        assertTrue(store.load() == null)
    }

    @Test
    fun snapshotWriteFailureKeepsGoodCopyAndWriterCanRecover() = runBlocking {
        val store = NowPlayingSnapshotStore(isolated)
        store.save(PlaybackState(trackId = "good", title = "good"), emptyList(), "")
        val obstruction = File(root, "LastNowPlayingSnapshot-v1.json.tmp")
        assertTrue(obstruction.mkdir())
        assertTrue(File(obstruction, "block").createNewFile())
        repository.onTransportReady("Sony", "00:11:22:33:44:55", 185)
        liveTrack("blocked")
        await { repository.playback.value.trackId == "blocked" }
        delay(650L)
        assertEquals("good", store.load()?.playback?.trackId)
        assertTrue(obstruction.deleteRecursively())
        liveTrack("recovered")
        repeat(100) {
            if (store.load()?.playback?.trackId == "recovered") return@runBlocking
            delay(20L)
        }
        assertEquals("recovered", store.load()?.playback?.trackId)
    }

    @Test
    fun legacyDuplicatesAndStaleEndDoNotDisplaceWindowOrDropOtherLanguage() = runBlocking {
        selectMode(LyricDisplayMode.ORIGINAL_TRANSLATION)
        repository.onTransportReady("Sony", "00:11:22:33:44:55", 185)
        liveTrack("song-1")
        fun window(kind: String, id: String) = repository.handleNotification(
            json("type" to "lyricWindow$kind", "trackId" to "song-1", "generation" to 7L,
                "transferId" to id, "count" to 1, "index" to 3, "text" to "window"))
        window("Start", "live")
        window("Chunk", "live")
        window("End", "late")
        window("End", "live")
        await { repository.lyrics.value.lines.singleOrNull()?.text == "window" }
        fun legacy(kind: String, id: String = "song-1", gen: Long = 7L, line: Int = 0) =
            repository.handleNotification(json("type" to "fullLyrics$kind", "trackId" to id,
                "generation" to gen, "count" to 10, "index" to line, "timeMs" to line * 1_000L,
                "text" to "line$line", "translation" to "临时$line", "romanization" to "roma$line"))
        legacy("Start")
        repeat(10) { legacy("Chunk", line = 9) }
        legacy("End", "old")
        legacy("End", gen = 6L)
        legacy("Start", gen = 6L)
        for (index in 8 downTo 0) legacy("Chunk", line = index)
        legacy("End")
        await { auditCount("GET_LYRIC_SECONDARY") == 1 }
        val all = repository.lyrics.value
        assertTrue(all.isFinal)
        assertEquals((0..9).toList(), all.lines.map { it.index })
        assertEquals("临时9", all.lines.last().translation)
        secondary("Unavailable", reason = "not available")
        await { status()?.phase == SecondaryPhase.UNAVAILABLE }
        val clean = repository.lyrics.value.lines
        assertTrue(clean.all { it.translation == null && it.romanization == "roma${it.index}" })
        assertEquals("line9", clean.last().text)
        val store = NowPlayingSnapshotStore(isolated)
        delay(600L)
        val cached = checkNotNull(store.load())
        assertEquals(5, cached.lines.size)
        assertTrue(cached.lines.all { it.translation == null && it.romanization != null })
        assertEquals(1, auditCount("GET_LYRIC_SECONDARY"))
    }

    @Test
    fun fullLyricsAdoptsNewerSonyGenerationAndPublishesAllLines() = runBlocking {
        repository.onTransportReady("Sony", "00:11:22:33:44:55", 517)
        repository.handleNotification(
            json(
                "type" to "trackInfo",
                "trackId" to "song-1",
                "generation" to 1L,
                "title" to "测试歌曲",
                "artist" to "QQ 音乐"
            )
        )
        repository.handleNotification(
            json(
                "type" to "clientCapabilitiesAck",
                "protocolVersion" to 2,
                "albumArtBinary" to true,
                "fullLyricsZlib" to true,
                "lyricWindow" to true,
                "ping" to true,
                "transferRetry" to true
            )
        )
        await { commands.any { it.optString("cmd") == "GET_FULL_LYRICS" } }

        val windowId = "window-1"
        repository.handleNotification(
            json(
                "type" to "lyricWindowStart",
                "trackId" to "song-1",
                "transferId" to windowId,
                "generation" to 2L,
                "count" to 5
            )
        )
        repeat(5) { index ->
            repository.handleNotification(
                json(
                    "type" to "lyricWindowChunk",
                    "trackId" to "song-1",
                    "transferId" to windowId,
                    "index" to index + 10,
                    "timeMs" to index * 1_000L,
                    "durationMs" to 900L,
                    "text" to "窗口 ${index + 1}"
                )
            )
        }
        repository.handleNotification(
            json(
                "type" to "lyricWindowEnd",
                "trackId" to "song-1",
                "transferId" to windowId,
                "generation" to 2L
            )
        )
        await { repository.lyrics.value.windowLines.size == 5 }
        assertEquals(2L, repository.playback.value.generation)

        val lines = JSONArray().apply {
            repeat(60) { index ->
                put(
                    JSONObject()
                        .put("index", index)
                        .put("timeMs", index * 1_000L)
                        .put("durationMs", 900L)
                        .put("text", "完整歌词 $index")
                )
            }
        }
        val raw = JSONObject()
            .put("format", "zlib-json-v1")
            .put("trackId", "song-1")
            .put("generation", 2L)
            .put("lines", lines)
            .toString()
            .toByteArray(Charsets.UTF_8)
        val compressed = deflate(raw)
        val chunks = compressed.toList().chunked(220).map { it.toByteArray() }
        val transferId = "lyrics-1"
        repository.handleNotification(
            json(
                "type" to "fullLyricsBinaryStart",
                "trackId" to "song-1",
                "transferId" to transferId,
                "generation" to 2L,
                "size" to compressed.size,
                "uncompressedSize" to raw.size,
                "chunks" to chunks.size,
                "count" to 60,
                "crc32" to ControllerProtocolCodec.crc32Hex(compressed)
            )
        )
        chunks.indices.reversed().forEach { index ->
            repository.handleNotification(binaryChunk(index, chunks, chunks[index]))
        }
        repository.handleNotification(
            json(
                "type" to "fullLyricsBinaryEnd",
                "trackId" to "song-1",
                "transferId" to transferId,
                "generation" to 2L
            )
        )

        await { repository.lyrics.value.isFinal }
        assertEquals(60, repository.lyrics.value.fullLines.size)
        assertEquals("zlib-json-v1", repository.lyrics.value.protocolFormat)
        assertTrue(repository.lyrics.value.partialFullLines.isEmpty())
    }

    private suspend fun selectMode(mode: LyricDisplayMode) {
        if (originalMode == null) originalMode = preferences.settings.first().lyricDisplayMode
        repository.updateLyricMode(mode)
    }

    private fun secondary(kind: String, id: String = "rx", mode: String = "translation",
                          line: Int = 0, total: Int = 1, count: Int = 60, reason: String = "") {
        repository.handleNotification(json("type" to "lyricSecondary$kind", "trackId" to "song-1",
            "mode" to mode, "transferId" to id, "itemCount" to total, "lineCount" to count,
            "lineIndex" to line, "partIndex" to 0, "partCount" to 1, "text" to "注释$line",
            "reason" to reason))
    }

    private fun status(mode: String = "translation") = repository.lyrics.value.secondaryProgress[mode]

    @Test fun demandBeforeFullAndRapidSwitchOnlyRequestVisibleLanguages() = runBlocking {
        selectMode(LyricDisplayMode.ALL)
        assertEquals(0, auditCount("GET_LYRIC_SECONDARY"))
        fullLyricsAdoptsNewerSonyGenerationAndPublishesAllLines()
        await { status("romanization")?.phase == SecondaryPhase.QUEUED }
        assertEquals(1, auditCount("GET_LYRIC_SECONDARY"))
        selectMode(LyricDisplayMode.ORIGINAL)
        await { status("romanization") == null }
        secondary("Unavailable", reason = "busy")
        await { status() == null }
        delay(480)
        assertEquals(1, auditCount("GET_LYRIC_SECONDARY"))
        selectMode(LyricDisplayMode.ORIGINAL_ROMANIZATION)
        await { auditCount("GET_LYRIC_SECONDARY") == 2 }
        secondary("Unavailable", mode = "romanization", reason = "not available")
        await { status("romanization")?.phase == SecondaryPhase.UNAVAILABLE }
        repeat(8) {
            selectMode(LyricDisplayMode.ORIGINAL)
            selectMode(LyricDisplayMode.ORIGINAL_ROMANIZATION)
        }
        kotlinx.coroutines.withTimeout(2_000) {
            preferences.settings.first { it.lyricDisplayMode == LyricDisplayMode.ORIGINAL_ROMANIZATION }
        }
        assertEquals(2, auditCount("GET_LYRIC_SECONDARY"))
        assertEquals(LyricDisplayMode.ORIGINAL_ROMANIZATION, repository.settings.value.lyricDisplayMode)
    }

    @Test fun progressUsesUniqueLinesInTenStepsAndPublishesOnlyAtEnd() = runBlocking {
        fullLyricsAdoptsNewerSonyGenerationAndPublishesAllLines()
        await { status()?.phase == SecondaryPhase.REQUESTING }
        secondary("Start", total = 60)
        for (i in 0..59) {
            secondary("Part", line = i)
            secondary("Part", line = i)
            if (i % 6 == 5) {
                await { status()?.completed == i + 1 }
                assertTrue(repository.lyrics.value.fullLines.all { it.translation.isNullOrEmpty() })
                assertTrue(repository.lyrics.value.secondaryDisplay.isEmpty())
            }
        }
        secondary("End")
        await { status()?.phase == SecondaryPhase.READY }
        assertEquals("注释59",repository.lyrics.value.fullLines.last().translation)
        assertEquals(1, auditCount("GET_LYRIC_SECONDARY"))
    }

    @Test fun busyRetriesOnceThenDoubleTapRetriesOnlyFailedLanguage() = runBlocking {
        selectMode(LyricDisplayMode.ALL)
        fullLyricsAdoptsNewerSonyGenerationAndPublishesAllLines()
        await { status("romanization")?.phase == SecondaryPhase.QUEUED }
        val mainRequests = auditCount("GET_FULL_LYRICS")
        secondary("Unavailable", reason = "busy")
        await { status("romanization")?.phase == SecondaryPhase.REQUESTING }
        for (kind in listOf("Start","Part","End")) secondary(kind, mode = "romanization", id = "rom")
        await { status("romanization")?.phase == SecondaryPhase.READY }
        await { auditCount("GET_LYRIC_SECONDARY") == 3 }
        secondary("Unavailable", reason = "lyrics loading")
        await { status()?.phase == SecondaryPhase.FAILED }
        val failed = requireNotNull(status())
        repeat(2) { repository.retrySecondary("translation", failed) }
        await { auditCount("GET_LYRIC_SECONDARY") == 4 }
        secondary("Unavailable", reason = "part exceeds MTU")
        await { status()?.phase == SecondaryPhase.FAILED }
        repository.retrySecondary("translation", failed)
        delay(100)
        assertEquals(4, auditCount("GET_LYRIC_SECONDARY"))
        assertEquals(mainRequests, auditCount("GET_FULL_LYRICS"))
        assertEquals("注释0", repository.lyrics.value.fullLines.first().romanization)
        assertEquals(listOf("translation", "romanization", "translation", "translation"),
            synchronized(commands) { commands.filter { it.optString("cmd") == "GET_LYRIC_SECONDARY" }
                .map { it.optString("mode") } })
    }

    @Test fun staleWriteFailureAndDisconnectCannotReviveRetry() = runBlocking {
        fullLyricsAdoptsNewerSonyGenerationAndPublishesAllLines()
        await { auditCount("GET_LYRIC_SECONDARY") == 1 }
        val request = synchronized(commands) {
            commands.first { it.optString("cmd") == "GET_LYRIC_SECONDARY" }.toString().toByteArray()
        }
        repository.onWriteResult(false, request)
        await { auditCount("GET_LYRIC_SECONDARY") == 2 }
        repository.onWriteResult(false, request)
        secondary("Start", count = 59)
        await { status()?.phase == SecondaryPhase.FAILED }
        val failed = requireNotNull(status())
        repository.updateConnectionPhase(ConnectionPhase.DISCONNECTED)
        await { status() == null }
        repository.retrySecondary("translation", failed)
        secondary("Part")
        secondary("End")
        delay(120)
        assertEquals(2, auditCount("GET_LYRIC_SECONDARY"))
        assertTrue(repository.lyrics.value.fullLines.first().translation.isNullOrEmpty())
    }

    @Test fun bothSecondaryModesReassembleReverseOrderOnce() = runBlocking {
        fullLyricsAdoptsNewerSonyGenerationAndPublishesAllLines()
        for ((iteration, mode) in listOf("translation","romanization").withIndex()) {
            repository.requestSecondary(mode)
            await { auditCount("GET_LYRIC_SECONDARY") == iteration + 1 }
            val pieces = listOf("在海边看星空在海边看", "星空在海边看星空在海", "边看星空")
            fun frame(kind: String, index: Int = 0, id: String = "0123456$iteration") {
                repository.handleNotification(json("type" to "lyricSecondary$kind",
                    "trackId" to "song-1", "mode" to mode, "transferId" to id,
                    "lineIndex" to 0, "partCount" to 3, "partIndex" to index,
                    "text" to pieces[index], "itemCount" to 1))
            }
            frame("Start")
            frame("Part", 2, "wrong")
            frame("Start")
            for (index in listOf(2,2,1,0)) frame("Part",index)
            frame("End")
            frame("End")
            await { mode in repository.lyrics.value.secondaryDisplay }
            val state = repository.lyrics.value
            val line = state.fullLines.first()
            assertEquals(pieces.joinToString(""),if (iteration == 0) line.translation else line.romanization)
            repository.consumeSecondaryDisplay(state,mode)
            assertFalse(state.secondaryDisplay.getValue(mode).consume())
        }
    }

    @Test fun duplicatePartsCannotExtendIdleAndLateTransferCannotStealRetry() = runBlocking {
        fullLyricsAdoptsNewerSonyGenerationAndPublishesAllLines()
        repository.requestSecondary("translation")
        await { auditCount("GET_LYRIC_SECONDARY") == 1 }
        fun send(type: String, transfer: String, text: String = "旧") {
            repository.handleNotification(json("type" to "lyricSecondary$type",
                "trackId" to "song-1", "mode" to "translation", "transferId" to transfer,
                "lineIndex" to 0, "partIndex" to 0, "partCount" to 2, "text" to text, "itemCount" to 1))
        }
        send("Start", "one")
        send("Part", "one")
        repeat(4) {
            delay(850)
            send("Part", "one")
            send("Start", "one")
        }
        await { auditCount("GET_LYRIC_SECONDARY") == 2 }
        send("Start", "one")
        send("Start", "two")
        send("Part", "two", "valid")
        send("Part", "two", "conflict")
        send("End", "two")
        delay(500)
        assertEquals(2, auditCount("GET_LYRIC_SECONDARY"))
        assertTrue(repository.lyrics.value.fullLines.first().translation.isNullOrEmpty())
    }

    @Test fun secondaryMakingProgressAcrossSixSecondsPublishesOnce() = runBlocking {
        fullLyricsAdoptsNewerSonyGenerationAndPublishesAllLines()
        repository.requestSecondary("translation")
        await { auditCount("GET_LYRIC_SECONDARY") == 1 }
        val mode = synchronized(commands) { commands.first { it.optString("cmd") == "GET_LYRIC_SECONDARY" }.getString("mode") }
        assertEquals("translation", mode)
        fun frame(type: String, part: Int = 0) = json("type" to "lyricSecondary$type",
            "trackId" to "song-1", "mode" to mode, "transferId" to "test",
            "lineIndex" to 0, "partIndex" to part, "partCount" to 5, "text" to "字$part", "itemCount" to 1)
        repository.handleNotification(frame("Start"))
        repeat(5) { index ->
            if (index != 0) delay(1600)
            repository.handleNotification(frame("Part", index))
            repository.handleNotification(frame("Part", index))
            repository.handleNotification(frame("Start"))
        }
        repository.handleNotification(frame("End"))
        await { repository.lyrics.value.fullLines.first().translation == "字0字1字2字3字4" }
        assertEquals(1, auditCount("GET_LYRIC_SECONDARY"))
    }

    @Test
    fun missingBinaryLyricChunkRequestsOnlyTheMissingPacket() = runBlocking {
        prepareV2Track("song-retry", generation = 1L)
        val lines = JSONArray().apply {
            repeat(60) { index ->
                put(
                    JSONObject()
                        .put("index", index)
                        .put("timeMs", index * 1_000L)
                        .put("durationMs", 900L)
                        .put("text", "缺包测试 $index ${index * 7919L}")
                )
            }
        }
        val raw = JSONObject()
            .put("format", "zlib-json-v1")
            .put("trackId", "song-retry")
            .put("generation", 2L)
            .put("lines", lines)
            .toString()
            .toByteArray(Charsets.UTF_8)
        val compressed = deflate(raw)
        val chunks = compressed.toList().chunked(80).map { it.toByteArray() }
        assertTrue(chunks.size > 2)
        val transferId = "lyrics-retry"
        repository.handleNotification(
            json(
                "type" to "fullLyricsBinaryStart",
                "trackId" to "song-retry",
                "transferId" to transferId,
                "generation" to 2L,
                "size" to compressed.size,
                "uncompressedSize" to raw.size,
                "chunks" to chunks.size,
                "count" to 60,
                "crc32" to ControllerProtocolCodec.crc32Hex(compressed)
            )
        )
        chunks.indices.filter { it != 1 }.reversed().forEach { index ->
            repository.handleNotification(binaryChunk(index, chunks, chunks[index]))
        }
        repository.handleNotification(
            json(
                "type" to "fullLyricsBinaryEnd",
                "trackId" to "song-retry",
                "transferId" to transferId,
                "generation" to 2L
            )
        )

        await {
            commands.any {
                it.optString("cmd") == "RETRY_TRANSFER" &&
                    it.optString("transferId") == transferId
            }
        }
        val retry = commands.last {
            it.optString("cmd") == "RETRY_TRANSFER" &&
                it.optString("transferId") == transferId
        }
        assertFalse(retry.optBoolean("retryAll"))
        assertEquals(1, retry.getJSONArray("missing").length())
        assertEquals(1, retry.getJSONArray("missing").getInt(0))
    }

    @Test
    fun staleMediaErrorsDoNotOverwriteCurrentSongState() = runBlocking {
        prepareV2Track("song-current", generation = 5L)
        repository.handleNotification(
            json(
                "type" to "fullLyricsUnavailable",
                "trackId" to "song-current",
                "generation" to 4L,
                "reason" to "stale lyric failure"
            )
        )
        repository.handleNotification(
            json(
                "type" to "lyricWindowUnavailable",
                "trackId" to "song-current",
                "generation" to 4L,
                "reason" to "stale window failure"
            )
        )
        repository.handleNotification(
            json(
                "type" to "albumArtBinaryError",
                "id" to "song-current",
                "generation" to 4L,
                "reason" to "stale artwork failure"
            )
        )
        delay(100L)

        assertTrue(repository.lyrics.value.failureReason.isBlank())
        assertTrue(repository.artwork.value.failureReason.isBlank())
    }

    private suspend fun prepareV2Track(trackId: String, generation: Long) {
        repository.onTransportReady("Sony", "00:11:22:33:44:55", 517)
        repository.handleNotification(
            json(
                "type" to "trackInfo",
                "trackId" to trackId,
                "generation" to generation,
                "title" to "测试歌曲",
                "artist" to "QQ 音乐"
            )
        )
        repository.handleNotification(
            json(
                "type" to "clientCapabilitiesAck",
                "protocolVersion" to 2,
                "albumArtBinary" to true,
                "fullLyricsZlib" to true,
                "lyricWindow" to true,
                "ping" to true,
                "transferRetry" to true
            )
        )
        await { repository.playback.value.trackId == trackId }
        await { commands.any { it.optString("cmd") == "GET_FULL_LYRICS" } }
    }

    private fun json(vararg values: Pair<String, Any>): ByteArray =
        JSONObject().apply { values.forEach { (key, value) -> put(key, value) } }
            .toString()
            .toByteArray(Charsets.UTF_8)

    private fun binaryChunk(
        index: Int,
        chunks: List<ByteArray>,
        payload: ByteArray
    ): ByteArray = ByteArray(6 + payload.size).also { packet ->
        packet[0] = ControllerProtocolCodec.FULL_LYRICS_MAGIC.toByte()
        packet[1] = 1
        packet[2] = (index ushr 8).toByte()
        packet[3] = index.toByte()
        packet[4] = (chunks.size ushr 8).toByte()
        packet[5] = chunks.size.toByte()
        payload.copyInto(packet, destinationOffset = 6)
    }

    private fun deflate(value: ByteArray): ByteArray {
        val deflater = Deflater().apply {
            setInput(value)
            finish()
        }
        return ByteArrayOutputStream().use { output ->
            val buffer = ByteArray(1_024)
            while (!deflater.finished()) {
                output.write(buffer, 0, deflater.deflate(buffer))
            }
            deflater.end()
            output.toByteArray()
        }
    }

    private suspend fun await(condition: () -> Boolean) {
        repeat(100) {
            if (condition()) return
            delay(20L)
        }
        assertTrue("condition did not become true", condition())
    }
}
