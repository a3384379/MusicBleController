package com.example.playeragent.logging

import org.junit.Assert.assertEquals
import org.junit.Test

class RecentLogWindowTest {
    @Test fun randomizedRolloverAndClearAgreeWithFullSnapshots() {
        val random = kotlin.random.Random(185)
        val source = RecentLogWindow(300)
        val reference = ArrayDeque<String>()
        var rows = emptyList<String>()
        var cursor = 0L
        var next = 0L
        repeat(500) {
            if (random.nextInt(9) == 0) {
                source.clear()
                reference.clear()
            }
            repeat(random.nextInt(450)) {
                val line = "repeat ${random.nextInt(5)}"
                if (reference.size == 300) reference.removeFirst()
                reference.addLast(line)
                source.append(line)
                next++
            }
            val update = source.changesSince(cursor)
            val retained = (cursor - update.firstId).coerceIn(0L, rows.size.toLong()).toInt()
            rows = rows.takeLast(retained) + update.added
            cursor = update.nextId
            assertEquals(next, cursor)
            assertEquals(reference.toList(), rows)
            val limit = random.nextInt(-5, 350)
            assertEquals(reference.takeLast(limit.coerceAtLeast(0)), source.recent(limit))
            assertEquals(emptyList<String>(), source.changesSince(cursor).added)
        }
    }
}
