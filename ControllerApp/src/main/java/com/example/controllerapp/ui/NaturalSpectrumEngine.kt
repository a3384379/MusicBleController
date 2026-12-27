package com.example.controllerapp.ui

import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.sin

internal data class SpectrumFrame(
    val trackSeed: String,
    val positionMs: Long,
    val playing: Boolean,
    val lyricProgress: Float,
    val wordSignature: String
)

/**
 * Deterministic pseudo spectrum driven by playback and lyric timing.
 *
 * Sony does not expose PCM/FFT data over BLE, so this deliberately avoids pretending to be a
 * real analyser. It uses stable per-track frequency bands, attack/release smoothing and small
 * word-boundary pulses to produce natural motion without making every song share one sine wave.
 */
internal class NaturalSpectrumEngine(
    private val barCount: Int = DEFAULT_BAR_COUNT
) {
    private val levels = FloatArray(barCount) { IDLE_BASELINE }
    private val raw = FloatArray(barCount)
    private val bands = Array(barCount) { bandProfile(it.toDouble() / max(barCount - 1, 1)) }
    private val groups = DoubleArray(barCount) { floor(it.toDouble() / max(barCount - 1, 1) * 9.0) }
    private val neighborWeights = FloatArray(barCount) { i ->
        val x = i.toFloat() / max(barCount - 1, 1)
        if (abs(x - 0.28f) < 0.035f || abs(x - 0.76f) < 0.035f) 0.06f else 0.13f
    }
    private var stableSeed = 0L
    private var seedPhase = 0.0
    private val phases = DoubleArray(barCount) { unitNoise(it) * Math.PI * 2.0 }
    private var lastTrackSeed = ""
    private var lastPositionMs = Long.MIN_VALUE
    private var lastWordSignature = ""
    private var wordPulse = 0f

    fun levels(frame: SpectrumFrame): FloatArray {
        updateTrack(frame.trackSeed)
        val deltaSeconds = if (lastPositionMs == Long.MIN_VALUE) 0.05f else
            abs(frame.positionMs - lastPositionMs).coerceIn(16L, 200L) / 1_000f
        lastPositionMs = frame.positionMs
        updateWordPulse(frame.wordSignature, frame.playing, deltaSeconds)
        updateTargets(frame)
        val attack = 1f - (1f - ATTACK).pow(deltaSeconds * 60f)
        val release = 1f - (1f - RELEASE).pow(deltaSeconds * 60f)
        for (index in levels.indices) {
            val target = smoothed(index)
            if (frame.playing) {
                val adjusted = if (target > levels[index]) attack else release
                levels[index] += (target - levels[index]) * adjusted
            } else {
                levels[index] = target
            }
        }
        // A frame may still be held by Compose when the next tick arrives.
        return levels.copyOf()
    }

    private fun updateTrack(trackSeed: String) {
        if (trackSeed == lastTrackSeed) return
        lastTrackSeed = trackSeed
        stableSeed = stableHash(trackSeed)
        seedPhase = unitNoise((stableSeed and 0x7fff).toInt()) * Math.PI * 2.0
        for (i in phases.indices) {
            phases[i] = unitNoise(i + (stableSeed and 0x3ff).toInt()) * Math.PI * 2.0
        }
        levels.fill(IDLE_BASELINE)
        lastPositionMs = Long.MIN_VALUE
        lastWordSignature = ""
        wordPulse = 0f
    }

    private fun updateWordPulse(signature: String, playing: Boolean, deltaSeconds: Float) {
        if (playing && signature.isNotBlank() && lastWordSignature.isNotBlank() &&
            signature != lastWordSignature
        ) {
            wordPulse = 1f
        }
        if (signature.isNotBlank()) lastWordSignature = signature
        wordPulse = max(0f, wordPulse - deltaSeconds / WORD_PULSE_SECONDS)
    }

    private fun updateTargets(frame: SpectrumFrame) {
        val seconds = frame.positionMs.coerceAtLeast(0L) / 1_000.0
        val phase = seconds + seedPhase
        val global = if (frame.playing) 0.32 + 0.05 * sin(seconds * 1.17) else 0.08
        val motion = if (frame.playing) 1.0 else 0.12
        val progress = frame.lyricProgress.coerceIn(0f, 1f) * Math.PI * 2.0
        for (index in raw.indices) {
            val band = bands[index]
            val localPhase = phases[index]
            val group = groups[index]
            val low = sin(phase * band.lowRate + localPhase * 0.62 + group * 0.38)
            val mid = sin(
                phase * band.midRate + localPhase * 1.17 +
                    sin(phase * 0.62 + group) * 0.46
            )
            val high = sin(phase * band.highRate + localPhase * 2.30 + group * 1.15)
            val beat = ((sin(phase * band.beatRate + localPhase * 0.70) + 1.0) / 2.0)
                .pow(band.beatShape)
            val lyricAccent = if (frame.playing) {
                sin(progress + localPhase * 0.25) * 0.025
            } else {
                0.0
            }
            val energy = IDLE_BASELINE +
                global * band.weight +
                motion * low * band.lowAmount +
                motion * mid * band.midAmount +
                motion * high * band.highAmount +
                motion * beat * band.beatAmount +
                wordPulse * band.wordAmount +
                lyricAccent
            raw[index] = energy.coerceIn(0.04, 1.0).toFloat()
        }
    }

    private fun smoothed(index: Int): Float {
        if (raw.size < 3) return raw[index]
        val weight = neighborWeights[index]
        return raw[index] * (1f - weight * 2f) +
            raw[max(0, index - 1)] * weight +
            raw[min(raw.lastIndex, index + 1)] * weight
    }

    private fun bandProfile(x: Double): BandProfile = when {
        x < 0.28 -> BandProfile(
            weight = 0.90,
            lowRate = 1.45,
            lowAmount = 0.18,
            midRate = 2.25,
            midAmount = 0.12,
            highRate = 4.0,
            highAmount = 0.035,
            beatRate = 1.95,
            beatShape = 2.4,
            beatAmount = 0.16,
            wordAmount = 0.04
        )
        x < 0.76 -> BandProfile(
            weight = 0.72,
            lowRate = 1.10,
            lowAmount = 0.11,
            midRate = 3.25,
            midAmount = 0.18,
            highRate = 7.8,
            highAmount = 0.07,
            beatRate = 2.55,
            beatShape = 2.9,
            beatAmount = 0.12,
            wordAmount = 0.15
        )
        else -> BandProfile(
            weight = 0.46,
            lowRate = 0.85,
            lowAmount = 0.055,
            midRate = 3.8,
            midAmount = 0.09,
            highRate = 10.8,
            highAmount = 0.13,
            beatRate = 3.4,
            beatShape = 3.2,
            beatAmount = 0.08,
            wordAmount = 0.05
        )
    }

    private fun unitNoise(value: Int): Double {
        var x = value.toLong() xor stableSeed
        x = (x xor (x ushr 30)) * -4658895280553007687L
        x = (x xor (x ushr 27)) * -7723592293110705685L
        x = x xor (x ushr 31)
        return (x and 0x7fff_ffffL).toDouble() / 0x7fff_ffffL.toDouble()
    }

    private fun stableHash(value: String): Long {
        var hash = -3750763034362895579L
        value.forEach { char ->
            hash = hash xor char.code.toLong()
            hash *= 1099511628211L
        }
        return hash
    }

    private data class BandProfile(
        val weight: Double,
        val lowRate: Double,
        val lowAmount: Double,
        val midRate: Double,
        val midAmount: Double,
        val highRate: Double,
        val highAmount: Double,
        val beatRate: Double,
        val beatShape: Double,
        val beatAmount: Double,
        val wordAmount: Double
    )

    private companion object {
        const val DEFAULT_BAR_COUNT = 36
        const val IDLE_BASELINE = 0.09f
        const val ATTACK = 0.38f
        const val RELEASE = 0.13f
        const val WORD_PULSE_SECONDS = 0.20f
    }
}
