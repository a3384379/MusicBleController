package com.example.playeragent.ble

import org.json.JSONObject

/** Scoped to one prepared transfer, including its negotiated payload limit. */
internal class SecondaryPacketizer(
    trackId: String, transferId: String, mode: String, private val maximumPayload: Int,
    private val current: () -> Boolean = { true }
) {
    // Use the real Android writer once for the escaped identifiers and keys.
    // The three numbers are one digit here. Only their widths and text vary.
    private val baseBytes = buildLyricSecondaryPartJson(
        trackId, transferId, mode, 0, 0, 1, ""
    ).toByteArray().size

    fun splitLyricSecondaryText(lineIndex: Int, text: String): List<String> {
        if (text.isEmpty() || lineIndex < 0 || !current()) return emptyList()
        val envelope = baseBytes + decimalWidth(lineIndex) - 1
        if (envelope >= maximumPayload) return emptyList()
        var countWidth = 1
        while (current()) {
            val parts = ArrayList<String>()
            val budget = maximumPayload - envelope - (countWidth - 1)
            var start = 0
            while (start < text.length) {
                var available = budget - (decimalWidth(parts.size) - 1)
                var end = start
                while (end < text.length) {
                    if (!current()) return emptyList()
                    val scalar = Character.codePointAt(text, end)
                    // Reject malformed UTF-16 instead of emitting replacement bytes.
                    if (scalar in 0xd800..0xdfff) return emptyList()
                    val size = escapedUtf8Size(scalar)
                    if (size > available) break
                    available -= size
                    end += Character.charCount(scalar)
                }
                if (end == start) return emptyList()
                if (start == 0 && end == text.length) return if (current()) listOf(text) else emptyList()
                parts += text.substring(start, end)
                start = end
            }
            val requiredWidth = decimalWidth(parts.size)
            if (requiredWidth <= countWidth) return if (current()) parts else emptyList()
            // Each pass strictly increases width. The caller still encodes and
            // checks the actual size of every frame before enqueueing Start.
            countWidth = requiredWidth
        }
        return emptyList()
    }

    private fun decimalWidth(value: Int) = when {
        value < 10 -> 1
        value < 100 -> 2
        value < 1000 -> 3
        else -> value.toString().length
    }

    private fun escapedUtf8Size(scalar: Int): Int = when {
        // Use the platform writer for characters it may escape (including '/').
        scalar < 0x20 || scalar == '"'.code || scalar == '\\'.code || scalar == '/'.code ||
            scalar == 0x2028 || scalar == 0x2029 ->
            JSONObject.quote(scalar.toChar().toString()).toByteArray().size - 2
        scalar < 0x80 -> 1
        scalar < 0x800 -> 2
        scalar < 0x10000 -> 3
        else -> 4
    }

    companion object {
        fun buildLyricSecondaryPartJson(
            trackId: String,
            transferId: String,
            mode: String,
            lineIndex: Int,
            partIndex: Int,
            partCount: Int,
            text: String
        ): String {
            return JSONObject()
                .put("type", "lyricSecondaryPart")
                .put("trackId", trackId)
                .put("transferId", transferId)
                .put("mode", mode)
                .put("lineIndex", lineIndex)
                .put("partIndex", partIndex)
                .put("partCount", partCount)
                .put("text", text)
                .toString()
        }
    }
}
