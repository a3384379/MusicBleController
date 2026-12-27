package com.example.controllerapp

import com.example.controllerapp.model.ArtworkQuality

/**
 * The single command surface shared by Compose, MediaSession and debug tooling.
 *
 * Connection ownership and protocol decoding remain in [ControllerRepository]; callers never
 * construct wire JSON or bypass its generation/transfer guards.
 */
class ControllerCommandGateway internal constructor(
    private val repository: ControllerRepository
) {
    fun playPause() = repository.playPause()
    fun previous() = repository.previous()
    fun next() = repository.next()
    fun seekTo(positionMs: Long) = repository.seekTo(positionMs)
    fun setVolume(value: Int) = repository.setVolume(value)
    fun requestPlaybackState() = repository.requestPlaybackState()
    fun requestVolume() = repository.requestVolume()

    fun requestFullLyrics() = repository.requestFullLyrics()
    fun ensureFullLyrics() = repository.ensureFullLyrics()
    fun retryLyrics() = repository.retryLyrics()

    fun requestLyricDiagnostic() = repository.requestLyricDiagnostic()
    fun requestArtwork(quality: ArtworkQuality = ArtworkQuality.HQ) =
        repository.requestArtwork(quality)

    fun retryArtwork() = repository.forceRefreshArtwork()
    fun clearArtworkCache() = repository.clearArtworkCache()

    fun syncHistory() = repository.syncHistory(previewFirst = true)
    fun loadMoreHistory() = repository.loadMoreHistory()
    fun showRecentHistory() = repository.showRecentHistory()
    fun clearLocalHistory() = repository.clearLocalHistory()

    fun requestSonyLogs() = repository.requestSonyLogs()
    fun requestMediaDump() = repository.requestMediaDump()
    fun reconnect(reason: String, forceScan: Boolean = false) =
        repository.requestReconnect(reason, forceScan)

    fun startLegacyRfcomm() = repository.startLegacyRfcomm()
    fun stopLegacyRfcomm() = repository.stopLegacyRfcomm()
}
