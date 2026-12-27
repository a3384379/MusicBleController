package com.example.controllerapp.ui

import android.content.Context
import android.graphics.Bitmap
import android.os.SystemClock
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.State
import androidx.compose.runtime.remember
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.graphics.toPixelMap
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertTextEquals
import androidx.compose.ui.test.captureToImage
import androidx.compose.ui.test.click
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollToKey
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeDown
import androidx.compose.ui.test.swipeUp
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.navigation.compose.rememberNavController
import androidx.test.core.app.ApplicationProvider
import com.example.controllerapp.model.ArtworkState
import com.example.controllerapp.model.ConnectionPhase
import com.example.controllerapp.model.ConnectionState
import com.example.controllerapp.model.ControllerSettings
import com.example.controllerapp.model.LyricDisplayMode
import com.example.controllerapp.model.LyricLine
import com.example.controllerapp.model.LyricsState
import com.example.controllerapp.model.SecondaryPhase
import com.example.controllerapp.model.SecondaryProgress
import com.example.controllerapp.model.PlaybackState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import java.io.File

class FullLyricsInteractionTest {
    @get:Rule val compose = createComposeRule()

    private val connected = ConnectionState(phase = ConnectionPhase.CONNECTED, characteristicReady = true)
    private fun line(i: Int) = LyricLine(i, i * 1_000L, 1_000, "歌词 line $i")

    private fun saveScreenshot(name: String) {
        val bitmap = compose.onRoot().captureToImage().asAndroidBitmap()
        try {
            val context = ApplicationProvider.getApplicationContext<Context>()
            File(context.cacheDir, "batch4-lyrics-$name.png").outputStream().use {
                assertTrue(bitmap.compress(Bitmap.CompressFormat.PNG, 100, it))
            }
        } finally {
            bitmap.recycle()
        }
    }

    @Composable
    private fun LineObserver(currentLine: State<Int>, index: Int, record: (Int, Boolean) -> Unit) {
        val active = rememberIsCurrentLine(currentLine, index).value
        SideEffect { record(index, active) }
    }

    // Mirror the screen. Reading currentLine in the parent here would
    // recompose all three sibling observers on seek, regardless of their state.
    @Composable
    private fun ActiveLineObserver(
        currentLine: State<Int>,
        lines: List<LyricLine>,
        position: State<Long>,
        offset: Long,
        record: (Int) -> Unit
    ) {
        val current = currentLine.value
        SideEffect { record(current) }
        FullLyricRow(lines[current], position, offset,
            LyricDisplayMode.ORIGINAL, true, false, true, {}, {})
    }

    @Test fun lineObserverSkipsTicksInsideSameLineAndChangesOnSeekAndOffset() {
        val position = mutableLongStateOf(0L)
        val offset = mutableLongStateOf(0L)
        val lines = (0..50).map(::line)
        val changes = mutableListOf<Int>()
        val updates = List(lines.size) { mutableListOf<Boolean>() }
        val record: (Int, Boolean) -> Unit = { index, active -> updates[index] += active }
        compose.setContent {
            val currentLine = rememberCurrentLine(lines, position, offset.longValue, -1)
            LineObserver(currentLine, 0, record)
            LineObserver(currentLine, 1, record)
            LineObserver(currentLine, 23, record)
            ActiveLineObserver(currentLine, lines, position, offset.longValue) { changes += it }
        }
        fun textFor(index: Int): AnnotatedString {
            val results = mutableListOf<TextLayoutResult>()
            compose.onNodeWithTag("lyric_original_$index", useUnmergedTree = true)
                .performSemanticsAction(SemanticsActions.GetTextLayoutResult) { it(results) }
            return results.single().layoutInput.text
        }
        val start = textFor(0)
        repeat(16) { n -> compose.runOnIdle { position.longValue = 50L * (n + 1) } }
        val advanced = textFor(0)
        assertEquals(start.text, advanced.text)
        assertTrue(start.spanStyles.first().item.color != advanced.spanStyles.first().item.color)
        assertEquals(7, advanced.spanStyles.first().end)
        compose.runOnIdle {
            assertEquals(listOf(0), changes)
            position.longValue = 23_700L
        }
        compose.runOnIdle {
            assertEquals(listOf(true, false), updates[0])
            assertEquals(listOf(false), updates[1])
            assertEquals(listOf(false, true), updates[23])
            offset.longValue = 400L
        }
        compose.runOnIdle { assertEquals(listOf(0, 23, 24), changes) }
        // 23.7 s + 400 ms is one tenth of the way through the ten-character line.
        val shifted = textFor(24)
        assertEquals(lines[24].text, shifted.text)
        assertEquals(1, shifted.spanStyles.first().end)
        assertEquals(advanced.spanStyles.first().item.color, shifted.spanStyles.first().item.color)
    }

    @Test fun compactPlaybackAtDoubleFontKeepsBothLanguagesAndNextLineTappable() {
        val lines = listOf(line(0), line(1).copy(
            text = "长句会在此处自然换行", translation = "翻译可见", romanization = "pinyin"
        ), line(2))
        var taps = 0
        compose.setContent {
            val density = LocalDensity.current
            CompositionLocalProvider(LocalDensity provides Density(density.density, 2f)) {
                MaterialTheme(colorScheme = darkColorScheme()) {
                    Column(Modifier.size(320.dp, 520.dp).verticalScroll(rememberScrollState())) {
                        val clock = remember { mutableLongStateOf(1_100) }
                        CompactLyrics(rememberCurrentLine(lines, clock, 0, -1),
                            LyricsState(fullLines = lines, isFinal = true),
                            ControllerSettings(lyricDisplayMode = LyricDisplayMode.ALL, lyricOffsetMs = 0),
                            clock) { taps++ }
                    }
                }
            }
        }
        val bounds = compose.onNodeWithTag("compact_lyrics").getUnclippedBoundsInRoot()
        listOf("翻译可见", "pinyin", "歌词 line 2").forEach { label ->
            val row = compose.onNodeWithText(label, useUnmergedTree = true).getUnclippedBoundsInRoot()
            assertTrue("clipped: $label", row.bottom > row.top && row.top >= bounds.top && row.bottom <= bounds.bottom)
        }
        saveScreenshot("playback-large")
        compose.onNodeWithTag("compact_lyrics").performClick()
        compose.runOnIdle { assertEquals(1, taps) }
    }

    @Test fun sliderPreviewDoesNotRepeatOnReleaseOrJumpToAnOldAck() {
        val playback = mutableStateOf(PlaybackState(volumeCurrent = 3, volumeMax = 15))
        val connected = mutableStateOf(true)
        val sent = mutableListOf<Int>()
        compose.setContent {
            MaterialTheme {
                VolumeControl(playback.value, connected.value) { sent.add(it) }
            }
        }
        val slider = compose.onNodeWithTag("playback_volume")
        slider.performTouchInput { down(center); moveBy(Offset(width * 0.2f, 0f)) }
        compose.mainClock.advanceTimeBy(170)
        compose.waitForIdle()
        assertEquals(1, sent.size)
        assertTrue(sent.single() > 3)
        compose.runOnIdle { playback.value = playback.value.copy(volumeCurrent = 4) }
        slider.performTouchInput { up() }
        compose.onNodeWithText(sent.single().toString()).assertIsDisplayed()
        compose.mainClock.advanceTimeBy(750)
        compose.onNodeWithText("4").assertIsDisplayed()
        assertEquals(1, sent.size)
        slider.performTouchInput { down(center); moveBy(Offset(-width * 0.2f,0f)) }
        compose.runOnIdle { connected.value = false }
        slider.performTouchInput { up() }
        compose.mainClock.advanceTimeBy(240)
        compose.onNodeWithText("4").assertIsDisplayed()
        assertEquals(1,sent.size)
    }

    @Test fun volumeAccessibilityHasOneStepPerLevelAndHandlesLargeType() {
        val playback = mutableStateOf(PlaybackState(volumeCurrent = 3, volumeMax = 15))
        val sent = mutableListOf<Int>()
        compose.setContent {
            val density = LocalDensity.current
            CompositionLocalProvider(LocalDensity provides Density(density.density, 2f)) {
                ControllerTheme {
                    Surface(
                        color = MaterialTheme.colorScheme.background,
                        contentColor = MaterialTheme.colorScheme.onSurface
                    ) {
                        Box(Modifier.padding(horizontal = 16.dp)) {
                            VolumeControl(playback.value, true) { sent.add(it) }
                        }
                    }
                }
            }
        }
        val slider = compose.onNodeWithTag("playback_volume")
        val range = slider.fetchSemanticsNode().config[SemanticsProperties.ProgressBarRangeInfo]
        assertEquals(14, range.steps)
        slider.performSemanticsAction(SemanticsActions.SetProgress) { it(3.8f) }
        compose.waitForIdle()
        assertEquals(listOf(4), sent)
        compose.runOnIdle { playback.value = PlaybackState(volumeCurrent = 100, volumeMax = 100) }
        val results = mutableListOf<TextLayoutResult>()
        compose.onNodeWithText("100").performSemanticsAction(SemanticsActions.GetTextLayoutResult) { it(results) }
        assertEquals(1, results.single().lineCount)
        assertFalse(results.single().hasVisualOverflow)
        assertEquals(99, slider.fetchSemanticsNode().config[SemanticsProperties.ProgressBarRangeInfo].steps)
        val pixels = compose.onNodeWithText("100").captureToImage().toPixelMap()
        var dark = 1f
        var bright = 0f
        for (y in 0 until pixels.height) for (x in 0 until pixels.width) {
            val level = pixels[x, y].luminance()
            dark = minOf(dark, level)
            bright = maxOf(bright, level)
        }
        assertTrue("volume label contrast", (bright + 0.05f) / (dark + 0.05f) >= 4.5f)
        saveScreenshot("volume-large")
        compose.runOnIdle { playback.value = PlaybackState(volumeCurrent = 1, volumeMax = Int.MAX_VALUE) }
        assertEquals(0, slider.fetchSemanticsNode().config[SemanticsProperties.ProgressBarRangeInfo].steps)
    }

    @Test fun volumeScaleChangeAndCancellationRetireTheOldDragWithoutReplayingIt() {
        val playback = mutableStateOf(PlaybackState(volumeCurrent = 3, volumeMax = 15))
        val sent = mutableListOf<Int>()
        compose.setContent { VolumeControl(playback.value, true) { sent.add(it) } }
        val slider = compose.onNodeWithTag("playback_volume")
        slider.performTouchInput { down(center); moveBy(Offset(width * 0.25f, 0f)) }
        compose.mainClock.advanceTimeBy(150)
        compose.waitForIdle()
        val accepted = sent.single()
        compose.runOnIdle { playback.value = playback.value.copy(volumeCurrent = accepted) }
        slider.performTouchInput { moveBy(Offset(-width * 0.3f, 0f)); cancel() }
        compose.mainClock.advanceTimeBy(750)
        compose.onNodeWithText(accepted.toString()).assertIsDisplayed()
        assertEquals(listOf(accepted), sent)

        slider.performTouchInput { down(center); moveBy(Offset(-width * 0.2f, 0f)) }
        compose.runOnIdle { playback.value = PlaybackState(volumeCurrent = 35, volumeMax = 100) }
        slider.performTouchInput { up() }
        compose.mainClock.advanceTimeBy(750)
        compose.onNodeWithText("35").assertIsDisplayed()
        assertEquals(listOf(accepted), sent)
        slider.performSemanticsAction(SemanticsActions.SetProgress) { it(36f) }
        compose.waitForIdle()
        assertEquals(listOf(accepted, 36), sent)
    }

    @Test fun cancelledTouchesDoNotCommitEitherSliderOrStrandTheThumb() {
        val playback = PlaybackState(volumeCurrent = 3, volumeMax = 15, durationMs = 60_000)
        val sent = mutableListOf<Int>()
        val seeks = mutableListOf<Long>()
        compose.setContent {
            Column {
                VolumeControl(playback, true) { sent.add(it) }
                PlaybackProgress(playback, remember { mutableLongStateOf(1_000) }, true) { seeks += it }
            }
        }
        for (tag in listOf("playback_volume", "playback_seek")) {
            compose.onNodeWithTag(tag).performTouchInput {
                down(center)
                moveBy(Offset(width * 0.25f, 0f))
                cancel()
            }
        }
        compose.mainClock.advanceTimeBy(300)
        compose.waitForIdle()
        assertTrue("cancelled gestures sent volume=$sent seek=$seeks", sent.isEmpty() && seeks.isEmpty())
        compose.onNodeWithText("3").assertIsDisplayed()
        compose.onNodeWithTag("playback_seek").performTouchInput { click(center) }
        compose.onNodeWithTag("playback_volume").performTouchInput { click(center) }
        compose.waitForIdle()
        assertTrue(seeks.single() in 29_000..31_000)
        assertTrue(sent.single() in 7..8)
    }

    @Test fun generationChangeOrDisconnectCancelsScrubAndNewTapWorks() {
        val playback = mutableStateOf(PlaybackState(trackId = "same", generation = 1, durationMs = 60_000))
        val connected = mutableStateOf(true)
        val seeks = mutableListOf<Long>()
        compose.setContent {
            PlaybackProgress(playback.value, remember { mutableLongStateOf(1_000) }, connected.value) { seeks += it }
        }
        val slider = compose.onNodeWithTag("playback_seek")
        slider.performTouchInput { down(center); moveBy(Offset(width * 0.2f,0f)) }
        compose.runOnIdle { playback.value = playback.value.copy(generation = 2) }
        slider.performTouchInput { up() }
        slider.performTouchInput { down(center); moveBy(Offset(width * 0.2f,0f)) }
        compose.runOnIdle { connected.value = false }
        slider.performTouchInput { up() }
        assertTrue(seeks.isEmpty())
        compose.runOnIdle { connected.value = true }
        slider.performTouchInput { click(center) }
        compose.waitForIdle()
        assertTrue(seeks.single() in 29_000..31_000)
    }

    @Test fun shortRowsFitBesideSeekWithoutShiftingAndLongRowsKeepTheirWidth() {
        val selected = mutableStateOf(false)
        val lyric = mutableStateOf(line(1))
        compose.setContent {
            MaterialTheme {
                Box(Modifier.size(310.dp, 600.dp)) {
                    FullLyricRow(lyric.value, remember { mutableLongStateOf(1_200) }, 0, LyricDisplayMode.ORIGINAL, selected.value,
                        selected.value, true, {}, {})
                }
            }
        }
        val row = compose.onNodeWithTag("lyric_row_1")
        val text = compose.onNodeWithTag("lyric_original_1", useUnmergedTree = true)
        val action = compose.onNodeWithTag("lyric_seek_time_1", useUnmergedTree = true)
        val before = row.getUnclippedBoundsInRoot()
        assertTrue(before.bottom - before.top <= 64.dp)
        compose.runOnIdle { selected.value = true }
        assertEquals(before, row.getUnclippedBoundsInRoot())
        val inline = action.getUnclippedBoundsInRoot()
        assertTrue(inline.left > text.getUnclippedBoundsInRoot().right)
        assertTrue(inline.bottom - inline.top >= 48.dp)
        compose.runOnIdle { lyric.value = line(1).copy(text = "这是一行足够长的测试文本".repeat(4)) }
        assertTrue(action.getUnclippedBoundsInRoot().top >= text.getUnclippedBoundsInRoot().bottom)
        val expanded = row.getUnclippedBoundsInRoot()
        compose.runOnIdle { selected.value = false }
        assertEquals(expanded,row.getUnclippedBoundsInRoot())
    }

    @Test fun activeSecondaryStatusMatchesSelectionAndRetriesOnlyItsAttempt() {
        val token = SecondaryProgress(SecondaryPhase.FAILED)
        val received = SecondaryProgress(SecondaryPhase.RECEIVING, 12, 60)
        val state = mutableStateOf(LyricsState(trackId = "one", fullLines = (0..59).map(::line),
            isFinal = true, secondaryProgress = mapOf("translation" to received,
                "romanization" to SecondaryProgress(SecondaryPhase.UNAVAILABLE))))
        val mode = mutableStateOf(LyricDisplayMode.ORIGINAL_TRANSLATION)
        val retries = mutableListOf<String>()
        val link = mutableStateOf(connected)
        compose.setContent {
            MaterialTheme {
                FullLyricsContent(link.value, PlaybackState(title = "海边的清晨", artist = "测试曲目"), state.value, ArtworkState(),
                    ControllerSettings(lyricDisplayMode = mode.value), remember { mutableLongStateOf(0) }, rememberNavController(),
                    true, { mode.value = it }, { error("must not retry primary") }, {}, {}, {}, {},
                    onRetrySecondary = { key, attempt -> assertTrue(token === attempt); retries += key })
            }
        }
        val status = compose.onNodeWithTag("lyrics_status", useUnmergedTree = true)
        status.assertTextEquals("翻译 12/60 行")
        compose.onNodeWithText("暂无翻译").assertDoesNotExist()
        saveScreenshot("secondary-progress")
        compose.onNodeWithText("原文").performClick()
        status.assertDoesNotExist()
        compose.onNodeWithText("罗马音").performClick()
        status.assertTextEquals("暂无罗马音")
        compose.onNodeWithText("翻译").performClick()
        compose.runOnIdle { state.value = state.value.copy(secondaryProgress = mapOf("translation" to token)) }
        status.assertTextEquals("翻译加载失败")
        compose.onNodeWithText("重试翻译").assertIsDisplayed().performClick()
        assertEquals(listOf("translation"), retries)
        saveScreenshot("secondary-retry")
        compose.runOnIdle { link.value = ConnectionState() }
        status.assertTextEquals("连接后获取翻译")
        compose.onNodeWithText("重试翻译").assertDoesNotExist()
    }

    @Test
    fun followingReanchorsMeasuredRowsAndChangesGenerationWithoutSeeking() {
        val short = (0..70).map(::line)
        val state = mutableStateOf(LyricsState(trackId = "song", generation = 1L, fullLines = short, isFinal = true))
        val position = mutableLongStateOf(22_000L)
        val seeks = mutableListOf<Long>()
        compose.setContent {
            MaterialTheme {
                FullLyricsContent(
                    connected, PlaybackState(), state.value, ArtworkState(),
                    ControllerSettings(lyricOffsetMs = 0), position,
                    rememberNavController(), false, {}, {}, { seeks += it }, {}, {}, {}
                )
            }
        }
        val list = compose.onNodeWithTag("full_lyrics_list")
        fun assertCentered(id: Int) {
            compose.waitForIdle()
            val viewport = list.getUnclippedBoundsInRoot()
            val row = compose.onNodeWithTag("lyric_row_$id").assertIsDisplayed().getUnclippedBoundsInRoot()
            assertEquals((viewport.top + viewport.bottom).value / 2f, (row.top + row.bottom).value / 2f, 2f)
        }
        assertCentered(22)
        compose.runOnIdle { position.longValue = 23_000L }
        assertCentered(23)
        compose.runOnIdle {
            state.value = state.value.copy(fullLines = short.map {
                if (it.index == 23) it.copy(translation = "完整翻译和更多文字".repeat(4)) else it
            })
        }
        assertCentered(23)
        compose.runOnIdle { position.longValue = 56_000L }
        assertCentered(56)
        list.performTouchInput { swipeUp(durationMillis = 500) }
        compose.onNodeWithTag("lyrics_return_current").assertTextEquals("回到当前歌词")
        compose.runOnIdle {
            state.value = state.value.copy(generation = 2L)
            position.longValue = 14_000L
        }
        assertCentered(14)
        compose.onNodeWithTag("lyrics_return_current").assertTextEquals("跟随中")
        assertTrue(seeks.isEmpty())
    }

    @Test
    fun dragBrowseSurvivesTimeMediaUpdatesAndPartialCompletionUntilReturnOrTrackChange() {
        val lines = (0..30).map(::line)
        val lyrics = mutableStateOf(LyricsState(trackId = "one", partialFullLines = lines.take(25)))
        val position = mutableLongStateOf(1_000L)
        val seeks = mutableListOf<Long>()
        compose.setContent {
            MaterialTheme(colorScheme = lightColorScheme()) {
                FullLyricsContent(
                    connected, PlaybackState(title = "Song"), lyrics.value, ArtworkState(),
                    ControllerSettings(lyricOffsetMs = 0), position,
                    rememberNavController(), true, {}, {}, { seeks += it }, {}, {}, {}
                )
            }
        }
        compose.waitForIdle()
        compose.onNodeWithTag("full_lyrics_list").performTouchInput { swipeUp(durationMillis = 500) }
        compose.onNodeWithTag("lyrics_return_current").assertIsDisplayed()
            .assertTextEquals("回到当前歌词")
        compose.onNodeWithTag("full_lyrics_list").performScrollToKey(10)
        compose.waitForIdle()
        val viewport = compose.onNodeWithTag("full_lyrics_list").getUnclippedBoundsInRoot()
        val viewportCenter = (viewport.top.value + viewport.bottom.value) / 2f
        val visible = (0..24).mapNotNull { index ->
            val nodes = compose.onAllNodesWithTag("lyric_row_$index").fetchSemanticsNodes()
            if (nodes.isEmpty()) null else {
                val bounds = compose.onNodeWithTag("lyric_row_$index").getUnclippedBoundsInRoot()
                if (bounds.bottom <= viewport.top || bounds.top >= viewport.bottom) null else index to bounds
            }
        }
        val centered = visible.minWithOrNull(compareBy<Pair<Int, androidx.compose.ui.unit.DpRect>> { (_, bounds) ->
            when {
                viewportCenter < bounds.top.value -> bounds.top.value - viewportCenter
                viewportCenter > bounds.bottom.value -> viewportCenter - bounds.bottom.value
                else -> 0f
            }
        }.thenBy { (_, bounds) ->
            kotlin.math.abs((bounds.top.value + bounds.bottom.value) / 2f - viewportCenter)
        }.thenBy { it.first })!!.first
        val selected = (0..24).filter { index ->
            compose.onAllNodesWithTag("lyric_seek_time_$index", useUnmergedTree = true)
                .fetchSemanticsNodes().isNotEmpty()
        }
        assertEquals(listOf(centered), selected)
        val before = compose.onNodeWithTag("lyric_row_10").getUnclippedBoundsInRoot()
        compose.mainClock.advanceTimeBy(5_000)
        compose.runOnIdle {
            position.longValue = 20_000L
            lyrics.value = lyrics.value.copy(fullLines = lines, isFinal = true)
        }
        compose.waitForIdle()
        compose.onNodeWithTag("lyrics_return_current").assertTextEquals("回到当前歌词")
        val after = compose.onNodeWithTag("lyric_row_10").getUnclippedBoundsInRoot()
        assertEquals(before.top.value, after.top.value, 1f)
        saveScreenshot("browsing")
        assertTrue("drag and media updates must never seek", seeks.isEmpty())
        compose.onNodeWithTag("lyrics_return_current").performTouchInput { click(center) }
        compose.onNodeWithTag("lyrics_return_current").assertTextEquals("跟随中")
        compose.onNodeWithTag("lyric_row_20").assertIsDisplayed()
        saveScreenshot("following")
        compose.runOnIdle { position.longValue = 24_000L }
        compose.onNodeWithTag("lyric_row_24").assertIsDisplayed()
        compose.onNodeWithTag("full_lyrics_list").performTouchInput { swipeUp(durationMillis = 500) }
        compose.onNodeWithTag("lyrics_return_current").assertTextEquals("回到当前歌词")
        compose.runOnIdle { lyrics.value = lyrics.value.copy(trackId = "two"); position.longValue = 4_000L }
        compose.onNodeWithTag("lyrics_return_current").assertTextEquals("跟随中")
        compose.onNodeWithTag("lyric_row_4").assertIsDisplayed()
        compose.runOnIdle { position.longValue = 8_000L }
        compose.onNodeWithTag("lyric_row_8").assertIsDisplayed()
        assertTrue(seeks.isEmpty())
    }

    @Test
    fun tapSelectedLineSeeksOnceAndControlsHaveRealTouchTargets() {
        val seeks = mutableListOf<Long>()
        compose.setContent {
            MaterialTheme {
                FullLyricsContent(
                    connected, PlaybackState(), LyricsState(trackId = "one", fullLines = (0..20).map(::line), isFinal = true),
                    ArtworkState(), ControllerSettings(lyricOffsetMs = 0), remember { mutableLongStateOf(0) },
                    rememberNavController(), true, {}, {}, { seeks += it }, {}, {}, {}
                )
            }
        }
        compose.waitForIdle()
        SystemClock.sleep(300)
        compose.onNodeWithTag("lyric_row_0").performTouchInput { click(center) }
        compose.onNodeWithTag("lyrics_return_current").assertTextEquals("回到当前歌词")
        assertTrue(seeks.isEmpty())
        compose.mainClock.advanceTimeBy(500)
        compose.onNodeWithTag("lyric_seek_time_0", useUnmergedTree = true).assertExists()
        val returnBounds = compose.onNodeWithTag("lyrics_return_current").getUnclippedBoundsInRoot()
        assertTrue(returnBounds.bottom - returnBounds.top >= 48.dp)
        val time = compose.onNodeWithTag("lyric_seek_time_0", useUnmergedTree = true)
        val timeBounds = time.getUnclippedBoundsInRoot()
        assertTrue(timeBounds.bottom - timeBounds.top >= 48.dp)
        compose.onNodeWithTag("lyric_row_0").performTouchInput { click(center) }
        compose.waitForIdle()
        assertEquals(listOf(0L), seeks)
        compose.onNodeWithTag("lyrics_return_current").assertTextEquals("跟随中")
        SystemClock.sleep(300)
        compose.onNodeWithTag("lyric_row_0").performTouchInput { click(center) }
        compose.onNodeWithTag("lyric_seek_time_0", useUnmergedTree = true)
            .performTouchInput { click(center) }
        assertEquals(listOf(0L, 0L), seeks)
    }

    @Test
    fun nonzeroWindowSelectionKeepsItsIdentityWhenFullLyricsArrive() {
        val all = (0..60).map(::line)
        val lyrics = mutableStateOf(LyricsState(trackId = "one", windowLines = all.subList(20, 25)))
        val seeks = mutableListOf<Long>()
        compose.setContent {
            MaterialTheme {
                FullLyricsContent(
                    connected, PlaybackState(), lyrics.value, ArtworkState(),
                    ControllerSettings(lyricOffsetMs = 0), remember { mutableLongStateOf(22_000) },
                    rememberNavController(), true, {}, {}, { seeks += it }, {}, {}, {}
                )
            }
        }
        compose.waitForIdle()
        SystemClock.sleep(300)
        compose.onNodeWithTag("lyric_row_22").assertIsDisplayed()
            .performTouchInput { click(center) }
        compose.onNodeWithTag("lyric_seek_time_22", useUnmergedTree = true).assertIsDisplayed()
        compose.runOnIdle { lyrics.value = lyrics.value.copy(fullLines = all, isFinal = true) }
        compose.onNodeWithTag("lyric_seek_time_22", useUnmergedTree = true).assertIsDisplayed()
            .performTouchInput { click(center) }
        assertEquals(listOf(22_000L), seeks)
    }

    @Test
    fun fullLyricsArrivingDuringDragKeepTheVisibleSelectionIdentity() {
        val all = (0..60).map(::line)
        val lyrics = mutableStateOf(LyricsState(trackId = "one", windowLines = all.subList(20, 40)))
        val seeks = mutableListOf<Long>()
        compose.setContent {
            MaterialTheme {
                FullLyricsContent(
                    connected, PlaybackState(), lyrics.value, ArtworkState(),
                    ControllerSettings(lyricOffsetMs = 0), remember { mutableLongStateOf(22_000) },
                    rememberNavController(), true, {}, {}, { seeks += it }, {}, {}, {}
                )
            }
        }
        compose.waitForIdle()
        val list = compose.onNodeWithTag("full_lyrics_list")
        list.performTouchInput { down(center); moveBy(Offset(0f, -80f)) }
        compose.onNodeWithTag("lyrics_return_current").assertTextEquals("回到当前歌词")
        fun selectedIds(): List<Int> = (20..39).filter { index ->
            compose.onAllNodesWithTag("lyric_seek_time_$index", useUnmergedTree = true)
                .fetchSemanticsNodes().isNotEmpty()
        }
        val before = selectedIds().single()
        compose.runOnIdle { lyrics.value = lyrics.value.copy(fullLines = all, isFinal = true) }
        assertEquals(listOf(before), selectedIds())
        list.performTouchInput { up() }
        assertTrue(seeks.isEmpty())
    }

    @Test
    fun browsingSelectsLongLineContainingViewportCenterEvenWhenNextCenterIsCloser() {
        val longLine = LyricLine(0, 0, 1_000, "long lyrics 中文 English ".repeat(100))
        val lines = listOf(longLine) + (1..20).map(::line)
        val seeks = mutableListOf<Long>()
        compose.setContent {
            MaterialTheme {
                FullLyricsContent(
                    connected, PlaybackState(), LyricsState(trackId = "one", fullLines = lines, isFinal = true),
                    ArtworkState(), ControllerSettings(lyricOffsetMs = 0), remember { mutableLongStateOf(0) },
                    rememberNavController(), true, {}, {}, { seeks += it }, {}, {}, {}
                )
            }
        }
        compose.waitForIdle()
        val list = compose.onNodeWithTag("full_lyrics_list")
        list.performTouchInput { swipeUp(durationMillis = 500) }
        compose.onNodeWithTag("lyrics_return_current").assertTextEquals("回到当前歌词")
        list.performScrollToKey(1)
        list.performTouchInput { swipeDown(startY = height * 0.1f, endY = height * 0.8f, durationMillis = 1_000) }
        compose.waitForIdle()
        val viewport = list.getUnclippedBoundsInRoot()
        val longBounds = compose.onNodeWithTag("lyric_row_0").getUnclippedBoundsInRoot()
        val nextBounds = compose.onNodeWithTag("lyric_row_1").getUnclippedBoundsInRoot()
        val center = (viewport.top.value + viewport.bottom.value) / 2f
        assertTrue(longBounds.top.value < center && longBounds.bottom.value > center)
        assertTrue(nextBounds.top.value > center && nextBounds.top.value < viewport.bottom.value)
        assertTrue(kotlin.math.abs((nextBounds.top.value + nextBounds.bottom.value) / 2f - center) <
            kotlin.math.abs((longBounds.top.value + longBounds.bottom.value) / 2f - center))
        compose.onNodeWithTag("lyric_seek_time_0", useUnmergedTree = true).assertExists()
        compose.onNodeWithTag("lyric_seek_time_1", useUnmergedTree = true).assertDoesNotExist()
        assertTrue(seeks.isEmpty())
    }

    @Test
    fun longOriginalAndAuxiliaryTextWrapWithoutSelectionOrCurrentChangingGeometry() {
        val original = "很长的歌词 mixed English and 中文 ".repeat(18)
        val translation = "Long translated text 翻译 ".repeat(18)
        val romanization = "romanization text ".repeat(18)
        val current = mutableStateOf(false)
        val selected = mutableStateOf(false)
        val mode = mutableStateOf(LyricDisplayMode.ALL)
        compose.setContent {
            val density = LocalDensity.current
            CompositionLocalProvider(LocalDensity provides Density(density.density, 2f)) {
                MaterialTheme(colorScheme = lightColorScheme()) {
                    Box(Modifier.size(320.dp, 360.dp)) {
                        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState())) {
                            FullLyricRow(
                                LyricLine(8, 8_000, 1_000, original, translation, romanization),
                                remember { mutableLongStateOf(8_000) }, 0, mode.value, current.value, selected.value, true, {}, {}
                            )
                        }
                    }
                }
            }
        }
        fun textLayout(tag: String): TextLayoutResult {
            val results = mutableListOf<TextLayoutResult>()
            compose.onNodeWithTag(tag, useUnmergedTree = true)
                .performSemanticsAction(SemanticsActions.GetTextLayoutResult) { it(results) }
            return results.single()
        }
        val initial = textLayout("lyric_original_8")
        assertTrue(initial.lineCount > 3)
        assertFalse(initial.hasVisualOverflow)
        saveScreenshot("long-text-large")
        assertFalse(textLayout("lyric_aux_8_0").hasVisualOverflow)
        assertFalse(textLayout("lyric_aux_8_1").hasVisualOverflow)
        compose.onNodeWithTag("lyric_original_8", useUnmergedTree = true).assertTextEquals(original)
        compose.runOnIdle { current.value = true; selected.value = true }
        val active = textLayout("lyric_original_8")
        assertEquals(initial.size, active.size)
        assertEquals(initial.lineCount, active.lineCount)
        assertFalse(active.hasVisualOverflow)
        compose.runOnIdle { mode.value = LyricDisplayMode.ORIGINAL_TRANSLATION }
        compose.onNodeWithTag("lyric_aux_8_0", useUnmergedTree = true).assertTextEquals(translation)
        compose.runOnIdle { mode.value = LyricDisplayMode.ORIGINAL_ROMANIZATION }
        compose.onNodeWithTag("lyric_aux_8_0", useUnmergedTree = true).assertTextEquals(romanization)
        compose.runOnIdle { mode.value = LyricDisplayMode.ORIGINAL }
        compose.onNodeWithTag("lyric_aux_8_0", useUnmergedTree = true).assertDoesNotExist()
    }

    @Test
    fun lyricColorsMeetContrastOnWorstCaseWhiteArtwork() {
        val base = Color(0xff090b10)
        val brightArt = Color.White.copy(alpha = 0.76f).compositeOver(base)
        val background = Color(0xc8090b10).compositeOver(brightArt)
        val ordinary = Color.White.copy(alpha = 0.76f).compositeOver(background)
        val highlight = Color(0xff8ee6a3)
        fun contrast(color: Color) = (color.luminance() + 0.05f) / (background.luminance() + 0.05f)
        assertTrue(contrast(ordinary) >= 4.5f)
        assertTrue(contrast(highlight) >= 4.5f)
    }

    @Test
    fun compactLargeFontKeepsRetryAndAllModeChoicesVisibleWithoutHorizontalPanning() {
        val mode = mutableStateOf(LyricDisplayMode.ORIGINAL_TRANSLATION)
        val failure = SecondaryProgress(SecondaryPhase.FAILED)
        val calls = mutableListOf<String>()
        compose.setContent {
            val density = LocalDensity.current
            CompositionLocalProvider(LocalDensity provides Density(density.density, 2f)) {
                val nav = rememberNavController()
                Box(Modifier.size(360.dp, 320.dp)) {
                    FullLyricsContent(
                        connected, PlaybackState(), LyricsState(trackId = "one",
                            fullLines = (0..20).map(::line), isFinal = true,
                            secondaryProgress = mapOf("translation" to failure)),
                        ArtworkState(), ControllerSettings(lyricOffsetMs = 0, lyricDisplayMode = mode.value),
                        remember { mutableLongStateOf(0) }, nav, true, { mode.value = it }, { error("wrong retry") }, {}, {}, {}, {},
                        { language, token ->
                            assertTrue(token === failure)
                            calls += language
                        }
                    )
                }
            }
        }
        val list = compose.onNodeWithTag("full_lyrics_list")
        val before = list.getUnclippedBoundsInRoot()
        val status = compose.onNodeWithTag("lyrics_status", useUnmergedTree = true)
        status.assertIsDisplayed().assertTextEquals("翻译加载失败")
        val retry = compose.onNodeWithContentDescription("重试翻译")
        val bounds = retry.assertIsDisplayed().getUnclippedBoundsInRoot()
        assertTrue(bounds.right <= 360.dp && bounds.bottom <= before.top)
        assertTrue("retry must be at least 48dp: $bounds",
            bounds.right - bounds.left >= 48.dp && bounds.bottom - bounds.top >= 48.dp)
        saveScreenshot("compact-retry")
        retry.performTouchInput { click(center) }
        assertEquals(listOf("translation"), calls)
        compose.onNodeWithTag("lyrics_mode_menu").performClick()
        compose.onNodeWithText("罗马音").assertIsDisplayed().performClick()
        assertEquals(LyricDisplayMode.ORIGINAL_ROMANIZATION, mode.value)
        retry.assertDoesNotExist()
        status.assertTextEquals("正在获取罗马音")
        assertEquals(before, list.getUnclippedBoundsInRoot())
        compose.onNodeWithTag("lyrics_mode_menu").performClick()
        compose.onNodeWithText("原文").assertIsDisplayed().performClick()
        status.assertDoesNotExist()
        assertEquals(before, list.getUnclippedBoundsInRoot())
    }

    @Test
    fun compactLandscapeAndLargeFontKeepLyricsAndReturnReachableInBothThemes() {
        val dark = mutableStateOf(false)
        val seeks = mutableListOf<Long>()
        compose.setContent {
            val density = LocalDensity.current
            CompositionLocalProvider(LocalDensity provides Density(density.density, 2f)) {
                MaterialTheme(colorScheme = if (dark.value) darkColorScheme() else lightColorScheme()) {
                    Box(Modifier.size(400.dp, 320.dp)) {
                        FullLyricsContent(
                            connected, PlaybackState(),
                            LyricsState(trackId = "one", fullLines = (0..20).map(::line), isFinal = true),
                            ArtworkState(), ControllerSettings(lyricOffsetMs = 0), remember { mutableLongStateOf(0) },
                            rememberNavController(), true, {}, {}, { seeks += it }, {}, {}, {}
                        )
                    }
                }
            }
        }
        for (isDark in listOf(false, true)) {
            compose.runOnIdle { dark.value = isDark }
            val list = compose.onNodeWithTag("full_lyrics_list")
            val bounds = list.getUnclippedBoundsInRoot()
            assertTrue("lyrics must retain room for two large lines", bounds.bottom - bounds.top >= 112.dp)
            val statusBounds = compose.onNodeWithTag("lyrics_status", useUnmergedTree = true)
                .getUnclippedBoundsInRoot()
            assertTrue("status must not cover lyrics", statusBounds.bottom <= bounds.top)
            assertTrue("status must fit without panning", statusBounds.right <= 360.dp)
            val textBounds = compose.onNodeWithTag("lyric_original_0", useUnmergedTree = true)
                .getUnclippedBoundsInRoot()
            assertTrue("the current original line must be fully readable",
                textBounds.top >= bounds.top && textBounds.bottom <= bounds.bottom)
            list.performTouchInput {
                swipeUp(durationMillis = 100)
                down(center)
            }
            SystemClock.sleep(600)
            list.performTouchInput { up() }
            compose.onNodeWithTag("lyrics_return_current").assertIsDisplayed()
                .assertTextEquals("回到当前歌词")
            val button = compose.onNodeWithTag("lyrics_return_current").getUnclippedBoundsInRoot()
            assertTrue("return action must fit on one line", button.bottom - button.top <= 52.dp)
            assertTrue("stopping inertia must not seek", seeks.isEmpty())
            saveScreenshot(if (isDark) "compact-dark" else "compact-light")
            compose.onNodeWithTag("lyrics_return_current").performTouchInput { click(center) }
            compose.onNodeWithTag("lyrics_return_current").assertTextEquals("跟随中")
            SystemClock.sleep(300)
            compose.onNodeWithTag("lyric_original_0", useUnmergedTree = true)
                .performTouchInput { click(center) }
            compose.onNodeWithTag("lyric_seek_time_0", useUnmergedTree = true).assertExists()
            assertTrue("first lyric touch only selects", seeks.isEmpty())
            compose.onNodeWithTag("lyrics_return_current").performTouchInput { click(center) }
        }
    }
}
