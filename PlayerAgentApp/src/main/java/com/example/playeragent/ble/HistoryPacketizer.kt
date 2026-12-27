package com.example.playeragent.ble

import android.util.Base64
import org.json.JSONObject

internal object HistoryPacketizer {
    private const val DELAY = 20L

    // Android's JSON writer may escape slashes in Base64. Budget the actual wire bytes.
    fun chunks(bytes: ByteArray, cap: Int, encode: (Int, Int, Int) -> ByteArray): List<ByteArray>? {
        if (bytes.size !in 1..1_048_576) return null
        val parts = ArrayList<ByteArray>()
        var offset = 0
        while (offset < bytes.size) {
            if (parts.size >= 65_536) return null
            val room = cap - encode(parts.size, offset, 0).size
            var count = minOf(300, bytes.size - offset, 3 * (room / 4))
            while (true) {
                if (count <= 0) return null
                val part = encode(parts.size, offset, count)
                if (part.size <= cap) {
                    parts.add(part)
                    offset += count
                    break
                }
                count = (count - 1) / 3 * 3
            }
        }
        return parts
    }

    fun frames(id: String, type: String, bytes: ByteArray, cap: Int): List<BleNotifyQueue.Packet>? {
        if (bytes.size <= cap) return listOf(BleNotifyQueue.Packet(type, bytes, DELAY))
        fun envelope(kind: String) = JSONObject().put("type", kind).put("requestId", id)
        val parts = chunks(bytes, cap) { index, offset, count ->
            envelope("historyPayloadChunk").put("index", index)
                .put("data", Base64.encodeToString(bytes, offset, count, Base64.NO_WRAP))
                .toString().toByteArray()
        } ?: return null
        val start = envelope("historyPayloadStart").put("responseType", type)
            .put("size", bytes.size).put("chunks", parts.size).toString().toByteArray()
        val end = envelope("historyPayloadEnd").put("responseType", type).toString().toByteArray()
        if (start.size > cap || end.size > cap) return null
        return buildList {
            add(BleNotifyQueue.Packet("historyPayloadStart", start, DELAY))
            parts.forEach { add(BleNotifyQueue.Packet("historyPayloadChunk", it, DELAY)) }
            add(BleNotifyQueue.Packet("historyPayloadEnd", end, DELAY))
        }
    }

    fun error(id: String, type: String, message: String, cap: Int): ByteArray? {
        var length = minOf(message.length, 100)
        while (length >= 0) {
            if (length > 0 && message[length - 1].isHighSurrogate()) length--
            val result = JSONObject().put("type", "playHistoryError").put("requestId", id)
                .put("responseType", type).put("message", message.take(length)).toString().toByteArray()
            if (result.size <= cap) return result
            length--
        }
        return null
    }
}
