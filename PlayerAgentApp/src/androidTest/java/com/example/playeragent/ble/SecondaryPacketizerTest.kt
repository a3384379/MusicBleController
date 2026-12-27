package com.example.playeragent.ble

import org.junit.Assert.*
import org.junit.Test

class SecondaryPacketizerTest {
    @Test fun exactCountWidthAndModeBoundaries() {
        val mtus = listOf(185,190,191,192,193,194,226,227,228,229,247,517)
        for (mode in listOf("translation","romanization")) {
            val expected = if (mode == "translation") listOf(362,352,262,242,242,242,232,142,122,122,122,122)
                else listOf(362,362,352,262,242,242,242,232,142,122,122,122)
            val previous = if (mode == "translation") listOf(362,362,352,262,242,242,232,142,122,122,122,122)
                else listOf(362,362,362,352,262,242,242,232,142,122,122,122)
            for ((index, mtu) in mtus.withIndex()) {
                val cap = BleGattPayloadPolicy.maximumNotificationPayload(mtu)
                val track = "0123456789ab"
                val packetizer = SecondaryPacketizer(track, "01234567", mode, cap)
                fun checkRow(line: Int, text: String): Int {
                    val parts = packetizer.splitLyricSecondaryText(line, text)
                    assertEquals(text, parts.joinToString(""))
                    parts.forEachIndexed { n, part ->
                        assertFalse(part.last().isHighSurrogate())
                        val frame = SecondaryPacketizer.buildLyricSecondaryPartJson(
                            track,"01234567",mode,line,n,parts.size,part)
                        assertTrue(frame.toByteArray().size <= cap)
                        assertEquals(part, org.json.JSONObject(frame).getString("text"))
                    }
                    return parts.size
                }
                val lyric = "歌".repeat(24)
                assertEquals(previous[index], 2 + (0..119).sumOf {
                    baseline("0123456789ab", "01234567", mode, it, lyric, cap, lyric.length).size
                })
                assertEquals(expected[index], 2 + (0..119).sumOf { checkRow(it, lyric) })
                for (line in listOf(9,10,99,100)) checkRow(line, "  \n🎶/\\\" 日語  ".repeat(20))
            }
        }
    }

    @Test fun exactBudgetMatchesRealWriterAcrossUnicodeAndCountBoundaries() {
        val random = kotlin.random.Random(185)
        val corpus = listOf(" ", "\u0000", "\b", "\r", "\t", "\n", "\u001f", "\\", "\"",
            "/", "a", "ñ", "歌", "ず", "🎶", "\u2028", "\u2029", "\u0301", "👨‍👩‍👧‍👦")
        val track = "abc中文/\""
        val id = "12345678"
        for (mode in listOf("translation", "romanization")) {
            for (i in 0..99) {
                val line = listOf(0,9,10,99,100)[i%5]
                val text = if (i == 0) "字".repeat(1200) else
                    (0..random.nextInt(1,80)).joinToString("") { corpus.random(random) }
                val overhead = SecondaryPacketizer.buildLyricSecondaryPartJson(
                    track,id,mode,line,0,1,"").toByteArray().size
                val cap = overhead + if (i == 0) 10 else random.nextInt(-1,100)
                val parts = SecondaryPacketizer(track, id, mode, cap).splitLyricSecondaryText(line, text)
                assertEquals("mode=$mode line=$line cap=$cap",
                    beforeThisRound(track,id,mode,line,text,cap), parts)
                if (parts.isNotEmpty()) {
                    val restored = parts.mapIndexed { n, part ->
                        val wire = SecondaryPacketizer.buildLyricSecondaryPartJson(
                            track,id,mode,line,n,parts.size,part)
                        assertTrue(wire.toByteArray().size <= cap)
                        org.json.JSONObject(wire).getString("text")
                    }.joinToString("")
                    assertEquals(text,restored)
                }
            }
        }
        var calls = 0
        val cancelled = SecondaryPacketizer(track, id, "translation", 512) { ++calls < 20 }
            .splitLyricSecondaryText(0, "x".repeat(1000))
        assertTrue(cancelled.isEmpty())
        assertEquals(20,calls)
        for (invalid in listOf("\ud83d", "\udfbc", "x\ud800x")) {
            assertTrue(SecondaryPacketizer(track, id, "translation", 512)
                .splitLyricSecondaryText(0, invalid).isEmpty())
        }
    }

    @Test fun independentEnvelopesRetainLineBudgetsAcrossInterleavedTransfers() {
        val text = "一😀/\n".repeat(24)
        val inputs = listOf(
            Triple("id/\\", "translation", 182),
            Triple("歌\"曲0123456789", "romanization", 192),
            Triple("id/\\", "translation", 514)
        )
        var live = true
        val packetizers = inputs.map { (track, mode, cap) ->
            SecondaryPacketizer(track, "12345678", mode, cap) { live }
        }
        for (line in listOf(0, 10, 99, 100, 999, 1000, 9, 1)) {
            for ((i, args) in inputs.withIndex()) {
                val (track, mode, cap) = args
                val parts = packetizers[i].splitLyricSecondaryText(line, text)
                assertEquals(beforeThisRound(track, "12345678", mode, line, text, cap), parts)
                assertEquals(text, parts.joinToString(""))
            }
        }
        live = false
        assertTrue(packetizers.all { it.splitLyricSecondaryText(0, text).isEmpty() })
    }

    // Paired, same-input comparison against the immediately preceding binary
    // search implementation. Keep this separate from the round4 time series.
    @Test fun compareCurrentAndPreviousPreparation() {
        val context = androidx.test.platform.app.InstrumentationRegistry.getInstrumentation().targetContext
        val track = "0123456789ab"
        val transfer = "01234567"
        val mode = "translation"
        val text = "在海边看星空".repeat(4)
        context.openFileOutput("secondary-prepare.jsonl",0).bufferedWriter().use { out ->
            for (mtu in listOf(185,192,247,517)) {
                val cap = BleGattPayloadPolicy.maximumNotificationPayload(mtu)
                for (r in -3 until 30) {
                    var expected: List<String>? = null
                    for (previous in listOf(r%2 == 0, r%2 != 0)) {
                        val frames = mutableListOf<String>()
                        val start = System.nanoTime()
                        val cpuStart = android.os.Debug.threadCpuTimeNanos()
                        val packetizer = if (previous) null else SecondaryPacketizer(track, transfer, mode, cap)
                        repeat(120) { index ->
                            val parts = if (previous) beforeThisRound(track,transfer,mode,index,text,cap)
                                else requireNotNull(packetizer).splitLyricSecondaryText(index, text)
                            parts.forEachIndexed { n, part ->
                                val wire = SecondaryPacketizer.buildLyricSecondaryPartJson(
                                    track,transfer,mode,index,n,parts.size,part)
                                check(wire.toByteArray().size <= cap)
                                frames.add(wire)
                            }
                        }
                        val cpuNs = android.os.Debug.threadCpuTimeNanos() - cpuStart
                        val ms = (System.nanoTime() - start) / 1e6
                        check(cpuNs > 0L) { "No thread CPU sample" }
                        if (expected != null) assertEquals(expected, frames)
                        expected = frames
                        if (r >= 0) out.appendLine(org.json.JSONObject().put("round",r)
                            .put("mtu",mtu).put("variant",if (previous) "previous" else "current")
                            .put("parts",frames.size).put("encodeMs",ms).put("threadCpuNs",cpuNs).toString())
                    }
                }
            }
        }
    }

    private fun beforeThisRound(
        trackId: String, transferId: String, mode: String, lineIndex: Int,
        text: String, maximumPayload: Int, current: () -> Boolean = { true }
    ): List<String> {
        if (text.isEmpty() || maximumPayload <= 0 || !current()) return emptyList()
        // Try the smallest count width first. A wider count can only reduce
        // available space, so the number of passes is bounded by text.length digits.
        var count = 1
        while (current()) {
            val pieces = split(trackId, transferId, mode, lineIndex, text, maximumPayload, count, current)
            if (pieces.size.toString().length <= count.toString().length) return pieces
            count = pieces.size
        }
        return emptyList()
    }

    private fun split(
        trackId: String, transferId: String, mode: String, lineIndex: Int, text: String,
        maximumPayload: Int, countHint: Int, current: () -> Boolean
    ): List<String> {
        val parts = mutableListOf<String>()
        fun fits(piece: String, count: Int) = SecondaryPacketizer.buildLyricSecondaryPartJson(
            trackId, transferId, mode, lineIndex, parts.size, count, piece
        ).toByteArray().size <= maximumPayload
        if (countHint == 1 && text.length <= maximumPayload && fits(text, 1)) return listOf(text)
        var start = 0
        // UTF-16 length bounds the final number of parts. Never split a surrogate pair.
        while (start < text.length && current()) {
            var low = start + 1
            var high = minOf(text.length, start + maximumPayload)
            var best = start
            while (low <= high) {
                val middle = (low + high) ushr 1
                val end = if (text[middle - 1].isHighSurrogate()) middle - 1 else middle
                if (end == start || fits(text.substring(start, end), countHint)) {
                    best = end
                    low = middle + 1
                } else high = middle - 1
            }
            if (best <= start) return emptyList()
            parts += text.substring(start, best)
            start = best
        }
        return if (start == text.length) parts else emptyList()
    }

    // Frozen fourth-audit algorithm, using the same Android writer and cap.
    private fun baseline(
        trackId: String,
        transferId: String,
        mode: String,
        lineIndex: Int,
        text: String,
        maximumPayload: Int,
        countHint: Int = 999
    ): List<String> {
        if (countHint != 999 && SecondaryPacketizer.buildLyricSecondaryPartJson(
                trackId, transferId, mode, lineIndex, 0, 1, text).toByteArray().size <= maximumPayload
        ) return listOf(text)
        // String.codePoints() is only available from API 24. Build Unicode scalar
        // strings explicitly so secondary lyrics remain surrogate-safe on minSdk 23.
        val codePoints = buildList {
            var offset = 0
            while (offset < text.length) {
                val codePoint = Character.codePointAt(text, offset)
                add(String(Character.toChars(codePoint)))
                offset += Character.charCount(codePoint)
            }
        }
        val parts = mutableListOf<String>()
        var current = ""
        codePoints.forEach { unit ->
            val candidate = current + unit
            val candidatePayload = SecondaryPacketizer.buildLyricSecondaryPartJson(
                trackId = trackId,
                transferId = transferId,
                mode = mode,
                lineIndex = lineIndex,
                partIndex = parts.size,
                partCount = countHint,
                text = candidate
            ).toByteArray(Charsets.UTF_8)
            if (candidatePayload.size <= maximumPayload) {
                current = candidate
            } else {
                if (current.isBlank()) {
                    return emptyList()
                }
                parts += current
                current = unit
                val singlePayload = SecondaryPacketizer.buildLyricSecondaryPartJson(
                    trackId = trackId,
                    transferId = transferId,
                    mode = mode,
                    lineIndex = lineIndex,
                    partIndex = parts.size,
                    partCount = countHint,
                    text = current
                ).toByteArray(Charsets.UTF_8)
                if (singlePayload.size > maximumPayload) {
                    return emptyList()
                }
            }
        }
        if (current.isNotBlank()) {
            parts += current
        }
        return parts
    }

    @Test fun comparePreparation() {
        val text = "在海边看星空".repeat(4)
        val track = "0123456789ab"
        val transfer = "01234567"
        val mode = "translation"
        val rows = mutableListOf<String>()
        for (mtu in listOf(185, 247, 517)) {
            val cap = BleGattPayloadPolicy.maximumNotificationPayload(mtu)
            for (trial in -3 until 30) {
                val first = trial % 2 == 0
                for (original in listOf(first, !first)) {
                    var packets = 0
                    var bytes = 0
                    val start = System.nanoTime()
                    val packetizer = if (original) null else SecondaryPacketizer(track, transfer, mode, cap)
                    repeat(120) { line ->
                        val parts = if (original) baseline(track, transfer, mode, line, text, cap)
                            else requireNotNull(packetizer).splitLyricSecondaryText(line, text)
                        check(parts.joinToString("") == text)
                        parts.forEachIndexed { index, part ->
                            val encoded = SecondaryPacketizer.buildLyricSecondaryPartJson(
                                track, transfer, mode, line, index, parts.size, part).toByteArray()
                            check(encoded.size <= cap)
                            packets++
                            bytes += encoded.size
                        }
                    }
                    val ms = (System.nanoTime() - start) / 1_000_000.0
                    if (trial >= 0) rows += org.json.JSONObject()
                        .put("build", if (original) "baseline" else "candidate")
                        .put("scenario", "secondary_prepare_120x24")
                        .put("device", "avd-api-${android.os.Build.VERSION.SDK_INT}")
                        .put("mtu", mtu).put("sequence", trial).put("generation", 1)
                        .put("packets", packets).put("bytes", bytes)
                        .put("waitMs", org.json.JSONObject.NULL).put("firstMs", org.json.JSONObject.NULL)
                        .put("completeMs", ms).put("error", "").put("retries", 0).toString()
                }
            }
        }
        val context = androidx.test.platform.app.InstrumentationRegistry.getInstrumentation().targetContext
        context.openFileOutput("round4.jsonl", 0).bufferedWriter().use { writer ->
            rows.forEach { writer.appendLine(it) }
        }
    }

    @Test fun exactWireSizeAndScalarRoundTrip() {
        for (cap in listOf(182, 244, 512)) {
            val text = " 中文\n日語🎼\\\"/".repeat(300)
            val parts = SecondaryPacketizer("123456789abc", "12345678", "translation", cap)
                .splitLyricSecondaryText(119, text)
            assertEquals(text, parts.joinToString(""))
            parts.forEachIndexed { index, piece ->
                assertFalse(piece.last().isHighSurrogate())
                assertTrue(SecondaryPacketizer.buildLyricSecondaryPartJson(
                    "123456789abc", "12345678", "translation", 119, index, parts.size, piece
                ).toByteArray().size <= cap)
            }
        }
        assertTrue(SecondaryPacketizer("t", "id", "translation", 8).splitLyricSecondaryText(0, "🎼").isEmpty())
    }
}
