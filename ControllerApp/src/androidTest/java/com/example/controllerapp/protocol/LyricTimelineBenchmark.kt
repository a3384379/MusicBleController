package com.example.controllerapp.protocol

import androidx.test.platform.app.InstrumentationRegistry
import com.example.controllerapp.model.LyricLine
import com.example.controllerapp.model.LyricWord
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Test

class LyricTimelineBenchmark {
    private val timed = (0 until 300).map { n ->
        val words = (0 until 10).map { i ->
            LyricWord(i, n * 1_200L + 120L * i, 100, "字$i")
        }
        LyricLine(n, n * 1_200L, 1_200, words.joinToString(" ") { it.text }, words = words)
    }

    @Test fun wordTimingMatchesThePreviousRendererAtEveryBoundary() {
        val line = timed.last()
        val relative = line.words.map { it.copy(startMs = it.startMs - line.timeMs, durationMs = 0) }
        val repeated = LyricLine(0,0,800," ♪ 字 字 🎧  ", words = listOf("字","字","🎧").mapIndexed { i,t ->
            LyricWord(i, i * 300L, 0, t)
        })
        for (candidate in listOf(line, line.copy(words = relative), line.copy(words = emptyList()),
            line.copy(text = ""), line.copy(text = "no matches"), repeated,
            line.copy(words = listOf(line.words.first().copy(startMs = -300_000))),
            line.copy(words = line.words.mapIndexed { i,w -> if (i % 3 == 0) w.copy(text = "") else w }))) {
            val cache = LyricTimeline.HighlightLayout(candidate)
            for (position in -200L..1_800L) {
                val time = candidate.timeMs + position
                assertArrayEquals(previous(candidate,time),cache.progresses(time),0f)
            }
        }
    }

    @Test fun compareLookupAndHighlightIncludingPreparation() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        context.openFileOutput("lyric-render.jsonl", 0).bufferedWriter().use { output ->
            for (round in -3..29) {
                var expected: Long? = null
                for (old in listOf(round % 2 == 0, round % 2 != 0)) {
                    var checksum = 0L
                    var current = -1
                    var layout: LyricTimeline.HighlightLayout? = null
                    val start = System.nanoTime()
                    val cpuStart = android.os.Debug.threadCpuTimeNanos()
                    val index = if (old) null else LyricTimeline.LineIndex(timed)
                    repeat(4_500) { tick ->
                        val now = tick * 80L
                        val server = if (tick % 3 == 0) -1 else tick / 15
                        val i = index?.position(now, server)
                            ?: LyricTimeline.currentLinePosition(timed, now, server)
                        if (!old && current != i) layout = LyricTimeline.HighlightLayout(timed[i])
                        current = i
                        val progress = if (old) previous(timed[i], now) else requireNotNull(layout).progresses(now)
                        checksum = checksum * 31 + i + progress.contentHashCode()
                    }
                    val cpuNs = android.os.Debug.threadCpuTimeNanos() - cpuStart
                    val ms = (System.nanoTime() - start) / 1e6
                    check(cpuNs > 0L) { "No thread CPU sample" }
                    expected?.let { assertEquals(it.toLong(),checksum) }
                    expected = checksum
                    if (round >= 0) output.appendLine(JSONObject().put("round",round)
                        .put("variant", if (old) "previous" else "current").put("lines",timed.size)
                        .put("ticks",4500).put("elapsedMs",ms).put("threadCpuNs",cpuNs)
                        .put("checksum",checksum.toString()).toString())
                }
            }
        }
    }

    // Frozen pre-index QRC reducer. This is the compatibility oracle, not a UI time estimate.
    private fun previous(line: LyricLine, positionMs: Long): FloatArray {
        if (line.text.isEmpty()) return FloatArray(0)
        if (line.words.isEmpty()) {
            return distributedCharacterProgress(line.text.length, LyricTimeline.lineProgress(line, positionMs))
        }

        val resolvedWordStarts = line.words.map { word ->
            resolveWordStartMs(line, word.startMs)
        }
        if (resolvedWordStarts.any { it == null }) {
            return distributedCharacterProgress(line.text.length, LyricTimeline.lineProgress(line, positionMs))
        }
        val wordStarts = resolvedWordStarts.filterNotNull()

        val result = FloatArray(line.text.length)
        var searchFrom = 0
        var mappedWords = 0
        var previousEnd = 0
        var previousProgress = 0f

        line.words.forEachIndexed { index, word ->
            if (word.text.isEmpty() || searchFrom >= line.text.length) return@forEachIndexed
            val wordStart = line.text.indexOf(word.text, startIndex = searchFrom)
            if (wordStart < 0) return@forEachIndexed
            val wordEnd = (wordStart + word.text.length).coerceAtMost(line.text.length)
            val durationMs = effectiveWordDurationMs(line, index, wordStarts)
            val wordProgress = (
                (positionMs - wordStarts[index]).toFloat() / durationMs.toFloat()
            ).coerceIn(0f, 1f)

            val separatorProgress = if (mappedWords == 0) wordProgress else previousProgress
            for (characterIndex in previousEnd until wordStart) {
                result[characterIndex] = separatorProgress
            }
            val characterSweep = wordProgress * (wordEnd - wordStart)
            for (characterIndex in wordStart until wordEnd) {
                result[characterIndex] = (
                    characterSweep - (characterIndex - wordStart)
                ).coerceIn(0f, 1f)
            }

            mappedWords += 1
            previousEnd = wordEnd
            previousProgress = wordProgress
            searchFrom = wordEnd
        }

        if (mappedWords == 0) {
            return distributedCharacterProgress(line.text.length, LyricTimeline.lineProgress(line, positionMs))
        }
        for (characterIndex in previousEnd until line.text.length) {
            result[characterIndex] = previousProgress
        }
        return result
    }

    private fun effectiveWordDurationMs(
        line: LyricLine,
        wordPosition: Int,
        wordStarts: List<Long>
    ): Long {
        val word = line.words[wordPosition]
        if (word.durationMs > 0L) return word.durationMs
        val wordStartMs = wordStarts[wordPosition]
        val nextStartMs = wordStarts.getOrNull(wordPosition + 1)
        if (nextStartMs != null && nextStartMs > wordStartMs) {
            return nextStartMs - wordStartMs
        }
        val lineEndMs = line.timeMs + line.durationMs
        return (lineEndMs - wordStartMs).coerceAtLeast(1L)
    }

    private fun resolveWordStartMs(line: LyricLine, rawStartMs: Long): Long? {
        val lineEndMs = line.timeMs + line.durationMs.coerceAtLeast(1L)
        if (rawStartMs in (line.timeMs - WORD_START_EARLY_TOLERANCE_MS)..
            (lineEndMs + WORD_START_LATE_TOLERANCE_MS)
        ) {
            return rawStartMs
        }
        if (rawStartMs >= 0L &&
            rawStartMs <= line.durationMs + WORD_START_LATE_TOLERANCE_MS
        ) {
            return line.timeMs + rawStartMs
        }
        return null
    }

    private fun distributedCharacterProgress(length: Int, progress: Float): FloatArray {
        val characterSweep = progress.coerceIn(0f, 1f) * length
        return FloatArray(length) { index ->
            (characterSweep - index).coerceIn(0f, 1f)
        }
    }

    private val WORD_START_EARLY_TOLERANCE_MS = 120L
    private val WORD_START_LATE_TOLERANCE_MS = 2_000L
}
