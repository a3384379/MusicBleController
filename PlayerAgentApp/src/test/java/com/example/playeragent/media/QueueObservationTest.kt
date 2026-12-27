package com.example.playeragent.media

import org.junit.Test

class QueueObservationTest {
    @Test fun disabledDiagnosticsNeverScanFiveHundredTracksOrChangePredictions() {
        val observation = QueueObservation()
        val session = Any()
        val items = List(500) { i ->
            val track = PredictiveMediaTrack("$i", "$i", "title $i", "artist", "album", 120000, "m$i")
            PredictionQueueItem(i.toLong(), "m$i", track)
        }
        val track = items[250].track
        val key = QueueObservation.Key(session, track, 1, 250)
        val resolver = PredictionSourceResolver({ 0 })
        var scans = 0
        var conversions = 0
        for (now in 0L until 60000L step 1000) {
            val compact = requireNotNull(resolver.neighbors(items, 250, track, { it.queueItemId }) {
                conversions++
                it
            })
            observation.record(key, now, 1, true, true)
            observation.diagnose(false, key, now) { items.forEach { scans++ } }
            for (direction in PredictionDirection.values()) {
                fun candidate(s: PredictionQueueSnapshot) = requireNotNull(
                    resolver.resolve(s, track, direction, PredictionSource.MEDIA_SESSION_QUEUE)
                )
                check(candidate(compact) == candidate(PredictionQueueSnapshot(250, items)))
            }
        }
        check(scans == 0 && conversions == 180 && observation.reads == 60L)
        observation.diagnose(true, key, 60000) { items.forEach { scans++ } }
        check(scans == 500)
        val ambiguous = items + items[250]
        check(resolver.neighbors(ambiguous, 250, track, { it.queueItemId }, { it }) == null)
        check(resolver.resolve(PredictionQueueSnapshot(250, ambiguous), track,
            PredictionDirection.NEXT, PredictionSource.MEDIA_SESSION_QUEUE) == null)
    }

    @Test fun samplesDoNotRefreshAgeAndEventsInvalidate() {
        val policy = QueueObservation()
        val key = QueueObservation.Key(Any(), PredictiveMediaTrack("a", "a", "title", "artist", "album"), 1, 7)
        var scans = 0
        for (now in 0L until 60_000 step 1000) {
            if (policy.shouldLog(key, now)) scans++
            if (!policy.reusable(key, now)) policy.record(key, now, 2, true, true)
        }
        check(scans == 1 && policy.reads == 30L && policy.elapsedMs == 60L)
        check(!policy.reusable(key.copy(session = Any()), 59_000))
        check(!policy.reusable(key.copy(active = -1), 59_000))
        check(!policy.reusable(key.copy(generation = 2), 59_000))
        policy.invalidate()
        check(!policy.reusable(key, 59_000))
    }
}
