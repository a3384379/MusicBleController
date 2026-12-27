package com.example.playeragent.ble

import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothManager
import android.os.SystemClock
import androidx.room.Room
import androidx.test.platform.app.InstrumentationRegistry
import com.example.playeragent.history.*
import com.example.playeragent.media.*
import java.util.concurrent.*
import java.util.concurrent.atomic.AtomicInteger
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** Exercise the same dispatch, state fences, encoders, Room and HandlerThread as the service.
 * No GATT server is opened and no command ever reaches the system media session. */
class TransferIntegrationTest {
    private class Fixture : AutoCloseable {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val hub = PlayerAgentExecutionHub("Dispatch")
        val bluetooth = context.getSystemService(BluetoothManager::class.java)!!
        val a = bluetooth.adapter.getRemoteDevice("00:11:22:33:44:55")
        val b = bluetooth.adapter.getRemoteDevice("00:11:22:33:44:66")
        val block = CountDownLatch(1)
        val entered = CountDownLatch(1)
        val commands = LinkedBlockingQueue<String>()
        val packets = LinkedBlockingQueue<Pair<BluetoothDevice,ByteArray>>()
        val threads = ConcurrentLinkedQueue<String>()
        val reads = AtomicInteger()
        @Volatile var onPlayback: () -> Unit = {}
        @Volatile var onRead: (Int) -> Unit = {}
        @Volatile var onLog: (String) -> Unit = {}
        @Volatile var track = CurrentTrackSnapshot("a", "a", "title", "artist", "album", 0, true,
            lastUpdatedAtMs = System.currentTimeMillis(), currentTrackGeneration = 1,
            lyricLines = List(6) { RuntimeLyricLine(it * 1000L, "row $it", translation = "word $it") })
        val snapshot = FastPlaybackSnapshot("fixture", "title", "artist", "album", true, false, 100, 180000)
        val server = BleGattServerManager(context, bluetooth, { onLog(it) }, executionHub = hub,
            packetSender = { device, bytes -> packets.offer(device to bytes) },
            secondaryTrack = { track },
            readPlayback = { onPlayback(); JSONObject() },
            readFast = {
                threads.add(Thread.currentThread().name)
                onRead(reads.incrementAndGet())
                snapshot
            },
            controls = object : PlaybackControls {
                override fun execute(cmd: String, seq: String?) { commands.add(cmd) }
                override fun seekTo(positionMs: Long, seq: String?) { commands.add("seek $positionMs") }
                override fun setVolume(requestedVolume: Int): JSONObject {
                    commands.add("volume $requestedVolume")
                    return createVolumeState()
                }
                override fun createVolumeState() = JSONObject().put("type", "volumeState")
                    .put("current", 5).put("max", 10)
            })
        init {
            for (device in listOf(a,b)) {
                server.registerSubscription(device)
                server.callback.onMtuChanged(device, 247)
            }
        }
        fun stall() {
            entered.countDown()
            check(block.await(12, TimeUnit.SECONDS))
        }
        fun dispatch(device: BluetoothDevice, cmd: String = "GET_LYRIC_SECONDARY") {
            hub.realtime.submit {
                server.handleCommand(device, cmd, JSONObject().put("mode", "translation")
                    .put("position", 3500).put("volume", 5), "1", SystemClock.elapsedRealtime())
            }.get(3, TimeUnit.SECONDS)
        }
        fun next(device: BluetoothDevice, type: String, ack: Boolean = true): JSONObject {
            val (from, bytes) = requireNotNull(packets.poll(3, TimeUnit.SECONDS)) { "missing $type" }
            assertEquals(device, from)
            val frame = JSONObject(String(bytes))
            assertEquals(type, frame.getString("type"))
            if (ack) ack(device)
            return frame
        }
        fun ack(device: BluetoothDevice) = server.callback.onNotificationSent(device, BluetoothGatt.GATT_SUCCESS)
        fun complete(device: BluetoothDevice) {
            val id = next(device, "lyricSecondaryStart").getString("transferId")
            repeat(6) {
                val part = next(device, "lyricSecondaryPart")
                assertEquals(id, part.getString("transferId"))
                assertEquals("word $it", part.getString("text"))
            }
            assertEquals(id, next(device, "lyricSecondaryEnd").getString("transferId"))
        }
        override fun close() {
            block.countDown()
            server.close()
            hub.close()
        }
    }

    @Test fun lateInitialReadCannotReviveExpiredRequest() = Fixture().use { f ->
        f.track = f.track.copy(lastUpdatedAtMs = 0)
        f.onPlayback = { f.stall() }
        val before = SystemClock.elapsedRealtime()
        f.dispatch(f.a)
        assertTrue(f.entered.await(2,TimeUnit.SECONDS))
        f.next(f.a,"lyricSecondaryUnavailable")
        assertTrue(SystemClock.elapsedRealtime() - before >= 2200)
        f.block.countDown()
        assertNull(f.packets.poll(300,TimeUnit.MILLISECONDS))
    }

    @Test fun expiredValidationParksOnlyItsPeerUntilFreshSample() = Fixture().use { f ->
        f.onRead = { if (it == 2) f.stall() }
        f.dispatch(f.a)
        f.next(f.a,"lyricSecondaryStart",false)
        assertTrue(f.entered.await(2,TimeUnit.SECONDS))
        SystemClock.sleep(510)
        f.ack(f.a)
        f.dispatch(f.b)
        f.complete(f.b)
        assertNull(f.packets.poll(70,TimeUnit.MILLISECONDS))
        f.block.countDown()
        repeat(6) { f.next(f.a,"lyricSecondaryPart") }
        f.next(f.a,"lyricSecondaryEnd")
        assertTrue(f.reads.get() >= 4)
    }

    @Test fun secondaryReplansOnceBeforeStartAndNeverRestartsAfterSubmit() {
        for (scenario in listOf("before", "after", "grow", "twice")) Fixture().use { f ->
            val starts = AtomicInteger()
            val text = "在海边看星空".repeat(4)
            f.track = f.track.copy(lyricLines = listOf(RuntimeLyricLine(0, "row", translation = text)))
            if (scenario == "grow") f.server.callback.onMtuChanged(f.a,185)
            f.onLog = { line ->
                if (line.contains("[LyricSecondary] mtu=")) {
                    val count = starts.incrementAndGet()
                    if (scenario == "before" || scenario == "twice") {
                        f.server.callback.onMtuChanged(f.a, if (count == 1) 185 else if (scenario == "twice") 175 else 185)
                    }
                }
            }
            f.dispatch(f.a)
            if (scenario == "twice") {
                f.next(f.a,"lyricSecondaryUnavailable")
                assertEquals(2, starts.get())
            } else {
                val id = f.next(f.a,"lyricSecondaryStart",false).getString("transferId")
                if (scenario == "after") f.server.callback.onMtuChanged(f.a,185)
                if (scenario == "grow") f.server.callback.onMtuChanged(f.a,247)
                f.ack(f.a)
                if (scenario != "after") {
                    val parts = (0..2).map {
                        val part = f.next(f.a,"lyricSecondaryPart")
                        assertTrue(part.toString().toByteArray().size <= 182)
                        assertEquals(id, part.getString("transferId"))
                        part.getString("text")
                    }
                    assertEquals(text, parts.joinToString(""))
                    assertEquals(id, f.next(f.a,"lyricSecondaryEnd").getString("transferId"))
                }
                assertEquals(if (scenario == "before") 2 else 1, starts.get())
            }
            assertNull(f.packets.poll(200, TimeUnit.MILLISECONDS))
        }
    }

    @Test fun heldMediaReadCannotBlockControlWritesOrOtherSubscriber() = Fixture().use { f ->
        f.onRead = { if (it == 1) f.stall() }
        f.dispatch(f.a)
        assertTrue(f.entered.await(3, TimeUnit.SECONDS))
        val write = f.hub.foregroundIO.submit {
            f.server.notifyQueue.onCommandWriteReceived(f.a.address)
            f.server.notifyQueue.onCommandResponseSent(f.a.address)
        }
        val inspect = f.hub.foregroundIO.submit { f.server.notifyQueue.snapshot() }
        write.get(1, TimeUnit.SECONDS)
        inspect.get(1, TimeUnit.SECONDS)
        f.dispatch(f.b)
        f.complete(f.b)
        for (cmd in listOf("NEXT", "SEEK_TO", "SET_VOLUME")) f.dispatch(f.a, cmd)
        assertEquals(listOf("NEXT", "seek 3500", "volume 5"), f.commands.toList())
        assertEquals(1L, f.block.count)
        f.block.countDown()
        assertTrue(f.threads.isNotEmpty() && f.threads.all { it.startsWith("Dispatch-Secondary-") })
        while (true) {
            val (device, bytes) = f.packets.poll(200, TimeUnit.MILLISECONDS) ?: break
            assertEquals("volumeState", JSONObject(String(bytes)).getString("type"))
            f.ack(device)
        }
        assertEquals(3, f.commands.size)
    }

    @Test fun generationAndSubscriptionFencesCoverPreparationAndPacketBoundaries() {
        for (stage in listOf("preparing", "validated", "first", "middle", "lastPart", "revision")) {
            Fixture().use { f ->
                when (stage) {
                    "preparing" -> f.onLog = { if (it.contains("[LyricSecondary] mtu=")) f.stall() }
                    "validated" -> f.onRead = { if (it == 1) f.stall() }
                }
                f.dispatch(f.a)
                if (stage == "preparing" || stage == "validated") {
                    assertTrue(f.entered.await(3, TimeUnit.SECONDS))
                    val original = f.track
                    f.track = original.copy(title = "other", currentTrackGeneration = 2)
                    f.track = original.copy(currentTrackGeneration = 3)
                    f.block.countDown()
                } else {
                    val parts = when (stage) { "first" -> 0; "lastPart" -> 6; else -> 3 }
                    f.next(f.a, "lyricSecondaryStart", ack = parts > 0)
                    repeat(parts) { f.next(f.a, "lyricSecondaryPart", ack = it < parts - 1) }
                    if (stage == "revision") {
                        f.track = f.track.copy(lyricLines = f.track.lyricLines.map { it.copy(translation = "new") })
                    } else if (stage == "middle") {
                        f.track = f.track.copy(currentTrackGeneration = 3)
                    } else {
                        f.server.invalidateSubscription(f.a.address)
                        f.server.registerSubscription(f.a)
                    }
                    f.ack(f.a)
                }
                assertNull("stale frame after $stage", f.packets.poll(300, TimeUnit.MILLISECONDS))
                if (stage != "revision") {
                    f.dispatch(f.b)
                    f.complete(f.b)
                }
            }
        }
    }

    @Test fun historyReplansOnlyBeforeFirstSendAndOldCallbacksCannotReachReplacement() = Fixture().use { f ->
        val preparations = AtomicInteger()
        f.onLog = { if (it.contains("requestId=fixture waitMs=") && preparations.incrementAndGet() == 1) f.stall() }
        fun query() = f.server.executeHistoryQuery(f.a, SystemClock.elapsedRealtime(), "fixture",
            "playHistory", "playHistorySince") {
            JSONObject().put("type", "playHistorySince").put("requestId", "fixture").put("items", "曲".repeat(600))
        }
        query()
        assertTrue(f.entered.await(3, TimeUnit.SECONDS))
        f.server.callback.onMtuChanged(f.a, 185)
        assertTrue(f.packets.isEmpty())
        f.block.countDown()
        val chunks = f.next(f.a, "historyPayloadStart", false).getInt("chunks")
        assertTrue(chunks > 1)
        assertEquals(2, preparations.get())
        f.server.registerSubscription(f.a)
        f.ack(f.a)
        assertNull(f.packets.poll(300, TimeUnit.MILLISECONDS))
        query()
        assertEquals(chunks, f.next(f.a, "historyPayloadStart").getInt("chunks"))
        repeat(chunks) { assertEquals(it, f.next(f.a, "historyPayloadChunk").getInt("index")) }
        f.next(f.a, "historyPayloadEnd")
        assertEquals(3, preparations.get())
    }

    @Test fun queryAndRoomSampleFinishWhileMaintenanceStillOwnsItsToken() = Fixture().use { f ->
        val database = Room.inMemoryDatabaseBuilder(f.context, PlaybackHistoryDatabase::class.java).build()
        val repository = PlaybackHistoryRepository(f.context, database)
        val sampled = CountDownLatch(1)
        val flushed = CountDownLatch(1)
        val monitor = PlaybackHistoryMonitor(f.context, {
            if (it.contains("session started")) sampled.countDown()
            if (it.contains("session ended")) flushed.countDown()
        }, f.hub, repository) { f.snapshot }
        val held = f.hub.maintenance.submit {
            val token = requireNotNull(QrcMaintenanceCoordinator.tryStart(
                MaintenanceTaskType.QRC_INCREMENTAL_PREBUILD, "fixture") {})
            try {
                MaintenanceGuard.onTrackChanged("fixture") {}
                f.stall()
            } finally { QrcMaintenanceCoordinator.finish(token) {} }
        }
        try {
            assertTrue(f.entered.await(3, TimeUnit.SECONDS))
            monitor.start()
            assertTrue(sampled.await(4, TimeUnit.SECONDS))
            f.server.executeHistoryQuery(f.a, SystemClock.elapsedRealtime(), "sample", "playHistory",
                "playHistorySince") {
                val row = repository.getRecentSessions(1).single()
                JSONObject().put("type", "playHistorySince").put("title", row.title)
            }
            assertEquals("title", f.next(f.a, "playHistorySince").getString("title"))
            assertEquals(1L, f.block.count)
            assertTrue(QrcMaintenanceCoordinator.isRunning())
            monitor.stop()
            assertTrue(flushed.await(3, TimeUnit.SECONDS))
            assertNotNull(repository.getRecentSessions(1).single().endedAt)
        } finally {
            f.block.countDown()
            monitor.stop()
            val parse = MaintenanceGuard.onCurrentTrackParseStart("fixture") {}
            MaintenanceGuard.onCurrentTrackParseEnd(parse, true) {}
            held.get(3, TimeUnit.SECONDS)
            f.hub.historySample.submit {}.get(2, TimeUnit.SECONDS)
            database.close()
        }
    }
}
