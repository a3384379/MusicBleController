package com.example.playeragent.ble

import android.util.Base64
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.ByteArrayOutputStream

class HistoryPacketizerTest {
    @Test fun headFixtureIsByteIdenticalToAndroidWriter() {
        val raw = """{"type":"playHistoryPage","requestId":"history-head-ABCD1234","items":[{"sessionId":2000,"trackKey":"fixture","title":"夏日🎵 \/ 测试","artist":"A","album":"B","artworkId":null,"startedAt":123,"endedAt":null,"listenedMs":1000,"durationMs":190000,"countedPlay":true}],"hasMore":true,"nextBeforeSessionId":2000}"""
        val actual = HistoryPacketizer.frames("history-head-ABCD1234", "playHistoryPage", raw.toByteArray(), 182)!!
        val golden = """{"type":"historyPayloadStart","requestId":"history-head-ABCD1234","responseType":"playHistoryPage","size":315,"chunks":5}
{"type":"historyPayloadChunk","requestId":"history-head-ABCD1234","index":0,"data":"eyJ0eXBlIjoicGxheUhpc3RvcnlQYWdlIiwicmVxdWVzdElkIjoiaGlzdG9yeS1oZWFkLUFCQ0QxMjM0IiwiaXRlbXMiOlt7"}
{"type":"historyPayloadChunk","requestId":"history-head-ABCD1234","index":1,"data":"InNlc3Npb25JZCI6MjAwMCwidHJhY2tLZXkiOiJmaXh0dXJlIiwidGl0bGUiOiLlpI\/ml6Xwn461IFwvIOa1i+ivlSIs"}
{"type":"historyPayloadChunk","requestId":"history-head-ABCD1234","index":2,"data":"ImFydGlzdCI6IkEiLCJhbGJ1bSI6IkIiLCJhcnR3b3JrSWQiOm51bGwsInN0YXJ0ZWRBdCI6MTIzLCJlbmRlZEF0IjpudWxs"}
{"type":"historyPayloadChunk","requestId":"history-head-ABCD1234","index":3,"data":"LCJsaXN0ZW5lZE1zIjoxMDAwLCJkdXJhdGlvbk1zIjoxOTAwMDAsImNvdW50ZWRQbGF5Ijp0cnVlfV0sImhhc01vcmUiOnRy"}
{"type":"historyPayloadChunk","requestId":"history-head-ABCD1234","index":4,"data":"dWUsIm5leHRCZWZvcmVTZXNzaW9uSWQiOjIwMDB9"}
{"type":"historyPayloadEnd","requestId":"history-head-ABCD1234","responseType":"playHistoryPage"}"""
        assertEquals(golden, actual.joinToString("\n") { String(it.value) })
    }

    @Test fun escapedJsonFitsEveryPacketAndRoundTrips() {
        for (mtu in listOf(185, 247, 517)) {
            val cap = BleGattPayloadPolicy.maximumNotificationPayload(mtu)
            for (id in listOf("history-since-1234ABCD", "h-mzj4tt12")) {
                for (title in listOf("海边的星空 夏日特别演唱会现场版 ".repeat(2), "心愿祝愿美好心愿".repeat(2), "🕊️/音符")) {
                    val rows = JSONArray()
                    for (n in 1..20) rows.put(JSONObject().apply {
                        put("sessionId", 10000+n)
                        put("trackKey", "ab12".repeat(16))
                        put("title", title+n)
                        put("artist", "测试歌手")
                        put("album", "夏日专辑")
                        put("artworkId", JSONObject.NULL)
                        put("startedAt", 1800000000000L+n*240000)
                        put("endedAt", 1800000210000L+n*240000)
                        put("listenedMs", 210000)
                        put("durationMs", 216000)
                        put("completed", true)
                        put("skipped", false)
                        put("countedPlay", true)
                    })
                    val src = JSONObject().put("type","playHistorySince").put("requestId",id)
                        .put("items",rows).put("lastSessionId",10020).put("hasMore",true)
                        .toString().toByteArray()
                    checkFrames(src, id, "playHistorySince", cap)
                    checkFrames(src, id, "playHistoryPage", cap)
                    checkFrames(src, id, "playStats", cap)
                }
            }
        }
    }

    private fun checkFrames(src: ByteArray, id: String, type: String, cap: Int) {
        val frames = requireNotNull(HistoryPacketizer.frames(id, type, src, cap))
        assertTrue(frames.all { it.value.size <= cap })
        val start = JSONObject(String(frames.first().value))
        assertEquals(src.size, start.getInt("size"))
        assertEquals(frames.size-2, start.getInt("chunks"))
        val out = ByteArrayOutputStream()
        frames.drop(1).dropLast(1).forEachIndexed { index, packet ->
            val chunk = JSONObject(String(packet.value))
            assertEquals(index, chunk.getInt("index"))
            assertEquals(id, chunk.getString("requestId"))
            out.write(Base64.decode(chunk.getString("data"), Base64.NO_WRAP))
        }
        assertArrayEquals(src, out.toByteArray())
        assertEquals(type, JSONObject(String(frames.last().value)).getString("responseType"))
    }

    @Test fun smallMtuShortFramesAndErrorTruncation() {
        val type = "playStats"
        assertNull(HistoryPacketizer.frames("id", type, ByteArray(512), 20))
        assertNull(HistoryPacketizer.error("id", type, "error", 20))
        val error = requireNotNull(HistoryPacketizer.error("id", type, "中文🎵".repeat(100), 182))
        assertTrue(error.size <= 182)
        assertEquals("id", JSONObject(String(error)).getString("requestId"))
        assertEquals(type, HistoryPacketizer.frames("id", type, ByteArray(80), 182)!!.single().type)
    }
}
