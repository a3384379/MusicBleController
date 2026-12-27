package com.example.controllerapp.ui

import android.Manifest
import android.os.Build
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.isDisplayed
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollToKey
import androidx.test.core.app.ApplicationProvider
import androidx.test.platform.app.InstrumentationRegistry
import com.example.controllerapp.ControllerApplication
import com.example.controllerapp.MainActivity
import com.example.controllerapp.model.ConnectionPhase
import com.example.controllerapp.data.HistoryCursorEntity
import com.example.controllerapp.data.PlaybackHistoryEntity
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Rule
import org.junit.Test
import org.junit.rules.RuleChain
import org.junit.rules.TestRule
import org.junit.runners.model.Statement

class HistoryActivityRecreationTest {
    private val compose = createAndroidComposeRule<MainActivity>()
    private val permissions = TestRule { base, _ ->
        object : Statement() {
            override fun evaluate() {
                val instrumentation = InstrumentationRegistry.getInstrumentation()
                val packageName = instrumentation.targetContext.packageName
                val required = buildList {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                        add(Manifest.permission.BLUETOOTH_SCAN)
                        add(Manifest.permission.BLUETOOTH_CONNECT)
                    } else {
                        add(Manifest.permission.ACCESS_FINE_LOCATION)
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        add(Manifest.permission.POST_NOTIFICATIONS)
                    }
                }
                required.forEach { instrumentation.uiAutomation.grantRuntimePermission(packageName, it) }
                base.evaluate()
            }
        }
    }

    @get:Rule
    val rules: RuleChain = RuleChain.outerRule(permissions).around(compose)

    @Test
    fun clockHasOneOwnerAcrossNavigationAndRecreation() {
        val repository = ApplicationProvider.getApplicationContext<ControllerApplication>().repository
        val model = compose.runOnIdle {
            androidx.lifecycle.ViewModelProvider(compose.activity)[com.example.controllerapp.ControllerViewModel::class.java]
        }
        fun expectClock(expected: Int) {
            compose.waitUntil(5_000) {
                model.positionConsumers == expected && model.activePositionTimers == expected
            }
        }
        fun publish(position: Long) {
            val packet = org.json.JSONObject().put("type", "playbackState").put("playing", true)
                .put("position", position).put("duration", 180000).toString()
            repository.handleNotification(packet.toByteArray())
            compose.waitUntil(5_000) { model.playback.value.positionMs == position }
        }
        try {
            // Cancel the real scan before the synthetic connection. Its fallback scan
            // otherwise correctly invalidates notifications halfway through a recreation.
            compose.runOnIdle { repository.stopConnection() }
            compose.waitUntil(5000) { model.connection.value.lastReconnectReason == "manual stop" }
            repository.attachTransport { true }
            repository.onTransportReady("Sony", "00:11:22:33:44:55", 247)
            publish(1000)
            expectClock(1)
            for ((index, label) in listOf("播放历史", "设置").withIndex()) {
                compose.onNodeWithContentDescription("打开菜单").performClick()
                compose.onNodeWithText(label).performClick()
                expectClock(0)
                compose.activityRule.scenario.recreate()
                compose.waitForIdle()
                publish(2000L + index)
                expectClock(0)
                compose.onNodeWithContentDescription("返回").performClick()
                expectClock(1)
            }
            compose.onNodeWithTag("compact_lyrics").performClick()
            compose.onNodeWithText("跟随中").assertIsDisplayed()
            compose.activityRule.scenario.recreate()
            compose.waitForIdle()
            expectClock(1)
            repository.updateConnectionPhase(ConnectionPhase.DISCONNECTED)
            compose.waitUntil(5_000) {
                model.positionConsumers == 1 && model.activePositionTimers == 0 &&
                    model.displayedPositionMs.value == model.playback.value.positionMs
            }
            val frozen = model.displayedPositionMs.value
            repository.onTransportReady("Sony", "00:11:22:33:44:55", 247)
            compose.waitForIdle()
            org.junit.Assert.assertEquals(0, model.activePositionTimers)
            org.junit.Assert.assertEquals(frozen, model.displayedPositionMs.value)
            publish(20_000)
            expectClock(1)
        } finally {
            repository.updateConnectionPhase(ConnectionPhase.DISCONNECTED)
            repository.attachTransport(null)
        }
    }

    @Test
    fun recreationRetainsOlderReadingAnchorAndReturnsToRecent() {
        val application = ApplicationProvider.getApplicationContext<ControllerApplication>()
        val repository = application.repository
        val dao = application.database.historyDao()
        try {
            // Use the real Activity and repository, but keep history sync offline.
            // Its failed requests settle normally; no transport stub can be lost on recreate.
            compose.waitForIdle()
            repository.attachTransport(null)
            repository.clearLocalHistory()
            awaitHistory { !repository.history.value.clearing && repository.history.value.sessions.isEmpty() }
            runBlocking {
                dao.commitPage((1L..1_020L).map(::historyRow), HistoryCursorEntity(sinceSessionId = 1_020L))
            }
            repository.showRecentHistory()
            awaitHistory { repository.history.value.sessions.firstOrNull()?.sessionId == 1_020L }

            compose.onNodeWithContentDescription("打开菜单").performClick()
            compose.onNodeWithText("播放历史").performClick()
            compose.onNodeWithTag("history_list").assertIsDisplayed()
            awaitHistory {
                !repository.history.value.loading &&
                    repository.history.value.status.contains("历史命令未发送")
            }
            repeat(2) {
                compose.onNodeWithTag("history_list").performScrollToKey("history_load_more")
                compose.onNodeWithTag("history_load_more").assertIsDisplayed().performClick()
                awaitHistory {
                    !repository.history.value.loading &&
                        repository.history.value.sessions.lastOrNull()?.sessionId == if (it == 0) 21L else 1L
                }
            }
            compose.onNodeWithTag("history_show_recent").assertIsDisplayed()
            val anchor = (30L downTo 21L).firstOrNull {
                compose.onNodeWithTag("history_session_$it").isDisplayed()
            } ?: error("No older-window session visible before Activity recreation")

            compose.activityRule.scenario.recreate()
            compose.waitForIdle()
            awaitHistory {
                !repository.history.value.loading && repository.history.value.showingOlderWindow &&
                    repository.history.value.status.contains("历史命令未发送")
            }
            compose.onNodeWithTag("history_session_$anchor").assertIsDisplayed()
            compose.onNodeWithTag("history_show_recent").assertIsDisplayed().performClick()
            awaitHistory {
                !repository.history.value.showingOlderWindow &&
                    repository.history.value.sessions.size == 500 &&
                    repository.history.value.sessions.firstOrNull()?.sessionId == 1_020L
            }
            compose.onNodeWithText("最近播放").assertIsDisplayed()
            compose.onNodeWithTag("history_session_1020").assertIsDisplayed()
        } finally {
            repository.attachTransport(null)
            repository.clearLocalHistory()
            awaitHistory { !repository.history.value.clearing && repository.history.value.sessions.isEmpty() }
        }
    }

    private fun awaitHistory(condition: () -> Boolean) {
        runBlocking { withTimeout(5_000L) { while (!condition()) delay(10L) } }
    }

    private fun historyRow(id: Long) = PlaybackHistoryEntity(
        sessionId = id, trackKey = "recreation-track-$id", title = "Song $id", artist = "Test Artist",
        album = "Test Album", artworkId = null, startedAt = id * 1_000L,
        endedAt = id * 1_000L + 1_000L, listenedMs = 1_000L, durationMs = 2_000L,
        completed = false, skipped = false, countedPlay = true
    )
}
