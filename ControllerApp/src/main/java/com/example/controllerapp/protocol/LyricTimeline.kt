package com.example.controllerapp.protocol

import com.example.controllerapp.model.LyricLine

object LyricTimeline {
    /** Built once for an immutable full document or window. Keep the
     * linear semantics for unsorted timestamps and duplicate server IDs. */
    internal class LineIndex(private val lines: List<LyricLine>) {
        private val ordered: Boolean
        private val byId: Map<Int,Int>?
        private val firstId = lines.firstOrNull()?.index ?: 0

        init {
            var sorted = true
            var dense = true
            for (i in lines.indices) {
                if (i > 0 && lines[i].timeMs < lines[i-1].timeMs) sorted = false
                if (lines[i].index != firstId + i) dense = false
            }
            ordered = sorted
            byId = if (dense) null else buildMap {
                for (i in lines.indices.reversed()) put(lines[i].index, i)
            }
        }

        fun position(positionMs: Long, serverLineIndex: Int = -1): Int {
            if (lines.isEmpty()) return -1
            val candidate = if (byId == null) serverLineIndex - firstId else byId[serverLineIndex] ?: -1
            if (candidate in lines.indices &&
                lines[candidate].timeMs <= positionMs + SERVER_LEAD_TOLERANCE_MS
            ) return candidate
            if (!ordered) return lines.indexOfLast { it.timeMs <= positionMs }.coerceAtLeast(0)
            var low = 0
            var high = lines.size
            while (low < high) {
                val mid = (low + high) ushr 1
                if (lines[mid].timeMs <= positionMs) low = mid + 1 else high = mid
            }
            return (low - 1).coerceAtLeast(0)
        }
    }

    fun currentLinePosition(
        lines: List<LyricLine>,
        positionMs: Long,
        serverLineIndex: Int = -1
    ): Int {
        if (lines.isEmpty()) return -1
        val byTime = lines.indexOfLast { it.timeMs <= positionMs }
        val serverPosition = lines.indexOfFirst { it.index == serverLineIndex }
        return when {
            serverPosition >= 0 &&
                lines[serverPosition].timeMs <= positionMs + SERVER_LEAD_TOLERANCE_MS ->
                serverPosition
            byTime >= 0 -> byTime
            else -> 0
        }
    }

    fun currentWordPosition(line: LyricLine, positionMs: Long): Int =
        line.words.indexOfLast { positionMs >= it.startMs }.coerceAtLeast(0)

    fun lineProgress(line: LyricLine, positionMs: Long): Float {
        val duration = line.durationMs.coerceAtLeast(1L)
        return ((positionMs - line.timeMs).toFloat() / duration.toFloat()).coerceIn(0f, 1f)
    }

    /**
     * Returns a 0..1 highlight amount for every UTF-16 character in the original line.
     *
     * QQ QRC normally supplies word timing. Distributing each word duration across its
     * characters avoids the old whole-word jump while preserving spaces and punctuation from
     * [LyricLine.text]. Lines without word timing gracefully fall back to their line duration.
     */
    fun characterProgresses(line: LyricLine, positionMs: Long): FloatArray =
        HighlightLayout(line).progresses(positionMs)

    internal class HighlightLayout(private val line: LyricLine) {
        private class Span(val from: Int, val until: Int, val startMs: Long, val durationMs: Long)

        private val spans = prepare()

        private fun prepare(): List<Span> {
            if (line.text.isEmpty() || line.words.isEmpty()) return emptyList()
            val starts = LongArray(line.words.size) { index ->
                resolveWordStartMs(line, line.words[index].startMs) ?: return emptyList()
            }
            val mapped = ArrayList<Span>(starts.size)
            var cursor = 0
            line.words.forEachIndexed { index, word ->
                if (word.text.isEmpty() || cursor >= line.text.length) return@forEachIndexed
                val start = line.text.indexOf(word.text, startIndex = cursor)
                if (start < 0) return@forEachIndexed
                cursor = start + word.text.length
                mapped.add(Span(start, cursor, starts[index], effectiveWordDurationMs(line, index, starts)))
            }
            return mapped
        }

        fun progresses(positionMs: Long): FloatArray {
            if (spans.isEmpty()) return distributedCharacterProgress(line.text.length, lineProgress(line, positionMs))
            val result = FloatArray(line.text.length)
            var cursor = 0
            var previous = 0f
            for (index in spans.indices) {
                val span = spans[index]
                val progress = ((positionMs - span.startMs).toFloat() / span.durationMs.toFloat()).coerceIn(0f, 1f)
                val separatorProgress = if (index == 0) progress else previous
                for (i in cursor until span.from) result[i] = separatorProgress
                val sweep = progress * (span.until - span.from)
                for (i in span.from until span.until) result[i] = (sweep - (i - span.from)).coerceIn(0f, 1f)
                cursor = span.until
                previous = progress
            }
            for (i in cursor until result.size) result[i] = previous
            return result
        }
    }

    private fun effectiveWordDurationMs(
        line: LyricLine,
        wordPosition: Int,
        wordStarts: LongArray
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

    private const val SERVER_LEAD_TOLERANCE_MS = 1_000L
    private const val WORD_START_EARLY_TOLERANCE_MS = 120L
    private const val WORD_START_LATE_TOLERANCE_MS = 2_000L
}
