package com.example.playeragent.logging

import android.util.Log
import java.text.SimpleDateFormat
import java.util.ArrayDeque
import java.util.Date
import java.util.Locale

object LogBuffer {

    private const val MAX_ENTRIES = 300
    private val entries = RecentLogWindow(MAX_ENTRIES)
    private val timestampFormat = SimpleDateFormat(
        "yyyy-MM-dd HH:mm:ss.SSS",
        Locale.US
    )

    @Synchronized
    fun append(message: String) {
        val singleLineMessage = message
            .replace("\r\n", " | ")
            .replace('\r', ' ')
            .replace('\n', ' ')
            .let(::truncateMessage)
        Log.i(TAG, singleLineMessage)
        entries.append("[${timestampFormat.format(Date())}] $singleLineMessage")
    }

    @Synchronized
    fun getRecentLogs(limit: Int): List<String> = entries.recent(limit.coerceIn(0, MAX_REQUEST_LIMIT))

    @Synchronized
    fun getAllLogs(): List<String> = entries.recent(MAX_ENTRIES)

    @Synchronized
    internal fun changesSince(nextId: Long) = entries.changesSince(nextId)

    @Synchronized
    fun clear() {
        entries.clear()
    }

    private fun truncateMessage(message: String): String {
        if (message.length <= MAX_MESSAGE_LENGTH) {
            return message
        }
        return message.take(MAX_MESSAGE_LENGTH - TRUNCATED_SUFFIX.length) +
            TRUNCATED_SUFFIX
    }

    private const val MAX_REQUEST_LIMIT = 300
    private const val MAX_MESSAGE_LENGTH = 300
    private const val TRUNCATED_SUFFIX = "...<truncated>"
    private const val TAG = "PlayerAgentLogBuffer"
}

/** Accessed under LogBuffer's lock. Sequence numbers are internal to the
 * process and never appear in the exported or BLE log text. */
internal class RecentLogWindow(private val capacity: Int) {
    data class Changes(val firstId: Long, val nextId: Long, val added: List<String>)
    private val entries = ArrayDeque<String>()
    private var nextId = 0L

    init { require(capacity > 0) }

    fun append(value: String) {
        if (entries.size == capacity) entries.removeFirst()
        entries.addLast(value)
        nextId++
    }

    fun clear() {
        // Keep IDs monotonic so clearing and refilling the same number of
        // identical lines cannot be mistaken for an unchanged list.
        entries.clear()
    }

    fun recent(limit: Int): List<String> {
        val count = limit.coerceIn(0, entries.size)
        if (count == 0) return emptyList()
        if (count == entries.size) return entries.toList()
        val iterator = entries.descendingIterator()
        val result = ArrayList<String>(count)
        repeat(count) { result.add(iterator.next()) }
        result.reverse()
        return result
    }

    fun changesSince(cursor: Long): Changes {
        val first = nextId - entries.size
        val retainedCursor = cursor.coerceIn(first, nextId)
        return Changes(first, nextId, recent((nextId - retainedCursor).toInt()))
    }
}
