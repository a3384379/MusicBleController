package com.example.playeragent.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class BleLinkProfileTest {
    @org.junit.Test fun bulkWindowsAreIndependentAndOptIn() {
        val profile = BleLinkProfile(185, true, true)
        val peer = BleLinkProfile(185)
        val h = BleLinkProfile.PayloadKind.HISTORY
        val t = BleLinkProfile.PayloadKind.SECONDARY
        repeat(120) { profile.recordSuccess(h, 1); peer.recordSuccess(h, 1) }
        check(profile.delayFor(h, 20) == 10L && peer.delayFor(h, 20) == 20L)
        check(profile.delayFor(t, 20) == 20L)
        repeat(20) { profile.recordSuccess(t, 2) }
        profile.recordFailure(h)
        check(profile.delayFor(h, 20) == 20L && profile.delayFor(t, 20) == 18L)
        repeat(10) { profile.recordSuccess(h, 130) }
        check(profile.delayFor(h, 20) == 30L)
        profile.updateMtu(247)
        check(profile.delayFor(h, 20) == 20L && profile.delayFor(t, 20) == 20L)
    }

    @Test
    fun failureAndSlowCallbackBackOffOnlyTheirPayloadKind() {
        val profile = BleLinkProfile(initialMtu = 185)
        profile.recordFailure(BleLinkProfile.PayloadKind.BINARY_LYRIC)
        assertEquals(7L, profile.binaryDelayMs)
        assertEquals(5L, profile.jsonDelayMs)
        assertEquals(15L, profile.artworkDelayMs)

        profile.recordFailure(BleLinkProfile.PayloadKind.BINARY_ARTWORK)
        assertEquals(20L, profile.artworkDelayMs)
        repeat(20) {
            profile.recordSuccess(
                BleLinkProfile.PayloadKind.BINARY_ARTWORK,
                callbackRttMs = 20
            )
        }
        assertEquals(19L, profile.artworkDelayMs)

        profile.recordSuccess(
            BleLinkProfile.PayloadKind.JSON_LYRIC,
            callbackRttMs = 180
        )
        assertEquals(10L, profile.jsonDelayMs)
        assertTrue(profile.ewmaCallbackRttMs > 20.0)
    }

    @Test
    fun fastSuccessWindowReducesDelayAndMtuChangeResetsProfile() {
        val profile = BleLinkProfile(initialMtu = 23)
        profile.recordFailure(BleLinkProfile.PayloadKind.JSON_LYRIC)
        repeat(20) {
            profile.recordSuccess(
                BleLinkProfile.PayloadKind.JSON_LYRIC,
                callbackRttMs = 20
            )
        }
        assertEquals(9L, profile.jsonDelayMs)

        profile.updateMtu(247)
        assertEquals(247, profile.mtu)
        assertEquals(5L, profile.jsonDelayMs)
        assertEquals(2L, profile.binaryDelayMs)
        assertEquals(15L, profile.artworkDelayMs)
        assertEquals(0L, profile.successCount)
        assertEquals(0L, profile.failureCount)
    }

    @Test
    fun sustainedFastArtworkCallbacksNeverRemoveControlHeadroom() {
        val profile = BleLinkProfile(initialMtu = 185)
        repeat(200) {
            profile.recordSuccess(
                BleLinkProfile.PayloadKind.BINARY_ARTWORK,
                callbackRttMs = 1
            )
        }
        assertEquals(15L, profile.artworkDelayMs)
    }
}
