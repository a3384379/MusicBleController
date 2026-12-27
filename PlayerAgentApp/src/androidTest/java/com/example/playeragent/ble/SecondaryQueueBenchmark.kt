package com.example.playeragent.ble

import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothGatt
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/** Production queue + Android JSON, substituting only the GATT writer and callbacks. */
class SecondaryQueueBenchmark {
    @Test fun compareProfiles() {
        val args = androidx.test.platform.app.InstrumentationRegistry.getArguments()
        val ctx = androidx.test.platform.app.InstrumentationRegistry.getInstrumentation().targetContext
        val run = args.getString("mtu185", "short")
        val hot = mutableMapOf<Pair<Int, Long>, Link>()
        try {
            ctx.openFileOutput("mtu185.jsonl", 0).bufferedWriter().use { out ->
                fun trial(round: Int, lag: Long, policy: Int, warm: Boolean) {
                    val key = policy to lag
                    val link = if (warm) hot.getOrPut(key) { Link(policy) } else Link(policy)
                    val row = org.json.JSONObject().put("round", round)
                        .put("build", args.getString("buildId", "local"))
                        .put("device", android.os.Build.FINGERPRINT)
                        .put("mtu", 185).put("mode", "translation")
                        .put("profile", if (warm) "hot" else "cold")
                        .put("policy", SecondaryPacer.Mode.entries[policy].name)
                        .put("injectedMs", lag).put("run", run)
                    try {
                        link.transfer(lag, row)
                        row.put("result", "ok").put("retries", 0)
                    } catch (e: Throwable) {
                        val timedOut = e.message?.contains("timeout") == true
                        row.put("result", if (timedOut) "timeout" else "failed")
                            .put("reason", e.toString().take(200))
                    } finally {
                        out.appendLine(row.toString())
                        out.flush()
                        if (!warm) link.close()
                    }
                    check(row.getString("result") == "ok") { row.optString("reason") }
                }
                if (run == "short") {
                    trial(0, 8, 2, false)
                } else {
                    require(run == "full" || run == "sample")
                    val rounds = if (run == "full") -3..29 else 0..0
                    for (r in rounds) for (k in 0..2) for (j in 0..2) for (h in 0..1) {
                        val lag = listOf(0L, 8L, 20L)[(k+r+3)%3]
                        val warm = (h+r)%2 == 0
                        val policy = (j+r+3)%3
                        if (warm && run == "sample") trial(-1, lag, policy, true)
                        trial(r, lag, policy, warm)
                    }
                }
            }
        } finally { hot.values.forEach { it.close() } }
    }

    private class Link(policy: Int) {
        val device = BluetoothAdapter.getDefaultAdapter().getRemoteDevice("00:11:22:33:44:55")
        val events = LinkedBlockingQueue<Pair<Long,ByteArray>>()
        val busy = java.util.concurrent.atomic.AtomicBoolean()
        val overlap = AtomicInteger()
        fun now() = android.os.SystemClock.elapsedRealtimeNanos()
        val receipts = LinkedBlockingQueue<String>()
        val summaries = LinkedBlockingQueue<String>()
        val queue = BleNotifyQueue({ null }, { null }, {}, {
            if (it.startsWith("[SecondaryPacing] result=")) summaries.offer(it)
        }, {},
            packetSender = { _, bytes ->
                if (busy.getAndSet(true)) overlap.incrementAndGet()
                events.offer(now() to bytes)
            })
        private val mtu = 185
        init {
            queue.setSecondaryMode(SecondaryPacer.Mode.entries[policy])
            queue.resetLinkProfile(device.address, mtu)
        }
        fun close() = queue.shutdown("done")

        fun transfer(injected: Long, row: org.json.JSONObject) {
            var controlAt = 0L
            var controlWait = 0L
            var elapsed = 0L
            val gaps = mutableListOf<Long>()
            var previousSent = 0L
            val cap = BleGattPayloadPolicy.maximumNotificationPayload(mtu)
            val text = "在海边看星空".repeat(4)
            val track = "0123456789ab"
            val packets = mutableListOf<BleNotifyQueue.Packet>()
            fun envelope(type: String) = org.json.JSONObject().put("type", type)
                .put("trackId", track).put("transferId", "01234567").put("mode", "translation")
            fun add(json: org.json.JSONObject) {
                val bytes = json.toString().toByteArray()
                assertTrue(bytes.size <= cap)
                packets += BleNotifyQueue.Packet(json.getString("type"), bytes, 20)
            }
            add(envelope("lyricSecondaryStart").put("lineCount", 120).put("itemCount", 120))
            val packetizer = SecondaryPacketizer(track, "01234567", "translation", cap)
            repeat(120) { line ->
                val parts = packetizer.splitLyricSecondaryText(line, text)
                parts.forEachIndexed { index, piece ->
                    add(org.json.JSONObject(SecondaryPacketizer.buildLyricSecondaryPartJson(
                        track, "01234567", "translation", line, index, parts.size, piece)))
                }
            }
            add(envelope("lyricSecondaryEnd"))
            val lines = Array(120) { StringBuilder() }
            assertEquals(362, packets.size)
            var alreadyStopped = false
            queue.enqueueLongJob("lyricSecondary", device, packets,
                onComplete = { receipts.offer("completed") },
                onFailure = { receipts.offer("failed") })
            var control = 0
            var start = 0L
            repeat(packets.size + 2) { index ->
                val (sent, bytes) = requireNotNull(events.poll(3, TimeUnit.SECONDS)) { "timeout packet $index" }
                if (bytes.size > 1) {
                    if (previousSent != 0L) gaps += sent - previousSent
                    previousSent = sent
                }
                if (index == 0) {
                    start = sent
                    alreadyStopped = requireNotNull(queue.secondaryState(device.address)).second
                    queue.enqueueLongJob("playHistory", device,
                        listOf(BleNotifyQueue.Packet("historyPayloadChunk", byteArrayOf(2), 0)),
                        onComplete = { receipts.offer("history") })
                }
                if (index == 5) {
                    controlAt = now()
                    queue.onCommandWriteReceived(device.address)
                    queue.enqueueShort(device, "controlResponse", byteArrayOf(1), 0)
                    queue.onCommandResponseSent(device.address)
                }
                if (bytes.size == 1) {
                    if (bytes[0].toInt() == 1) { controlWait = sent - controlAt; row.put("controlIndex", index); control++; assertTrue(index in 6..10) }
                    else { row.put("historyIndex", index); assertEquals(packets.size + 1, index) }
                } else {
                    val obj = org.json.JSONObject(String(bytes))
                    if (obj.getString("type") == "lyricSecondaryPart") {
                        lines[obj.getInt("lineIndex")].append(obj.getString("text"))
                    } else if (obj.getString("type") == "lyricSecondaryEnd") {
                        elapsed = sent - start
                    }
                }
                if (injected > 0L) android.os.SystemClock.sleep(injected)
                assertTrue(busy.getAndSet(false))
                queue.onNotificationSent(device.address, BluetoothGatt.GATT_SUCCESS)
            }
            val done = List(2) { receipts.poll(3, TimeUnit.SECONDS) ?: error("timeout terminal") }
            assertEquals(setOf("completed","history"), done.toSet())
            assertEquals(0, overlap.get())
            assertEquals(361, gaps.size)
            assertEquals(1, control)
            assertTrue(lines.all { it.toString() == text })
            val state = requireNotNull(queue.secondaryState(device.address))
            assertEquals(row.getString("policy"), state.first.name)
            val summary = requireNotNull(summaries.poll(2,TimeUnit.SECONDS)).split(" ").drop(1)
                .associate { it.substringBefore("=") to it.substringAfter("=") }
            assertEquals("complete", summary["result"])
            assertEquals(packets.size, summary.getValue("frames").toInt())
            assertEquals(state.second, summary.getValue("backedOff").toBooleanStrict())
            row.put("breakerAtStart", alreadyStopped)
            for (key in listOf("maxRttMs","maxEntryMs","maxDispatchMs",
                "backoffFrame","backoffEntryMs","backoffDispatchMs","plannedMs","lateMs","quietMs")) {
                row.put(key, summary.getValue(key).toLong())
            }
            row.put("breaker", state.second).put("verifiedLines", lines.size)
                .put("firstToEndMs", elapsed/1e6).put("controlWaitMs", controlWait/1e6)
                .put("packets", packets.size).put("bytes", packets.sumOf { it.value.size })
                .put("intervalsUs", org.json.JSONArray(gaps.map { it/1000L }))
                .put("overlap", overlap.get()).put("controls", control)
        }
    }

}
