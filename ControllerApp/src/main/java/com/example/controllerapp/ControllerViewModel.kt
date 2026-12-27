package com.example.controllerapp

import android.app.Application
import android.animation.ValueAnimator
import android.os.Build
import android.os.PowerManager
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.example.controllerapp.model.AppExperienceMode
import com.example.controllerapp.model.ArtworkQuality
import com.example.controllerapp.model.LyricDisplayMode
import com.example.controllerapp.model.LyricsState
import kotlinx.coroutines.flow.Flow
import com.example.controllerapp.model.PlaybackPerformanceMode
import com.example.controllerapp.media.PlaybackClockPolicy
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.map
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import androidx.core.content.ContextCompat
import kotlinx.coroutines.launch

internal fun Flow<LyricsState>.readerUpdates(): Flow<LyricsState> =
    map { it.forReading() }.distinctUntilChanged()

class ControllerViewModel(application: Application) : AndroidViewModel(application) {
    private val controllerApplication = application as ControllerApplication
    private val repository = controllerApplication.repository
    private val commands = controllerApplication.commandGateway

    val connection = repository.connection
    val playback = repository.playback
    val lyrics = repository.lyrics
    internal val readerLyrics = lyrics.readerUpdates()
    val artwork = repository.artwork
    val diagnostics = repository.diagnostics
    val history = repository.history
    val settings = repository.settings

    private val _displayedPositionMs = MutableStateFlow(0L)
    val displayedPositionMs: StateFlow<Long> = _displayedPositionMs.asStateFlow()
    internal var activePositionTimers = 0
        private set
    internal val positionConsumers get() = _displayedPositionMs.subscriptionCount.value
    private val uiVisible = MutableStateFlow(false)
    private val _reduceAnimations = MutableStateFlow(false)
    val reduceAnimations: StateFlow<Boolean> = _reduceAnimations.asStateFlow()

    private val powerSave = MutableStateFlow(false)
    private val powerReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            powerSave.value = isPowerSaveMode()
            refreshPowerPolicy()
        }
    }

    init {
        viewModelScope.launch {
            combine(uiVisible, _displayedPositionMs.subscriptionCount,
                playback.map { it.isPlaying }.distinctUntilChanged(),
                settings.map { it.performanceMode }.distinctUntilChanged(), powerSave
            ) { visible, consumers, playing, mode, saving ->
                PlaybackClockPolicy.refreshIntervalMs(visible && consumers > 0, playing, mode, saving)
            }.distinctUntilChanged().collectLatest { interval ->
                if (interval != null) {
                    activePositionTimers++
                    try {
                        PlaybackClockPolicy.tick(interval) {
                            _displayedPositionMs.value = repository.displayedPositionMs()
                        }
                    } finally { activePositionTimers-- }
                }
            }
        }
        // Calibrate paused seeks, track changes and newly attached screens without a timer.
        viewModelScope.launch {
            combine(uiVisible, _displayedPositionMs.subscriptionCount, playback) { visible, count, item ->
                if (!visible || count == 0) null else Triple(item.trackId, item.isPlaying,
                    if (item.isPlaying) null else item.positionMs)
            }.distinctUntilChanged().collect { anchor ->
                if (anchor != null) _displayedPositionMs.value = repository.displayedPositionMs()
            }
        }
    }

    fun setUiVisible(visible: Boolean) {
        if (visible == uiVisible.value) return
        if (visible) {
            ContextCompat.registerReceiver(controllerApplication, powerReceiver,
                IntentFilter(PowerManager.ACTION_POWER_SAVE_MODE_CHANGED), ContextCompat.RECEIVER_NOT_EXPORTED)
            powerSave.value = isPowerSaveMode()
            refreshPowerPolicy()
        } else controllerApplication.unregisterReceiver(powerReceiver)
        uiVisible.value = visible
    }

    override fun onCleared() {
        setUiVisible(false)
        super.onCleared()
    }

    fun playPause() {
        commands.playPause()
    }

    fun previous() {
        commands.previous()
    }

    fun next() {
        commands.next()
    }

    fun seekTo(positionMs: Long) {
        if (commands.seekTo(positionMs) && uiVisible.value && positionConsumers > 0) {
            _displayedPositionMs.value = positionMs.coerceAtLeast(0L)
        }
    }

    fun setVolume(value: Int): Boolean = commands.setVolume(value)

    fun reconnect(forceScan: Boolean = false) {
        commands.reconnect("user", forceScan)
    }

    fun requestFullLyrics() {
        commands.requestFullLyrics()
    }

    internal fun consumeSecondaryDisplay(lyrics: LyricsState, mode: LyricDisplayMode) {
        if (mode.showsTranslation) repository.consumeSecondaryDisplay(lyrics, "translation")
        if (mode.showsRomanization) repository.consumeSecondaryDisplay(lyrics, "romanization")
    }

    fun ensureFullLyrics() {
        commands.ensureFullLyrics()
    }

    fun retryLyrics() {
        commands.retryLyrics()
    }

    fun requestArtwork(quality: ArtworkQuality = ArtworkQuality.HQ) {
        commands.requestArtwork(quality)
    }

    fun retryArtwork() {
        commands.retryArtwork()
    }

    fun requestLyricDiagnostic() {
        commands.requestLyricDiagnostic()
    }

    fun requestSonyLogs() {
        commands.requestSonyLogs()
    }

    fun requestMediaDump() {
        commands.requestMediaDump()
    }

    fun requestPlaybackState() {
        commands.requestPlaybackState()
    }

    fun syncHistory() {
        commands.syncHistory()
    }

    fun loadMoreHistory() {
        commands.loadMoreHistory()
    }

    fun showRecentHistory() = commands.showRecentHistory()

    fun clearLocalHistory() {
        commands.clearLocalHistory()
    }

    fun clearArtworkCache() {
        commands.clearArtworkCache()
    }

    fun clearLogs(done: (Boolean) -> Unit) {
        val main = android.os.Handler(android.os.Looper.getMainLooper())
        repository.clearLogs { succeeded -> main.post { done(succeeded) } }
    }

    fun startLegacyRfcomm() {
        commands.startLegacyRfcomm()
    }

    fun stopLegacyRfcomm() {
        commands.stopLegacyRfcomm()
    }

    fun updateExperienceMode(value: AppExperienceMode) {
        repository.updateExperienceMode(value)
    }

    fun updatePerformanceMode(value: PlaybackPerformanceMode) {
        repository.updatePerformanceMode(value)
        refreshPowerPolicy(value)
    }

    fun updateAutoReconnect(value: Boolean) {
        repository.updateAutoReconnect(value)
    }

    fun updateLyricOffset(value: Long) {
        repository.updateLyricOffset(value)
        _displayedPositionMs.value = repository.displayedPositionMs()
    }

    internal fun retrySecondary(mode: String, progress: com.example.controllerapp.model.SecondaryProgress) {
        repository.retrySecondary(mode, progress)
    }

    fun updateLyricMode(value: LyricDisplayMode) {
        repository.updateLyricMode(value)
    }

    fun updateArtworkSize(value: Int) {
        repository.updateArtworkSize(value)
    }

    fun updateArtworkEnhancement(value: Boolean) {
        repository.updateArtworkEnhancement(value)
    }

    fun exportLogs(done: (java.io.File?, String?) -> Unit) {
        val main = android.os.Handler(android.os.Looper.getMainLooper())
        val accepted = repository.logStore.export { file, error ->
            main.post { done(file, error) }
        }
        if (!accepted) done(null, "日志服务繁忙或已关闭")
    }

    fun clearExportedLogs(done: (Boolean) -> Unit) {
        val main = android.os.Handler(android.os.Looper.getMainLooper())
        val accepted = repository.logStore.clearSnapshots { succeeded -> main.post { done(succeeded) } }
        if (!accepted) done(false)
    }

    suspend fun historyArtwork(artworkId: String) =
        repository.historyArtwork(artworkId)

    private fun refreshPowerPolicy(
        performanceMode: PlaybackPerformanceMode = settings.value.performanceMode
    ) {
        val animationsEnabled = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            ValueAnimator.areAnimatorsEnabled()
        } else {
            true
        }
        _reduceAnimations.value = !PlaybackClockPolicy.animationsEnabled(
            performanceMode = performanceMode,
            systemPowerSaveMode = powerSave.value,
            systemAnimationsEnabled = animationsEnabled
        )
    }

    private fun isPowerSaveMode(): Boolean =
        getApplication<Application>()
            .getSystemService(PowerManager::class.java)
            ?.isPowerSaveMode == true
}
