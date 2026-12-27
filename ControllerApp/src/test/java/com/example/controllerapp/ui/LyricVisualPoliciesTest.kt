package com.example.controllerapp.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LyricVisualPoliciesTest {
    @Test
    fun `measured row centers account for content padding and long originals remain visible`() {
        assertEquals(-112, LyricBrowsePolicy.followOffsetPx(320, 24, 48))
        assertEquals(-68, LyricBrowsePolicy.followOffsetPx(320, 24, 136))
        assertEquals(0, LyricBrowsePolicy.followOffsetPx(320, 24, 500))
        assertEquals(0, LyricBrowsePolicy.followOffsetPx(320, 24, 0))
    }

    @Test
    fun `scrolling and recent release cannot activate a lyric`() {
        assertFalse(LyricBrowsePolicy.canActivate(true, 1_000, 5_000))
        assertFalse(LyricBrowsePolicy.canActivate(false, 1_000, 1_249))
        assertTrue(LyricBrowsePolicy.canActivate(false, 1_000, 1_250))
        assertFalse(LyricBrowsePolicy.canActivate(false, 1_000, 999))
        assertTrue(LyricBrowsePolicy.canActivate(false, Long.MIN_VALUE, 0))
    }

    @Test
    fun `first lyric tap selects and second connected tap confirms seek`() {
        val first = LyricBrowsePolicy.onLineTapped(
            browsing = false,
            selectedLineId = null,
            tappedLineId = 8,
            lineTimeMs = 42_300,
            connected = true
        )
        assertEquals(8, first.selectedLineId)
        assertNull(first.seekPositionMs)

        val confirmed = LyricBrowsePolicy.onLineTapped(
            browsing = true,
            selectedLineId = first.selectedLineId,
            tappedLineId = 8,
            lineTimeMs = 42_300,
            connected = true
        )
        assertEquals(42_300L, confirmed.seekPositionMs)
    }

    @Test
    fun `disconnected lyric selection never seeks`() {
        val result = LyricBrowsePolicy.onLineTapped(true, 3, 3, 8_000, false)
        assertEquals(3, result.selectedLineId)
        assertNull(result.seekPositionMs)
    }

    @Test
    fun `nearest viewport line follows visual center`() {
        assertEquals(
            4,
            LyricBrowsePolicy.nearestLine(
                listOf(
                    LyricViewportItem(3, 100, 140),
                    LyricViewportItem(4, 180, 230),
                    LyricViewportItem(5, 280, 340)
                ),
                viewportCenterPx = 220
            )
        )
    }

    @Test
    fun `viewport center inside long line takes priority over closer adjacent center`() {
        assertEquals(20, LyricBrowsePolicy.nearestLine(
            listOf(LyricViewportItem(20, -900, 300), LyricViewportItem(21, 308, 408)),
            viewportCenterPx = 250
        ))
        assertEquals(21, LyricBrowsePolicy.nearestLine(
            listOf(LyricViewportItem(20, -900, 300), LyricViewportItem(21, 308, 408)),
            viewportCenterPx = 306
        ))
    }

    @Test fun cachedSpectrumMatchesOriginalFramesThroughPauseSeekAndTrackChanges() {
        val reference = mapOf(
            0 to listOf(0.16980274f, 0.15623876f, 0.14247197f),
            1 to listOf(0.17470577f, 0.15091512f, 0.14171647f),
            900 to listOf(0.4657496f, 0.55052966f, 0.29370615f),
            1001 to listOf(0.1756545f, 0.16294162f, 0.12303777f),
            2371 to listOf(0.15900217f, 0.14701165f, 0.14688191f),
            3504 to listOf(0.44774827f, 0.46949276f, 0.28913817f)
        )
        val engine = NaturalSpectrumEngine(36)
        val seeds = listOf("", "first-song", "新歌", "short")
        repeat(4_000) { i ->
            val frame = SpectrumFrame(seeds[i / 1000], (i % 137) * 50L, i % 37 !in 0..4,
                (i % 73) / 72f, "${i / 40}:${(i / 4) % 10}")
            val bars = engine.levels(frame)
            reference[i]?.let { expected ->
                listOf(0, 13, 34).forEachIndexed { j, index ->
                    assertEquals("frame $i bar $index", expected[j], bars[index], 1e-6f)
                }
            }
        }
    }

    @Test fun spectrumSnapshotsStayIndependentAndTrackSwitchResetsBands() {
        for (count in listOf(0, 1, 2, 3, 36, 71)) {
            val engine = NaturalSpectrumEngine(count)
            val first = SpectrumFrame("track-a", 1_000L, true, 0.42f, "4:2")
            val initial = engine.levels(first)
            val saved = initial.copyOf()
            repeat(200) { i ->
                val frame = first.copy(positionMs = 1_000L + i * 50L, playing = i % 7 != 0,
                    wordSignature = "4:$i")
                val levels = engine.levels(frame)
                assertTrue(levels.all { it in 0f..1f })
            }
            assertTrue(initial.contentEquals(saved))
            val next = first.copy(trackSeed = "新歌")
            assertTrue(engine.levels(next).contentEquals(NaturalSpectrumEngine(count).levels(next)))
            assertTrue(engine.levels(first).contentEquals(saved))
        }
    }

    @Test
    fun `natural spectrum is bounded varied and track specific`() {
        val firstEngine = NaturalSpectrumEngine(36)
        val first = firstEngine.levels(
            SpectrumFrame("track-a", 12_000, true, 0.42f, "4:2")
        )
        val second = NaturalSpectrumEngine(36).levels(
            SpectrumFrame("track-b", 12_000, true, 0.42f, "4:2")
        )

        assertTrue(first.all { it in 0f..1f })
        assertTrue(first.maxOrNull()!! - first.minOrNull()!! > 0.08f)
        assertFalse(first.contentEquals(second))
    }
}
