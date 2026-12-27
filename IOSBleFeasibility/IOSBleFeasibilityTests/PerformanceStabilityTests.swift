import Combine
import CryptoKit
import SwiftUI
import UIKit
import XCTest
@testable import sonyMusic

final class PerformanceStabilityTests: XCTestCase {
    func testSpectrumMatchesOriginalFramesAcrossChangesInWidthSeedAndPlayback() {
        // Columns 0, 13 and 24 from the original animation. Include a
        // resize without a track change and a seed change without a resize.
        let reference: [Int: [Double]] = [
            0: [0.165109374, 0.182199723, 0.181166571],
            1: [0.261688874, 0.253766724, 0.311715185],
            250: [0.118000000, 0.114400000, 0.114400000],
            300: [0.299273456, 0.237587122, 0.217639074],
            999: [0.245201501, 0.218173981, 0.188288947],
            1000: [0.268294478, 0.210022332, 0.174638494],
            2371: [0.344793900, 0.515594174, 0.305349391],
            3504: [0.223533715, 0.209398983, 0.165801430]
        ]
        let engine = NaturalPseudoSpectrumEngine()
        let states: [DarkPlaybackVisualState] = [.playing, .paused, .loading, .stopped, .reconnecting]
        let widths: [CGFloat] = [180, 304, 440, 320]
        let tracks = ["", "first-song", "新歌", "short"]
        var snapshot: [Double] = []
        for i in 0..<4000 {
            let widthIndex = (i / 250) % widths.count
            let bars = engine.levels(
                time: 123 + Double(i) / 20, width: widths[widthIndex],
                state: states[(i / 67) % states.count], trackSeed: tracks[i / 1000],
                lyricProgress: Double(i % 73) / 72,
                wordSignature: "\(i / 40):\((i / 4) % 10)", positionMs: Int64((i % 137) * 50)
            )
            if i == 0 { snapshot = bars }
            XCTAssertEqual(bars.count, [28, 36, 44, 38][widthIndex])
            if let expected = reference[i] {
                for (index, value) in zip([0, 13, 24], expected) {
                    XCTAssertEqual(bars[index], value, accuracy: 1e-6, "frame \(i) bar \(index)")
                }
            }
        }
        let changed = engine.levels(time: 323, width: 320, state: .playing, trackSeed: "change",
                                    lyricProgress: 0.3, wordSignature: "a", positionMs: 1000)
        XCTAssertEqual(changed[0], 0.327244893, accuracy: 1e-6)
        XCTAssertEqual(changed[13], 0.413400979, accuracy: 1e-6)
        XCTAssertEqual(changed[24], 0.383950758, accuracy: 1e-6)
        XCTAssertEqual(snapshot.first ?? -1, 0.165109374, accuracy: 1e-6)
    }

    private func temporaryCache() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    @MainActor
    func testPreviewAndIncrementalBoundariesPreserveOpenSessionAndDurableCursor() async throws {
        let store = PlaybackHistoryStore.shared
        for total in [0, 1, 19, 20, 21, 199, 200, 201, 2000, 2001] {
            await clearPlaybackHistory(store)
            let manager = BLETestManager(automaticallyStartBluetooth: false)
            manager.configureResponseTests()
            defer { manager.disconnectResponseTests() }
            let committed = expectation(description: "stats after \(total)")
            var pages = 0
            var heads = 0
            var statistics = 0
            manager.commandSenderForTesting = { [weak manager] cmd, args in
                guard let id = args["requestId"] as? String else { return false }
                if cmd == "GET_PLAY_HISTORY_PAGE" {
                    heads += 1
                    XCTAssertNil(args["beforeSessionId"])
                    let rows = (0..<min(20, total)).map { ["sessionId": total - $0] }
                    DispatchQueue.main.async { [weak manager] in
                        manager?.receiveStatusForTesting(["type": "playHistoryPage", "requestId": id,
                            "items": rows, "hasMore": total > 20,
                            "nextBeforeSessionId": (rows.last?["sessionId"] as Any?) ?? NSNull()])
                    }
                } else if cmd == "GET_PLAY_HISTORY_SINCE" {
                    guard let cursor = args["afterSessionId"] as? Int64, Int(cursor) == pages * 20,
                          cursor <= Int64(total) else { XCTFail("unexpected preview cursor"); return false }
                    if total > 0 { XCTAssertEqual(manager?.playbackHistorySessions.first?.sessionId, Int64(total)) }
                    let end = min(Int(cursor) + 20, total)
                    let rows: [[String: Any]] = (Int(cursor)..<end).map { index in
                        var row: [String: Any] = ["sessionId": index + 1, "title": "committed"]
                        if index + 1 < total { row["endedAt"] = 456 }
                        return row
                    }
                    pages += 1
                    DispatchQueue.main.async { [weak manager] in
                        manager?.receiveStatusForTesting(["type": "playHistorySince", "requestId": id,
                            "items": rows, "hasMore": end < total, "lastSessionId": end])
                    }
                } else if cmd == "GET_PLAY_STATS" {
                    statistics += 1
                    committed.fulfill()
                }
                return true
            }
            manager.syncPlaybackHistory(previewFirst: true)
            await fulfillment(of: [committed], timeout: 10)
            XCTAssertEqual(heads, 1)
            XCTAssertEqual(pages, max(1, (total + 19) / 20))
            XCTAssertEqual(statistics, 1)
            let state = await loadPlaybackSyncState(store)
            XCTAssertEqual(state.lastSyncedSessionId, Int64(max(total - 1, 0)))
            let ids = manager.playbackHistorySessions.map(\.sessionId)
            XCTAssertEqual(ids.count, min(total, PlaybackHistoryStore.maxSessions))
            XCTAssertEqual(ids.count, Set(ids).count)
            if total > 0 {
                XCTAssertEqual(ids.first, Int64(total))
                XCTAssertNil(manager.playbackHistorySessions.first?.endedAt)
                XCTAssertEqual(manager.playbackHistorySessions.first?.title, "committed")
            }
        }
        await clearPlaybackHistory(store)
    }

    @MainActor
    func testHeadTimeoutOrderClearDisconnectAndLateResponses() async throws {
        let store = PlaybackHistoryStore.shared
        for scenario in ["timeout", "empty", "invalidEmpty", "order", "disconnect", "clear", "reconnect"] {
            await clearPlaybackHistory(store)
            let manager = BLETestManager(automaticallyStartBluetooth: false)
            manager.configureResponseTests()
            defer { manager.disconnectResponseTests() }
            var pages = [String]()
            var since = [String]()
            var statistics = 0
            let fallback = scenario == "timeout" ? expectation(description: "timeout fallback") : nil
            if fallback != nil { manager.responseTimeoutForTesting = 0.2 }
            manager.commandSenderForTesting = { cmd, args in
                if let id = args["requestId"] as? String {
                    if cmd == "GET_PLAY_HISTORY_PAGE" { pages.append(id) }
                    if cmd == "GET_PLAY_HISTORY_SINCE" {
                        XCTAssertEqual(args["afterSessionId"] as? Int64, 0)
                        since.append(id)
                        fallback?.fulfill()
                    }
                    if cmd == "GET_PLAY_STATS" { statistics += 1 }
                }
                return true
            }
            manager.syncPlaybackHistory(previewFirst: true)
            let first = try XCTUnwrap(pages.first)
            func page(_ id: String, _ ids: [Int], more: Bool) {
                manager.receiveStatusForTesting(["type":"playHistoryPage", "requestId":id,
                    "items": ids.map { ["sessionId": $0] }, "hasMore": more,
                    "nextBeforeSessionId": (ids.last as Any?) ?? NSNull()])
            }
            switch scenario {
            case "timeout":
                if let fallback { await fulfillment(of: [fallback], timeout: 2) }
            case "order": page(first, [1, 2], more: true)
            case "empty", "invalidEmpty": page(first, [], more: scenario == "invalidEmpty")
            case "reconnect":
                manager.disconnectResponseTests()
                manager.configureResponseTests()
                manager.syncPlaybackHistory(previewFirst: true)
                XCTAssertEqual(pages.count, 2)
                page(first, [555], more: true)
                XCTAssertTrue(manager.playbackHistorySessions.isEmpty)
                XCTAssertTrue(since.isEmpty)
                page(try XCTUnwrap(pages.last), [], more: false)
            default:
                page(first, [88], more: true)
                XCTAssertEqual(manager.playbackHistorySessions.first?.sessionId, 88)
                let pending = try XCTUnwrap(since.first)
                if scenario == "clear" { manager.clearLocalPlaybackHistory() }
                else { manager.disconnectResponseTests() }
                manager.receiveStatusForTesting(["type": "playHistorySince", "requestId": pending,
                    "items": [["sessionId": 999]], "hasMore": false, "lastSessionId": 999])
            }
            page(first, [777], more: true)
            let state = await loadPlaybackSyncState(store)
            let stored = await loadPlaybackHistorySessions(store)
            XCTAssertEqual(since.count, 1, scenario)
            XCTAssertEqual(statistics, 0, scenario)
            XCTAssertEqual(state.lastSyncedSessionId, 0, scenario)
            XCTAssertTrue(stored.isEmpty, scenario)
            XCTAssertTrue(manager.playbackHistorySessions.isEmpty, scenario)
        }
    }

    @MainActor
    func testIncrementalHistoryBoundariesAndCompletedCursor() async throws {
        let store = PlaybackHistoryStore.shared
        for total in [0, 19, 20, 199, 200, 201, 2000] {
            await clearPlaybackHistory(store)
            let manager = BLETestManager(automaticallyStartBluetooth: false)
            manager.configureResponseTests()
            defer { manager.disconnectResponseTests() }
            let finished = expectation(description: "committed history")
            var cursors = [Int]()
            manager.commandSenderForTesting = { cmd, args in
                if cmd == "GET_PLAY_STATS" { finished.fulfill() }
                guard cmd == "GET_PLAY_HISTORY_SINCE",
                      let cursor = args["afterSessionId"] as? Int64,
                      let id = args["requestId"] as? String else { return true }
                let start = Int(cursor)
                guard start == cursors.count * 20, start <= total else {
                    XCTFail("unexpected cursor")
                    return false
                }
                cursors.append(start)
                let end = min(start + 20, total)
                let rows = (start..<end).map { ["sessionId": $0 + 1, "endedAt": 456] }
                DispatchQueue.main.async { [weak manager] in
                    manager?.receiveStatusForTesting(["type": "playHistorySince", "requestId": id,
                        "items": rows, "hasMore": end < total, "lastSessionId": end])
                }
                return true
            }
            manager.syncPlaybackHistory()
            await fulfillment(of: [finished], timeout: 10)
            XCTAssertEqual(cursors.count, max(1, (total + 19) / 20))
            let checkpoint = await loadPlaybackSyncState(store)
            XCTAssertEqual(checkpoint.lastSyncedSessionId, Int64(total))
            XCTAssertEqual(manager.playbackHistorySessions.count, total)
        }
        await clearPlaybackHistory(store)
    }

    @MainActor
    func testInterruptedHistoryErrorRejectsStaleIDAndWrongType() throws {
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureResponseTests()
        defer { manager.disconnectResponseTests() }
        var id = ""
        manager.commandSenderForTesting = { cmd, args in
            if cmd == "GET_PLAY_HISTORY_SINCE" { id = args["requestId"] as? String ?? "" }
            return true
        }
        manager.syncPlaybackHistory()
        XCTAssertFalse(id.isEmpty)
        manager.sendNext()
        for (request, kind) in [("old", "playHistorySince"), (id, "playStats")] {
            manager.receiveStatusForTesting(["type": "playHistoryError", "requestId": request, "responseType": kind])
            XCTAssertTrue(manager.isPlaybackHistorySyncing)
        }
        manager.receiveStatusForTesting(["type": "playHistoryError", "requestId": id, "responseType": "playHistorySince"])
        XCTAssertFalse(manager.isPlaybackHistorySyncing)
    }

    @MainActor
    func testCompletedHistoryPagesSurviveDisconnectAndClearWinsAgainstQueuedCommit() async throws {
        let store = PlaybackHistoryStore.shared
        await clearPlaybackHistory(store)
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureResponseTests()
        defer { manager.disconnectResponseTests() }
        var request: [String: Any] = [:]
        manager.commandSenderForTesting = { _, fields in request = fields; return true }
        manager.syncPlaybackHistory()
        for page in 0..<9 {
            let id = try XCTUnwrap(request["requestId"] as? String)
            let rows = (1...20).map { ["sessionId": page * 20 + $0, "endedAt": 123] }
            manager.receiveStatusForTesting(["type": "playHistorySince", "items": rows, "requestId": id,
                "lastSessionId": (page + 1) * 20, "hasMore": true])
        }
        manager.disconnectResponseTests()
        let saved = await loadPlaybackSyncState(store)
        XCTAssertEqual(saved.lastSyncedSessionId, 180)
        manager.configureResponseTests()
        manager.syncPlaybackHistory()
        XCTAssertEqual(request["afterSessionId"] as? Int64, 180)
        let id = try XCTUnwrap(request["requestId"] as? String)
        manager.receiveStatusForTesting(["type": "playHistorySince", "items": [["sessionId": 181, "endedAt": 124]],
                                         "requestId": id, "lastSessionId": 181, "hasMore": false])
        manager.clearLocalPlaybackHistory()
        let rows = await loadPlaybackHistorySessions(store)
        let cleared = await loadPlaybackSyncState(store)
        XCTAssertTrue(rows.isEmpty)
        XCTAssertEqual(cleared.lastSyncedSessionId, 0)
        XCTAssertTrue(manager.playbackHistorySessions.isEmpty)
    }

    func testEnhancedFileCountAndEqualTimestampEviction() throws {
        let root = try temporaryCache()
        let cache = ArtworkEnhancementManager(storageRoot: root)
        for n in 0...500 {
            let url = root.appendingPathComponent(String(format: "%03d.jpg", n))
            try Data([1]).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)],
                                                   ofItemAtPath: url.path)
            if n >= 498 {
                let result = try XCTUnwrap(cache.cleanupCache(protectedCacheKey: "000"))
                XCTAssertEqual(result.files, min(500, n + 1))
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("000.jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("001.jpg").path))
    }

    func testUnreadableCheckpointPreservesReadableRowsAndRejectsCorruptHistory() async throws {
        let dir = try temporaryCache()
        let store = PlaybackHistoryStore(storageRoot: dir)
        let row = makePlaybackHistorySession(id: 51, title: "Saved")
        _ = await mergePlaybackHistory(store, sessions: [row])
        let bad = Data("invalid".utf8)
        try bad.write(to: dir.appendingPathComponent("sync_state.json"))
        let snapshot = await withCheckedContinuation { c in store.loadSnapshot { c.resume(returning: $0) } }
        XCTAssertEqual(snapshot?.0, [row])
        XCTAssertNil(snapshot?.1)
        let url = dir.appendingPathComponent("sessions.json")
        try bad.write(to: url)
        let reopened = PlaybackHistoryStore(storageRoot: dir)
        let unreadable = await withCheckedContinuation { c in reopened.loadSnapshot { c.resume(returning: $0) } }
        XCTAssertNil(unreadable)
        let failed = expectation(description: "no overwrite")
        reopened.mergeSessions([row], checkpoint: 51, onFailure: { failed.fulfill() }) { _ in XCTFail() }
        await fulfillment(of: [failed], timeout: 2)
        XCTAssertEqual(try Data(contentsOf: url), bad)
    }

    func testHistoryCheckpointFailureAllowsIdempotentRetry() async throws {
        let dir = try temporaryCache()
        let store = PlaybackHistoryStore(storageRoot: dir)
        let row = makePlaybackHistorySession(id: 42, title: "Saved")
        let url = dir.appendingPathComponent("sync_state.json")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let failed = expectation(description: "write failed")
        store.mergeSessions([row], checkpoint: 42, onFailure: { failed.fulfill() }) { _ in XCTFail() }
        await fulfillment(of: [failed], timeout: 2)
        let rows = await loadPlaybackHistorySessions(store)
        XCTAssertEqual(rows, [row])
        try FileManager.default.removeItem(at: url)
        let saved = expectation(description: "retry")
        store.mergeSessions([row], checkpoint: 42, onFailure: { XCTFail() }) { result in
            XCTAssertEqual(result, [row])
            saved.fulfill()
        }
        await fulfillment(of: [saved], timeout: 2)
        let checkpoint = await loadPlaybackSyncState(store)
        XCTAssertEqual(checkpoint.lastSyncedSessionId, 42)
    }

    func testEnhancedCacheProtectsCurrentVersionRepairsOrphansAndHonorsByteLimit() async throws {
        let dir = try temporaryCache()
        let manager = ArtworkEnhancementManager(storageRoot: dir)
        let fm = FileManager.default
        func hash(_ id: String) -> String {
            SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let old = hash("old")
        let live = hash("live")
        func pointer(_ id: String, _ key: String) throws -> URL {
            let url = dir.appendingPathComponent(hash(id) + "_latest_v1.json")
            let meta: [String: Any] = ["artworkId": id, "cacheKey": key, "sourceHash": "s",
                "algorithmVersion": "v", "targetPixelSize": 1, "sharpness": 0.2, "sourcePixelWidth": 1,
                "sourcePixelHeight": 1, "enhancedPixelWidth": 1, "enhancedPixelHeight": 1, "bytes": 1,
                "format": "jpg", "sha256": "s", "processingTimeMs": 1, "edgeSharpnessOriginal": 0,
                "edgeSharpnessEnhanced": 0, "edgeGainPercent": 0, "shouldAutoDisplay": true, "createdAt": 1]
            let data = try JSONSerialization.data(withJSONObject: meta)
            try data.write(to: url)
            try data.write(to: dir.appendingPathComponent(key + ".json"))
            return url
        }
        let orphan = try pointer("missing", hash("missing"))
        _ = try pointer("same", old)
        let latest = try pointer("same", live)
        let large = dir.appendingPathComponent(old + ".jpg")
        try Data([1]).write(to: large)
        let file = try FileHandle(forWritingTo: large)
        try file.truncate(atOffset: 300_000_000)
        try file.close()
        try Data([1]).write(to: dir.appendingPathComponent(live + ".jpg"))
        let stats = try XCTUnwrap(manager.cleanupCache(protectedCacheKey: live))
        XCTAssertEqual(stats.files, 1)
        XCTAssertEqual(stats.bytes, 1)
        XCTAssertFalse(fm.fileExists(atPath: large.path))
        manager.repairLatestPointers()
        XCTAssertFalse(fm.fileExists(atPath: orphan.path))
        XCTAssertTrue(fm.fileExists(atPath: latest.path))
        let done = expectation(description: "concurrent stats")
        done.expectedFulfillmentCount = 8
        for _ in 0..<8 {
            manager.loadCacheStats { count, bytes in
                XCTAssertEqual(count, 1)
                XCTAssertEqual(bytes, 1)
                done.fulfill()
            }
        }
        await fulfillment(of: [done], timeout: 3)
    }

    @MainActor
    func testPrimaryIOSSurfacesRenderRepresentativeStates() {
        let manager = BLETestManager()
        let preferences = PreferencesStore.shared
        let originalExperienceMode = preferences.appExperienceMode
        let originalLyricMode = preferences.lyricDisplayMode
        defer {
            preferences.appExperienceMode = originalExperienceMode
            preferences.lyricDisplayMode = originalLyricMode
        }

        preferences.appExperienceMode = .debug

        assertViewRenders(
            AnyView(ContentView()),
            named: "content-view-regular",
            width: 390,
            height: 844
        )
        assertViewRenders(
            AnyView(ContentView().environment(\.dynamicTypeSize, .accessibility3)),
            named: "content-view-accessibility-compact",
            width: 375,
            height: 667
        )

        let lyrics = [
            LyricLine(
                index: 0,
                timeMs: 0,
                durationMs: 2_000,
                text: "第一句歌词",
                translation: "First lyric line",
                romanization: "di yi ju ge ci",
                words: [
                    LyricWord(id: 0, startMs: 0, durationMs: 1_000, text: "第一句"),
                    LyricWord(id: 1, startMs: 1_000, durationMs: 1_000, text: "歌词")
                ]
            ),
            LyricLine(
                index: 1,
                timeMs: 2_000,
                durationMs: 2_000,
                text: "第二句歌词",
                translation: nil,
                romanization: nil,
                words: []
            )
        ]
        let stats = makePlaybackStatsFixture()

        let surfaces: [(String, AnyView)] = [
            ("preferences", AnyView(PreferencesView(bleManager: manager, onDismiss: {}))),
            ("debug", AnyView(DebugToolsView(bleManager: manager))),
            ("now-playing-diagnostic", AnyView(NowPlayingDiagnosticView(bleManager: manager, onDismiss: {}))),
            ("system-health", AnyView(SystemHealthOverviewView(bleManager: manager, onDismiss: {}))),
            ("lyric-diagnostic", AnyView(LyricDiagnosticView(bleManager: manager, onDismiss: {}))),
            ("history-empty", AnyView(PlaybackHistoryView(bleManager: manager))),
            ("history-stats", AnyView(PlaybackStatsView(stats: stats)))
        ]

        for (name, view) in surfaces {
            assertViewRenders(view, named: name, height: 844)
        }

        for mode in LyricDisplayMode.allCases {
            preferences.lyricDisplayMode = mode
            assertViewRenders(
                AnyView(
                    FullLyricsView(
                        title: "测试歌曲",
                        artist: "测试歌手",
                        albumArtImage: nil,
                        lyrics: lyrics,
                        lyricsIdentity: "test|2|0|2000",
                        currentIndex: 0,
                        positionMs: 750,
                        translationState: .ready,
                        romanizationState: .unavailable,
                        isPlaying: true,
                        isConnected: true,
                        onDismiss: {},
                        onPrevious: {},
                        onPlayPause: {},
                        onNext: {},
                        onSeekToLine: { _ in },
                        onShowDiagnostic: {}
                    )
                ),
                named: "full-lyrics-\(mode.rawValue)",
                height: 844
            )
        }

        assertViewRenders(
            AnyView(
                FullLyricsView(
                    title: "测试歌曲",
                    artist: "测试歌手",
                    albumArtImage: nil,
                    lyrics: [],
                    lyricsIdentity: "empty|0|-1|-1",
                    currentIndex: -1,
                    positionMs: 0,
                    translationState: .failed(reason: "测试失败"),
                    romanizationState: .loading,
                    isPlaying: false,
                    isConnected: false,
                    onDismiss: {},
                    onPrevious: {},
                    onPlayPause: {},
                    onNext: {},
                    onSeekToLine: { _ in },
                    onShowDiagnostic: {}
                )
            ),
            named: "full-lyrics-empty",
            height: 667
        )

        for isBrowsing in [false, true] {
            assertViewRenders(
                AnyView(FullLyricsBrowseFooter(isBrowsing: isBrowsing, onReturnToCurrent: {})
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)),
                named: "full-lyrics-footer-\(isBrowsing ? "browse" : "follow")",
                height: 120
            )
        }
        assertViewRenders(
            AnyView(FullLyricsBrowseFooter(isBrowsing: true, onReturnToCurrent: {})
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                .environment(\.locale, Locale(identifier: "en"))
                .environment(\.dynamicTypeSize, .accessibility3)),
            named: "full-lyrics-footer-english-accessibility",
            width: 320,
            height: 260
        )
        assertViewRenders(
            AnyView(
                VStack(alignment: .leading, spacing: 24) {
                    FullLyricsBrowseRow(timeMs: nil) {
                        Text("上一句歌词")
                            .font(.system(size: 21, weight: .medium))
                            .foregroundStyle(.white.opacity(0.42))
                    }
                    FullLyricsBrowseRow(timeMs: 83_000) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("定位的歌词长句会换行，时间始终属于这句")
                                .font(.system(size: 21, weight: .medium))
                                .foregroundStyle(.white.opacity(0.86))
                            Text("The translation belongs to the same lyric row.")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(.white.opacity(0.34))
                        }
                    }
                    FullLyricsBrowseRow(timeMs: nil) {
                        Text("下一句歌词")
                            .font(.system(size: 21, weight: .medium))
                            .foregroundStyle(.white.opacity(0.42))
                    }
                }
                .padding(.horizontal, 26)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
            ),
            named: "full-lyrics-browse-time-beside",
            height: 320
        )
        assertViewRenders(
            AnyView(FullLyricsBrowseRow(timeMs: 3_983_000) {
                Text("A long lyric wraps without moving its timestamp")
                    .font(.system(size: 21, weight: .medium))
                    .foregroundStyle(.white.opacity(0.86))
            }
                .padding(.horizontal, 26)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                .environment(\.dynamicTypeSize, .accessibility3)),
            named: "full-lyrics-browse-hour-time-compact",
            width: 320,
            height: 260
        )
    }

    @MainActor
    func testFullLyricsLongLinesAndAccessibilitySizeExpandRealScrollContent() throws {
        let preferences = PreferencesStore.shared
        let previousMode = preferences.lyricDisplayMode
        defer { preferences.lyricDisplayMode = previousMode }
        let longText = String(repeating: "Readable long lyric text ", count: 28)

        func contentHeight(text: String, secondary: String?, current: Bool,
                           size: DynamicTypeSize, width: CGFloat = 320,
                           height: CGFloat = 667) throws -> CGFloat {
            let line = LyricLine(index: 0, timeMs: 0, durationMs: 2_000, text: text,
                                 translation: secondary, romanization: secondary, words: [])
            let host = UIHostingController(rootView: FullLyricsView(
                title: "Song", artist: "Artist", albumArtImage: nil, lyrics: [line],
                lyricsIdentity: "layout-test", currentIndex: current ? 0 : -1, positionMs: 0,
                translationState: .ready, romanizationState: .ready, isPlaying: false,
                isConnected: true, onDismiss: {}, onPrevious: {}, onPlayPause: {}, onNext: {},
                onSeekToLine: { _ in }, onShowDiagnostic: {}
            ).environment(\.dynamicTypeSize, size))
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            let previousWindow = scene?.windows.first(where: \.isKeyWindow)
            let window = scene.map(UIWindow.init(windowScene:)) ?? UIWindow(frame: .zero)
            window.frame = CGRect(x: 0, y: 0, width: width, height: height)
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
                previousWindow?.makeKeyAndVisible()
            }
            host.loadViewIfNeeded()
            host.view.frame = window.bounds
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            host.view.layoutIfNeeded()
            func scrollView(in view: UIView) -> UIScrollView? {
                if let child = view.subviews.lazy.compactMap({ scrollView(in: $0) }).first {
                    return child
                }
                if let scroll = view as? UIScrollView, scroll.contentSize.height > scroll.bounds.height {
                    return scroll
                }
                return nil
            }
            let scroll = try XCTUnwrap(scrollView(in: host.view))
            XCTAssertGreaterThanOrEqual(scroll.bounds.height, 145, "The lyric viewport must remain usable")
            var ancestor = scroll.superview
            while let view = ancestor {
                if let outerScroll = view as? UIScrollView {
                    outerScroll.scrollRectToVisible(scroll.convert(scroll.bounds, to: outerScroll), animated: false)
                    host.view.layoutIfNeeded()
                    break
                }
                ancestor = view.superview
            }
            let point = scroll.convert(CGPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: window)
            let hit = try XCTUnwrap(window.hitTest(point, with: nil))
            XCTAssertTrue(hit === scroll || hit.isDescendant(of: scroll), "The lyric viewport must receive touches")
            let initialOffset = scroll.contentOffset.y
            let maximumOffset = max(-scroll.adjustedContentInset.top,
                                    scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
            let targetOffset = min(maximumOffset, initialOffset + 100)
            if targetOffset > initialOffset + 1 {
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: targetOffset), animated: false)
                XCTAssertEqual(scroll.contentOffset.y, targetOffset, accuracy: 1, "Long lyrics must actually scroll")
            }
            return scroll.contentSize.height
        }

        preferences.lyricDisplayMode = .original
        for current in [false, true] {
            let short = try contentHeight(text: "Short", secondary: nil, current: current, size: .large)
            let long = try contentHeight(text: longText, secondary: nil, current: current, size: .large)
            XCTAssertGreaterThan(long, short + 150, "Original lyrics must not stop at three lines")
        }
        let regular = try contentHeight(text: longText, secondary: nil, current: false, size: .large)
        let accessible = try contentHeight(text: longText, secondary: nil, current: false, size: .accessibility3)
        XCTAssertGreaterThan(accessible, regular, "Lyrics must grow with the system text size")

        preferences.lyricDisplayMode = .originalTranslationRomanization
        let withSecondary = try contentHeight(text: longText, secondary: longText, current: false, size: .large)
        XCTAssertGreaterThan(withSecondary, regular + 200, "Translation and romanization must retain their full height")
        for size in [DynamicTypeSize.accessibility3, .accessibility5] {
            _ = try contentHeight(text: longText, secondary: longText, current: false,
                                  size: size, width: 667, height: 375)
        }
    }

    func testPlaybackStatisticsCopyCoversBothLanguagesAndProgressStates() {
        let chinese = PlaybackStatisticsCopy.explanation(language: .simplifiedChinese)
        let english = PlaybackStatisticsCopy.explanation(language: .english)
        XCTAssertTrue(chinese.contains("30 秒") && chinese.contains("已结束") && chinese.contains("开始时间"))
        XCTAssertTrue(english.contains("30 seconds") && english.contains("ended sessions") && english.contains("started"))
        XCTAssertEqual(PlaybackStatisticsCopy.inProgress(counted: true, language: .english), "In progress · counted")
        XCTAssertEqual(PlaybackStatisticsCopy.inProgress(counted: false, language: .simplifiedChinese), "进行中 · 未计播放")
    }

    func testReadingRestoreFenceRejectsRevisionsAndReturnThenBrowse() {
        var fence = FullLyricsRestoreFence()
        let firstRevision = fence.generation
        fence.invalidate() // New document revision supersedes the pending correction.
        let secondRevision = fence.generation
        XCTAssertFalse(fence.accepts(firstRevision))
        XCTAssertTrue(fence.accepts(secondRevision))
        fence.invalidate() // Return to current, before a new browse begins.
        fence.invalidate() // New user touch starts another interaction.
        XCTAssertFalse(fence.accepts(secondRevision))
        XCTAssertTrue(fence.accepts(fence.generation))
    }

    @MainActor
    func testPlaybackStatisticsExplanationAppearanceInBothLanguages() {
        let preferences = PreferencesStore.shared
        let previousLanguage = preferences.appLanguage
        defer { preferences.appLanguage = previousLanguage }
        for language in [AppLanguage.simplifiedChinese, .english] {
            preferences.appLanguage = language
            assertViewRenders(AnyView(PlaybackStatsView(stats: makePlaybackStatsFixture())
                .environment(\.dynamicTypeSize, .accessibility3)),
                named: "playback-stats-\(language.rawValue)", width: 375, height: 812)
        }
    }

    @MainActor
    func testFullLyricsReadingAppearanceMatrix() {
        let preferences = PreferencesStore.shared
        let previousMode = preferences.lyricDisplayMode
        let previousLanguage = preferences.appLanguage
        defer {
            preferences.lyricDisplayMode = previousMode
            preferences.appLanguage = previousLanguage
        }
        preferences.lyricDisplayMode = .originalTranslationRomanization
        let text = String(repeating: "这是一句需要完整阅读的歌词 Long lyrics ", count: 8)
        let lines = (0..<4).map { index in
            LyricLine(index: index, timeMs: Int64(index * 5_000), durationMs: 5_000,
                      text: text, translation: text, romanization: text, words: [])
        }
        let whiteCover = UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10)).image { context in
            UIColor.white.setFill()
            context.cgContext.fill(CGRect(x: 0, y: 0, width: 10, height: 10))
        }
        for (name, size, color, width, height) in [
            ("light-white-cover", DynamicTypeSize.large, ColorScheme.light, CGFloat(390), CGFloat(844)),
            ("dark-white-cover", DynamicTypeSize.large, ColorScheme.dark, CGFloat(390), CGFloat(844)),
            ("accessibility-portrait", DynamicTypeSize.accessibility3, ColorScheme.light, CGFloat(375), CGFloat(812)),
            ("accessibility-landscape", DynamicTypeSize.accessibility3, ColorScheme.light, CGFloat(667), CGFloat(375)),
            ("accessibility5-landscape", DynamicTypeSize.accessibility5, ColorScheme.light, CGFloat(667), CGFloat(375))
        ] {
            let view = FullLyricsView(
                title: "Song", artist: "Artist", albumArtImage: whiteCover, lyrics: lines,
                lyricsIdentity: "appearance-matrix", currentIndex: 0, positionMs: 0,
                translationState: .ready, romanizationState: .ready, isPlaying: false,
                isConnected: true, onDismiss: {}, onPrevious: {}, onPlayPause: {}, onNext: {},
                onSeekToLine: { _ in }, onShowDiagnostic: {}
            )
            assertViewRenders(AnyView(view.environment(\.dynamicTypeSize, size)
                .environment(\.colorScheme, color)), named: "full-lyrics-matrix-\(name)",
                width: width, height: height)
        }
        for language in [AppLanguage.simplifiedChinese, .english] {
            preferences.appLanguage = language
            let view = FullLyricsView(
                title: "Song", artist: "Artist", albumArtImage: whiteCover, lyrics: lines,
                lyricsIdentity: "appearance-matrix", currentIndex: 0, positionMs: 0,
                translationState: .ready, romanizationState: .ready, isPlaying: false,
                isConnected: true, onDismiss: {}, onPrevious: {}, onPlayPause: {}, onNext: {},
                onSeekToLine: { _ in }, onShowDiagnostic: {}
            )
            assertViewRenders(AnyView(view.environment(\.dynamicTypeSize, .xxxLarge)),
                              named: "full-lyrics-matrix-xxxlarge-\(language.rawValue)", width: 320, height: 667)
        }
    }

    func testLyricDiagnosticAndMediaLoadingPresentationBranches() {
        let statuses = [
            "loaded",
            "loading",
            "waiting qqmusic cache",
            "retry_pending",
            "no_safe_candidate",
            "no_lyrics_final",
            "maintenance_busy",
            "error",
            "custom"
        ]
        let reasons = [
            "waiting qqmusic cache",
            "fuzzy index warming",
            "cooldown retry pending",
            "no safe qrc candidate",
            "metadata 演唱 mismatch",
            "maintenance busy",
            "no parsed lyric",
            "loading",
            ""
        ]
        let suggestions = [
            "open_qqmusic_lyrics",
            "retry_later",
            "refresh_current_lyric",
            "no_safe_candidate",
            "maintenance_busy",
            "loaded",
            "custom"
        ]

        for status in statuses {
            let diagnostic = LyricDiagnostic.lightweight(
                trackId: "track-\(status)",
                title: "Song",
                artist: "Artist",
                status: status,
                reason: "",
                suggestion: "custom"
            )
            XCTAssertFalse(diagnostic.statusTitle.isEmpty)
        }
        for reason in reasons {
            let diagnostic = LyricDiagnostic.lightweight(
                trackId: "track",
                title: "Song",
                artist: "Artist",
                status: "custom",
                reason: reason,
                suggestion: "custom"
            )
            XCTAssertFalse(diagnostic.humanReadableReason.isEmpty)
        }
        for suggestion in suggestions {
            let diagnostic = LyricDiagnostic.lightweight(
                trackId: "track",
                title: "Song",
                artist: "Artist",
                status: "loaded",
                reason: "loaded",
                suggestion: suggestion
            )
            XCTAssertFalse(diagnostic.suggestionText.isEmpty)
        }

        let lyricStages: [LyricLoadingStage] = [
            .idle,
            .waitingQqQrc,
            .windowReady(lineCount: 8),
            .fullLyrics(received: 2, expected: 0),
            .ready(lineCount: 42),
            .failed(reason: ""),
            .failed(reason: String(repeating: "x", count: 40))
        ]
        let artworkStages: [ArtworkLoadingStage] = [
            .idle,
            .preview(received: 0, expected: 0),
            .preview(received: 2, expected: 4),
            .previewReady,
            .hq(received: 0, expected: 0),
            .hq(received: 3, expected: 5),
            .hqReady,
            .failed(reason: ""),
            .failed(reason: String(repeating: "y", count: 40))
        ]
        XCTAssertEqual(lyricStages.filter(\.isFailure).count, 2)
        XCTAssertEqual(artworkStages.filter(\.isFailure).count, 2)
        XCTAssertTrue(lyricStages.allSatisfy { !$0.title.isEmpty })
        XCTAssertTrue(artworkStages.allSatisfy { !$0.title.isEmpty })
        XCTAssertEqual(MediaLoadingState(), MediaLoadingState(lyric: .idle, artwork: .idle))
    }

    func testSelfHealingCoversHealthyRecoveringAndDiagnosticStates() {
        let engine = SelfHealingEngine.shared
        var loaded = LyricDiagnostic.lightweight(
            trackId: "healthy",
            title: "Song",
            artist: "Artist",
            status: "loaded",
            reason: "",
            suggestion: "loaded"
        )
        loaded.lines = 12
        loaded.recoveryState = "idle"

        let healthy = engine.evaluate(
            trackId: "healthy",
            title: "Healthy",
            connection: makeConnectionSnapshot(),
            artwork: makeAlbumArtSnapshot(quality: .hq, transferState: "idle"),
            lyric: loaded,
            currentLyric: "line",
            fullLyricsLineCount: 12,
            isFullLyricsCurrent: true
        )
        XCTAssertTrue(healthy.activeReports.isEmpty)
        XCTAssertEqual(healthy.overallStatus, "状态正常")
        XCTAssertFalse(healthy.summaryText.isEmpty)

        var waiting = LyricDiagnostic.lightweight(
            trackId: "recovering",
            title: "Song",
            artist: "Artist",
            status: "waiting_qqmusic_cache",
            reason: "waiting qqmusic lyric cache",
            suggestion: "open_qqmusic_lyrics"
        )
        waiting.waitingQqMusicCache = true
        let recovering = engine.evaluate(
            trackId: "recovering",
            title: "Recovering",
            connection: makeConnectionSnapshot(
                displayState: "reconnecting",
                healthState: "stale",
                autoReconnectState: "scanning",
                ready: false,
                notifyAgeMs: 9_000
            ),
            artwork: makeAlbumArtSnapshot(
                quality: .placeholder,
                transferState: "timeout",
                failure: "chunk timeout"
            ),
            lyric: waiting,
            currentLyric: "",
            fullLyricsLineCount: 0,
            isFullLyricsCurrent: false
        )
        XCTAssertEqual(recovering.activeReports.count, 4)
        XCTAssertEqual(recovering.overallSeverity, .working)

        var noLyrics = LyricDiagnostic.lightweight(
            trackId: "diagnostic",
            title: "Song",
            artist: "Artist",
            status: "no_safe_candidate",
            reason: "no safe qrc candidate",
            suggestion: "no_safe_candidate"
        )
        noLyrics.recoveryState = "idle"
        let diagnostic = engine.evaluate(
            trackId: "diagnostic",
            title: "Diagnostic",
            connection: makeConnectionSnapshot(
                displayState: "disconnected",
                healthState: "disconnected",
                autoReconnectState: "idle",
                ready: false
            ),
            artwork: makeAlbumArtSnapshot(
                quality: .placeholder,
                transferState: "failed",
                failure: "source unavailable"
            ),
            lyric: noLyrics,
            currentLyric: "",
            fullLyricsLineCount: 0,
            isFullLyricsCurrent: false
        )
        XCTAssertEqual(diagnostic.overallSeverity, .warning)
        XCTAssertTrue(diagnostic.summaryText.contains("歌词"))

        var loading = noLyrics
        loading.status = "loading"
        loading.recoveryState = "retrying"
        let probing = engine.evaluate(
            trackId: "probing",
            title: "Probing",
            connection: makeConnectionSnapshot(
                healthState: "suspect",
                autoReconnectState: "idle",
                ready: true,
                notifyAgeMs: 4_000
            ),
            artwork: makeAlbumArtSnapshot(
                quality: .preview,
                transferState: "receiving"
            ),
            lyric: loading,
            currentLyric: "",
            fullLyricsLineCount: 0,
            isFullLyricsCurrent: false
        )
        XCTAssertTrue(probing.activeReports.count >= 3)

        var metrics = RecoveryMetrics()
        for stage in [RecoveryStage.detect, .recover, .verify, .success, .fail, .diagnostics, .idle] {
            metrics.record(stage: stage)
        }
        XCTAssertEqual(metrics.detectCount, 1)
        XCTAssertEqual(metrics.recoverCount, 1)
        XCTAssertEqual(metrics.verifyCount, 1)
        XCTAssertEqual(metrics.successCount, 1)
        XCTAssertEqual(metrics.failCount, 1)
        XCTAssertEqual(metrics.diagnosticsCount, 1)
        XCTAssertEqual(RecoveryDomain.allCases.map(\.title).count, 4)
    }

    func testNowPlayingAndSystemHealthSnapshotsCoverOperationalBranches() {
        var loaded = LyricDiagnostic.lightweight(
            trackId: "track",
            title: "Song",
            artist: "Artist",
            status: "loaded",
            reason: "",
            suggestion: "loaded"
        )
        loaded.lines = 20
        loaded.recoveryState = "idle"

        let healthyHealing = SelfHealingEngine.shared.evaluate(
            trackId: "snapshot-healthy",
            title: "Healthy",
            connection: makeConnectionSnapshot(),
            artwork: makeAlbumArtSnapshot(quality: .hq, transferState: "idle"),
            lyric: loaded,
            currentLyric: "line",
            fullLyricsLineCount: 20,
            isFullLyricsCurrent: true
        )
        let healthy = makeNowPlayingSnapshot(
            lyric: loaded,
            connection: makeConnectionSnapshot(),
            artworkQuality: "hq",
            transferState: "idle",
            hqUnavailableReason: "-",
            selfHealing: healthyHealing
        )
        XCTAssertEqual(healthy.recentIssues, ["状态正常"])
        XCTAssertTrue(healthy.canRequestHqArtwork)
        XCTAssertTrue(healthy.canForceReconnect)
        XCTAssertTrue(healthy.quickSnapshotText.contains("trackId=track"))
        XCTAssertTrue(healthy.diagnosticText.contains("Now Playing Diagnostics"))
        XCTAssertEqual(NowPlayingDiagnosticSnapshot.formatDuration(0), "00:00")
        XCTAssertEqual(NowPlayingDiagnosticSnapshot.formatDuration(125_000), "02:05")
        XCTAssertEqual(NowPlayingDiagnosticSnapshot.optionalDate(nil), "-")

        let healthySystem = SystemHealthSnapshot(nowPlaying: healthy)
        XCTAssertEqual(healthySystem.overallStatus, "系统正常")
        XCTAssertEqual(healthySystem.recommendation, "当前状态正常。")
        XCTAssertTrue(healthySystem.copyText.contains("系统健康总览"))

        var waiting = loaded
        waiting.status = "waiting_qqmusic_cache"
        waiting.waitingQqMusicCache = true
        waiting.suggestion = "open_qqmusic_lyrics"
        waiting.recoveryState = "recovering"
        let recoveringConnection = makeConnectionSnapshot(
            displayState: "reconnecting",
            healthState: "stale",
            autoReconnectState: "connecting",
            ready: false,
            notifyAgeMs: 12_000
        )
        let recoveringHealing = SelfHealingEngine.shared.evaluate(
            trackId: "snapshot-recovering",
            title: "Recovering",
            connection: recoveringConnection,
            artwork: makeAlbumArtSnapshot(
                quality: .placeholder,
                transferState: "timeout",
                failure: "timeout"
            ),
            lyric: waiting,
            currentLyric: "",
            fullLyricsLineCount: 0,
            isFullLyricsCurrent: false
        )
        let recovering = makeNowPlayingSnapshot(
            lyric: waiting,
            connection: recoveringConnection,
            artworkQuality: "placeholder",
            transferState: "timeout",
            transferFailure: "timeout",
            hqUnavailableReason: "too large",
            selfHealing: recoveringHealing
        )
        XCTAssertFalse(recovering.recentIssues.isEmpty)
        XCTAssertFalse(recovering.canRequestHqArtwork)
        XCTAssertTrue(recovering.canForceReconnect)
        let recoveringSystem = SystemHealthSnapshot(nowPlaying: recovering)
        XCTAssertEqual(recoveringSystem.recommendation, "先恢复 Sony 连接。")
        XCTAssertEqual(recoveringSystem.overallLevel, .warning)

        var maintenance = waiting
        maintenance.status = "maintenance_busy"
        maintenance.maintenanceBusy = true
        maintenance.waitingQqMusicCache = false
        let preview = makeNowPlayingSnapshot(
            lyric: maintenance,
            connection: makeConnectionSnapshot(healthState: "suspect", notifyAgeMs: 6_000),
            artworkQuality: "preview",
            transferState: "idle",
            hqUnavailableReason: "source unavailable",
            selfHealing: recoveringHealing
        )
        XCTAssertTrue(preview.recentIssues.contains { $0.contains("封面") })
        let previewSystem = SystemHealthSnapshot(nowPlaying: preview)
        XCTAssertFalse(previewSystem.recommendation.isEmpty)

        for level in [SystemHealthLevel.ok, .working, .warning, .critical, .unknown] {
            XCTAssertFalse(level.badgeTitle.isEmpty)
        }
    }

    func testFullLyricsCacheStoreSaveLoadRemoveAndPrune() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FullLyricsCacheStore(
            directoryURL: directory,
            maximumEntryCount: 2,
            maximumDiskBytes: 64 * 1024
        )
        let now = Date()
        for index in 1...3 {
            store.save(makeFullLyricsCacheEntry(trackId: "track-\(index)", savedAt: now))
        }
        store.save(makeFullLyricsCacheEntry(trackId: "", savedAt: now))

        _ = await loadLyricsCache(
            store,
            trackId: "drain",
            title: "Song",
            artist: "Artist",
            now: now
        )
        let files = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "json" }
        XCTAssertLessThanOrEqual(files.count, 2)

        let diskStore = FullLyricsCacheStore(directoryURL: directory)
        let loaded = await loadLyricsCache(
            diskStore,
            trackId: "track-3",
            title: " song ",
            artist: "ARTIST",
            now: now
        )
        XCTAssertEqual(loaded?.trackId, "track-3")
        let emptyTrack = await loadLyricsCache(
            diskStore,
            trackId: "",
            title: "Song",
            artist: "Artist",
            now: now
        )
        XCTAssertNil(emptyTrack)
        diskStore.remove(trackId: "")
        diskStore.remove(trackId: "track-3")
        _ = await loadLyricsCache(
            diskStore,
            trackId: "drain-2",
            title: "Song",
            artist: "Artist",
            now: now
        )
        let removed = await loadLyricsCache(
            FullLyricsCacheStore(directoryURL: directory),
            trackId: "track-3",
            title: "Song",
            artist: "Artist",
            now: now
        )
        XCTAssertNil(removed)
    }

    @MainActor
    func testLyricsMemoryHitBypassesStalledDiskAndObsoleteReadCannotUndoSaveOrRemove() async throws {
        let dir = try temporaryCache()
        let before = Date().addingTimeInterval(-10)
        let seed = FullLyricsCacheStore(directoryURL: dir)
        seed.save(makeFullLyricsCacheEntry(trackId: "replace", savedAt: before))
        seed.save(makeFullLyricsCacheEntry(trackId: "delete", savedAt: before))
        _ = await loadLyricsCache(seed, trackId: "drain", title: "Song", artist: "Artist", now: Date())
        let store = FullLyricsCacheStore(directoryURL: dir)
        let release = DispatchSemaphore(value: 0)
        let started = expectation(description: "disk stalled")
        store.onDiskQueueForTesting {
            started.fulfill()
            _ = release.wait(timeout: .now() + 5)
        }
        await fulfillment(of: [started], timeout: 2)
        let replacement = makeFullLyricsCacheEntry(trackId: "replace", savedAt: Date())
        let overlapped = expectation(description: "overlapped reads")
        overlapped.expectedFulfillmentCount = 2
        store.load(trackId: "replace", title: "Song", artist: "Artist") { value in
            XCTAssertEqual(value, replacement)
            overlapped.fulfill()
        }
        store.load(trackId: "delete", title: "Song", artist: "Artist") { value in
            XCTAssertNil(value)
            overlapped.fulfill()
        }
        store.remove(trackId: "delete")
        store.save(preparing: {
            XCTAssertFalse(Thread.isMainThread)
            return FullLyricsCacheStore.Record(checking: replacement)
        })
        let memoryHit = expectation(description: "memory hit independent of disk")
        store.load(trackId: "replace", title: "Song", artist: "Artist") { value in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(value, replacement)
            memoryHit.fulfill()
        }
        await fulfillment(of: [memoryHit], timeout: 1)
        release.signal()
        await fulfillment(of: [overlapped], timeout: 2)
        let removed = await loadLyricsCache(store, trackId: "delete", title: "Song", artist: "Artist", now: Date())
        XCTAssertNil(removed)
        let persisted = await loadLyricsCache(FullLyricsCacheStore(directoryURL: dir), trackId: "replace",
                                               title: "Song", artist: "Artist", now: Date())
        XCTAssertEqual(persisted?.savedAt, replacement.savedAt)
    }

    @MainActor
    func testColdAndHotLyricsRecordsValidateDiskPayloadOnceAndRetainNoFalseDescriptor() async throws {
        let dir = try temporaryCache()
        let source = makeFullLyricsCacheEntry(trackId: "cache", savedAt: Date())
        let descriptor = FullLyricsCacheValidationDescriptor(fingerprint: String(repeating: "1a", count: 12),
            schemaVersion: 1, lineCount: 1, translationLineCount: 1, romanizationLineCount: 1)
        let writer = FullLyricsCacheStore(directoryURL: dir)
        let snapshot = FullLyricsCacheStore.Record(trackId: "cache", title: source.title, artist: source.artist,
            album: source.album, lines: source.lines, savedAt: source.savedAt, candidate: descriptor)
        writer.save(snapshot.entry)
        _ = await loadLyricsCache(writer, trackId: "drain", title: "Song", artist: "Artist", now: Date())
        func read(_ store: FullLyricsCacheStore) async -> FullLyricsCacheStore.Record? {
            await withCheckedContinuation { callback in
                store.loadRecord(trackId: "cache", title: "Song", artist: "Artist") {
                    callback.resume(returning: $0)
                }
            }
        }
        let reader = FullLyricsCacheStore(directoryURL: dir)
        let first = await read(reader)
        let next = await read(reader)
        XCTAssertTrue(first === next)
        XCTAssertEqual(first?.descriptor, descriptor)
        XCTAssertEqual(first?.entry.validationDescriptor, descriptor)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: dir,
            includingPropertiesForKeys: nil).first { $0.pathExtension == "json" })
        let encoded = try String(contentsOf: file, encoding: .utf8)
        let corrupted = encoded.replacingOccurrences(of: "\"line\"", with: "\"replacement\"")
        XCTAssertNotEqual(encoded, corrupted)
        try corrupted.write(to: file, atomically: true, encoding: .utf8)
        let damaged = await read(FullLyricsCacheStore(directoryURL: dir))
        XCTAssertNil(damaged?.descriptor)
    }

    func testFullLyricsCacheEstimatedCostForEmptyAndOriginalOnlyLyrics() {
        let empty = makeFullLyricsCacheEntry(lines: [])
        XCTAssertEqual(FullLyricsCacheStore.estimatedCost(empty), 0)

        let originalOnly = makeFullLyricsCacheEntry(
            lines: [
                .init(
                    index: 0,
                    timeMs: 0,
                    durationMs: 1_000,
                    text: "plain text",
                    translation: nil,
                    romanization: nil,
                    words: []
                )
            ]
        )
        XCTAssertEqual(
            FullLyricsCacheStore.estimatedCost(originalOnly),
            "plain text".utf8.count
        )
    }

    func testFullLyricsCacheEstimatedCostIncludesWordAndSecondaryText() {
        let entry = makeFullLyricsCacheEntry(
            lines: [
                .init(
                    index: 0,
                    timeMs: 120,
                    durationMs: 2_500,
                    text: "原文",
                    translation: "translation",
                    romanization: "yuan wen",
                    words: [
                        .init(id: 0, startMs: 120, durationMs: 800, text: "原"),
                        .init(id: 1, startMs: 920, durationMs: 1_700, text: "文")
                    ]
                )
            ]
        )
        let expected: Int = "原文".utf8.count +
            "translation".utf8.count +
            "yuan wen".utf8.count +
            "原".utf8.count + 32 +
            "文".utf8.count + 32
        XCTAssertEqual(FullLyricsCacheStore.estimatedCost(entry), expected)
    }

    func testFullLyricsCacheEstimatedCostUsesUTF8ForLongUnicodeAndEmoji() {
        let unicode = String(repeating: "音乐🎵é", count: 512)
        let entry = makeFullLyricsCacheEntry(
            lines: [
                .init(
                    index: 0,
                    timeMs: 0,
                    durationMs: 1_000,
                    text: unicode,
                    translation: "🌍",
                    romanization: "🎧",
                    words: [
                        .init(id: 0, startMs: 0, durationMs: 1_000, text: "👩‍🎤")
                    ]
                )
            ]
        )
        let expected: Int = unicode.utf8.count + "🌍".utf8.count +
            "🎧".utf8.count + "👩‍🎤".utf8.count + 32
        XCTAssertEqual(FullLyricsCacheStore.estimatedCost(entry), expected)
    }

    func testFullLyricsCacheEstimatedCostPreservesLegacyRuleForLargeLyrics() {
        let lines: [FullLyricsCacheEntry.Line] = (0..<1_500).map { index in
            .init(
                index: index,
                timeMs: Int64(index * 1_000),
                durationMs: 1_000,
                text: "line-\(index)-歌词",
                translation: index.isMultiple(of: 2) ? "translation-\(index)" : nil,
                romanization: index.isMultiple(of: 3) ? "romanization-\(index)" : nil,
                words: [
                    .init(
                        id: index,
                        startMs: Int64(index * 1_000),
                        durationMs: 1_000,
                        text: "word-\(index)"
                    )
                ]
            )
        }
        var legacyExpected: Int = 0
        for line in lines {
            legacyExpected += line.text.utf8.count
            legacyExpected += line.translation?.utf8.count ?? 0
            legacyExpected += line.romanization?.utf8.count ?? 0
            for word in line.words {
                legacyExpected += word.text.utf8.count + 32
            }
        }
        XCTAssertEqual(
            FullLyricsCacheStore.estimatedCost(makeFullLyricsCacheEntry(lines: lines)),
            legacyExpected
        )
    }

    @MainActor
    func testLiveActivityArtworkThumbnailPipelineCompletes() async {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 100)).image { context in
            UIColor.systemPurple.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 100))
        }
        let result = await withCheckedContinuation { continuation in
            LiveActivityArtworkStore.shared.writeThumbnail(
                image: image,
                key: "coverage-artwork",
                revision: 1
            ) { result in
                continuation.resume(returning: result)
            }
        }
        XCTAssertFalse(result.messages.isEmpty)
        XCTAssertTrue(result.messages.first?.contains("LiveArtwork") == true)
        LiveActivityArtworkStore.shared.removeAll()
    }

    @MainActor
    func testColdHistoryWaitsForCursorAndSavesInterruptedPages() async throws {
        let store = PlaybackHistoryStore.shared
        await clearPlaybackHistory(store)
        let rows = (1...2000).map { makePlaybackHistorySession(id: Int64($0), title: "Old") }
        _ = await mergePlaybackHistory(store, sessions: rows)
        store.saveSyncState(PlaybackHistorySyncState(lastSyncedSessionId: 2000))
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureResponseTests()
        defer { manager.disconnectResponseTests() }
        var pages: [[String: Any]] = []
        let started = expectation(description: "first request after hydration")
        manager.commandSenderForTesting = { cmd, args in
            if cmd == "GET_PLAY_HISTORY_SINCE" {
                pages.append(args)
                if pages.count == 1 { started.fulfill() }
            }
            return true
        }
        manager.loadCachedPlaybackHistory()
        manager.loadCachedPlaybackHistory()
        manager.syncPlaybackHistory()
        XCTAssertTrue(pages.isEmpty)
        await fulfillment(of: [started], timeout: 5)
        for first in stride(from: 2001, through: 2161, by: 20) {
            let request = try XCTUnwrap(pages.last)
            XCTAssertEqual(request["afterSessionId"] as? Int64, Int64(first - 1))
            let id = try XCTUnwrap(request["requestId"] as? String)
            let items: [[String: Any]] = (first..<(first + 20)).map { number in
                if number == 2180 { return ["sessionId": number] }
                return ["sessionId": number, "endedAt": 1234]
            }
            manager.receiveStatusForTesting(["type": "playHistorySince", "requestId": id,
                "items": items, "hasMore": true, "lastSessionId": first + 19])
        }
        XCTAssertEqual(pages.count, 10)
        XCTAssertEqual(pages.last?["afterSessionId"] as? Int64, 2180)
        manager.disconnectResponseTests()
        let saved = await loadPlaybackHistorySessions(store)
        let checkpoint = await loadPlaybackSyncState(store)
        XCTAssertEqual(saved.first?.sessionId, 2180)
        XCTAssertEqual(checkpoint.lastSyncedSessionId, 2179)
        manager.configureResponseTests()
        manager.syncPlaybackHistory()
        XCTAssertEqual(pages.last?["afterSessionId"] as? Int64, 2179)
        await clearPlaybackHistory(store)
    }

    @MainActor
    func testHistoryBrowsingBeyondRecentCache() async throws {
        let store = PlaybackHistoryStore.shared
        await clearPlaybackHistory(store)
        let rows = (11...2010).map { makePlaybackHistorySession(id: Int64($0), title: "Row") }
        _ = await mergePlaybackHistory(store, sessions: rows)
        store.saveSyncState(PlaybackHistorySyncState(lastSyncedSessionId: 2010))
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureResponseTests()
        defer { manager.disconnectResponseTests() }
        manager.loadCachedPlaybackHistory()
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            manager.playbackHistorySessions.count == 2000
        }, object: nil)
        await fulfillment(of: [loaded], timeout: 3)
        var requests: [[String: Any]] = []
        manager.commandSenderForTesting = { _, payload in requests.append(payload); return true }
        manager.loadMorePlaybackHistory()
        XCTAssertEqual(requests.last?["beforeSessionId"] as? Int64, 11)
        let requestID = try XCTUnwrap(requests.last?["requestId"] as? String)
        manager.receiveStatusForTesting(["type": "playHistoryPage", "requestId": requestID,
            "items": [["sessionId": 10]], "hasMore": true, "nextBeforeSessionId": 10])
        XCTAssertEqual(manager.playbackHistorySessions.last?.sessionId, 10)
        XCTAssertEqual(manager.playbackHistorySessions.count, 2000)
        manager.loadMorePlaybackHistory()
        XCTAssertEqual(requests.last?["beforeSessionId"] as? Int64, 10)
        let cached = await loadPlaybackHistorySessions(store)
        XCTAssertEqual(cached.first?.sessionId, 2010)
        XCTAssertEqual(cached.last?.sessionId, 11)
        let olderID = try XCTUnwrap(requests.last?["requestId"] as? String)
        manager.receiveStatusForTesting(["type": "playHistoryPage", "requestId": olderID,
            "items": [["sessionId": 9]], "hasMore": true, "nextBeforeSessionId": 9])
        let committed = expectation(description: "recent sync while reading an older page")
        manager.commandSenderForTesting = { command, payload in
            requests.append(payload)
            if command == "GET_PLAY_STATS" { committed.fulfill() }
            return true
        }
        manager.syncPlaybackHistory(previewFirst: true)
        XCTAssertEqual(requests.last?["afterSessionId"] as? Int64, 2010)
        let syncID = try XCTUnwrap(requests.last?["requestId"] as? String)
        manager.receiveStatusForTesting(["type": "playHistorySince", "requestId": syncID,
            "items": [["sessionId": 2011, "endedAt": 456]], "hasMore": false, "lastSessionId": 2011])
        await fulfillment(of: [committed], timeout: 3)
        XCTAssertEqual(manager.playbackHistorySessions.last?.sessionId, 9)
        let updated = await loadPlaybackHistorySessions(store)
        XCTAssertEqual(updated.first?.sessionId, 2011)
        XCTAssertEqual(updated.last?.sessionId, 12)
        let state = await loadPlaybackSyncState(store)
        XCTAssertEqual(state.lastSyncedSessionId, 2011)
        await clearPlaybackHistory(store)
    }

    func testEnhancementCancellationDuringWork() async {
        let manager = ArtworkEnhancementManager.shared
        let id = UUID().uuidString
        let finished = expectation(description: "cancelled during enhancement")
        let request = ArtworkEnhancementRequest(artworkId: id, sourceData: Data(),
            sourcePixelWidth: 240, sourcePixelHeight: 240, targetPixelSize: 560,
            sharpness: 0.3, screenScale: 2)
        manager.enhance(request: request, logger: { message in
            if message.contains("request id=") { manager.cancel(artworkId: id) }
        }, completion: { result in
            if case .failure(ArtworkEnhancementManager.EnhancementError.cancelled) = result {
                finished.fulfill()
            } else { XCTFail("Stale enhancement continued") }
        })
        await fulfillment(of: [finished], timeout: 5)
    }

    func testPlaybackHistoryStoreRoundTripAndDeduplication() async {
        let store = PlaybackHistoryStore.shared
        await clearPlaybackHistory(store)
        defer { Task { await self.clearPlaybackHistory(store) } }

        let first = makePlaybackHistorySession(id: 1, title: "First")
        let newer = makePlaybackHistorySession(id: 2, title: "Newer")
        let replacement = makePlaybackHistorySession(id: 1, title: "First Updated")
        let merged = await mergePlaybackHistory(store, sessions: [first, newer, replacement])
        XCTAssertEqual(merged.map(\.sessionId), [2, 1])
        XCTAssertEqual(merged.last?.title, "First Updated")

        let loadedSessions = await loadPlaybackHistorySessions(store)
        XCTAssertEqual(loadedSessions, merged)

        let syncState = PlaybackHistorySyncState(lastSyncedSessionId: 2)
        store.saveSyncState(syncState)
        let stats = makePlaybackStatsFixture()["WEEK"]!
        store.saveStats(stats)
        _ = await mergePlaybackHistory(store, sessions: [])
        let loadedSyncState = await loadPlaybackSyncState(store)
        let loadedStats = await loadPlaybackStats(store)
        XCTAssertEqual(loadedSyncState, syncState)
        XCTAssertEqual(loadedStats["WEEK"], stats)

        await clearPlaybackHistory(store)
        let clearedSessions = await loadPlaybackHistorySessions(store)
        let clearedSyncState = await loadPlaybackSyncState(store)
        XCTAssertTrue(clearedSessions.isEmpty)
        XCTAssertEqual(clearedSyncState.lastSyncedSessionId, 0)
    }

    func testArtworkImageCacheMemoryDiskDecodeAndMemoryWarning() async throws {
        let cache = ArtworkImageCache.shared
        cache.removeAllDecodedImages()
        let source = UIGraphicsImageRenderer(size: CGSize(width: 320, height: 180)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
        }
        let data = try XCTUnwrap(source.jpegData(compressionQuality: 0.85))
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("coverage-artwork-\(UUID().uuidString).jpg")
        try data.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let diskImage = await cache.load(
            artworkId: "disk",
            quality: "hq",
            fileURL: fileURL,
            maximumPixelSize: 128
        )
        XCTAssertNotNil(diskImage)
        XCTAssertNotNil(
            cache.memoryImage(
                artworkId: "disk",
                quality: "hq",
                maximumPixelSize: 128
            )
        )

        let decoded = await withCheckedContinuation { continuation in
            cache.decode(
                data: data,
                artworkId: "decoded",
                quality: "preview",
                maximumPixelSize: 96
            ) { image in
                continuation.resume(returning: image)
            }
        }
        XCTAssertNotNil(decoded)
        cache.store(
            source,
            artworkId: "manual",
            quality: "preview",
            maximumPixelSize: 64
        )
        let memoryHit = await cache.load(
            artworkId: "manual",
            quality: "preview",
            fileURL: fileURL,
            maximumPixelSize: 64
        )
        XCTAssertNotNil(memoryHit)
        NotificationCenter.default.post(
            name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil
        )
        XCTAssertNil(
            cache.memoryImage(
                artworkId: "manual",
                quality: "preview",
                maximumPixelSize: 64
            )
        )
        XCTAssertNil(ArtworkImageCache.downsampledImage(data: data, maximumPixelSize: 0))

        let ioCompleted = expectation(description: "artwork I/O queue")
        cache.performIO { ioCompleted.fulfill() }
        await fulfillment(of: [ioCompleted], timeout: 1)
    }

    func testLastNowPlayingSnapshotStoreSaveLoadAndClear() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fileURL = directory.appendingPathComponent("snapshot.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LastNowPlayingSnapshotStore(fileURL: fileURL)
        let now = Date()
        let snapshot = LastNowPlayingSnapshot(
            version: LastNowPlayingSnapshot.version,
            trackId: "track-store",
            title: "Stored Song",
            artist: "Artist",
            album: "Album",
            wasPlaying: true,
            positionMs: 12_000,
            durationMs: 180_000,
            lyricLines: [
                .init(
                    index: 0,
                    timeMs: 0,
                    durationMs: 2_000,
                    text: "line",
                    translation: "translation",
                    romanization: "romanization",
                    words: [
                        .init(id: 0, startMs: 0, durationMs: 2_000, text: "line")
                    ]
                )
            ],
            albumArtId: "artwork-store",
            savedAt: now
        )
        store.save(snapshot)
        // The debounce starts on the store's utility queue. Wait for the atomic
        // write in this test's empty directory before reading the snapshot once.
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !FileManager.default.fileExists(atPath: fileURL.path) {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                return XCTFail("Snapshot was never persisted")
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let loaded = await loadLastNowPlaying(store, now: now)
        XCTAssertEqual(loaded, snapshot)

        store.save(
            LastNowPlayingSnapshot(
                version: LastNowPlayingSnapshot.version,
                trackId: "",
                title: "",
                artist: "",
                album: "",
                wasPlaying: false,
                positionMs: 0,
                durationMs: 0,
                lyricLines: [],
                albumArtId: "",
                savedAt: now
            )
        )
        store.clear()
        let cleared = await loadLastNowPlaying(store, now: now)
        XCTAssertNil(cleared)
    }

    func testAppLogStoreWritesReadsTimelineAndClears() async {
        let store = AppLogStore.shared
        await clearAppLogs(store)
        store.append("coverage regular message")
        store.append("[Coverage] categorized message")
        store.appendTimeline("timeline coverage message")

        let text = await readRecentAppLogs(store)
        XCTAssertTrue(text.contains("[App] coverage regular message"))
        XCTAssertTrue(text.contains("[Coverage] categorized message"))
        XCTAssertTrue(store.currentLogFileExists())
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.timelineLogURL.path))

        await clearTimelineLogs(store)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.timelineLogURL.path))
        await clearAppLogs(store)
        XCTAssertFalse(store.currentLogFileExists())
        let clearedText = await readRecentAppLogs(store)
        XCTAssertTrue(clearedText.isEmpty)
    }

    func testAppLanguageDefaultsToSimplifiedChinese() {
        XCTAssertEqual(AppLanguage.defaultLanguage, .simplifiedChinese)
        XCTAssertEqual(AppLanguage.simplifiedChinese.locale.identifier, "zh-Hans")
        XCTAssertEqual(AppLanguage.english.locale.identifier, "en")
    }

    func testLyricSecondaryRetryPolicySeparatesUnavailableAndTransientFailures() {
        XCTAssertEqual(
            LyricSecondaryRetryPolicy.action(
                explicitlyUnavailable: true,
                retryCount: 0
            ),
            .markUnavailable
        )
        XCTAssertEqual(
            LyricSecondaryRetryPolicy.action(
                explicitlyUnavailable: false,
                retryCount: 0
            ),
            .retry
        )
        XCTAssertEqual(
            LyricSecondaryRetryPolicy.action(
                explicitlyUnavailable: false,
                retryCount: 1
            ),
            .markFailed
        )
    }

    func testSystemReconnectPolicyDoesNotRaceCoreBluetoothReconnect() {
        XCTAssertFalse(
            SystemReconnectPolicy.shouldScheduleManualReconnect(
                autoReconnectEnabled: true,
                systemIsReconnecting: true
            )
        )
        XCTAssertTrue(
            SystemReconnectPolicy.shouldScheduleManualReconnect(
                autoReconnectEnabled: true,
                systemIsReconnecting: false
            )
        )
        XCTAssertFalse(
            SystemReconnectPolicy.shouldScheduleManualReconnect(
                autoReconnectEnabled: false,
                systemIsReconnecting: false
            )
        )
    }

    @MainActor
    func testWordEventsPublishCoherentPositionsAndKeepCountersOutOfGlobalRefresh() {
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureLyricsForTesting(entry: makeFullLyricsCacheEntry(trackId: "song", savedAt: Date()))
        defer { manager.disconnectResponseTests() }
        manager.receiveStatusForTesting(["type": "playbackState", "playing": false,
                                        "duration": 120_000, "position": 0])
        func word(_ seq: Int, track: String = "song") {
            manager.receiveStatusForTesting(["type": "currentWord", "trackId": track,
                "generation": 7, "seq": seq, "line": 0, "word": seq, "position": seq * 50])
        }
        var live = [BLELyricsViewState]()
        var positions = [BLEPlaybackViewState]()
        let lyricSubscription = manager.lyricsStateModel.$value.dropFirst().sink { live.append($0) }
        let positionSubscription = manager.playbackStateModel.$value.dropFirst().sink { positions.append($0) }
        defer { lyricSubscription.cancel(); positionSubscription.cancel() }
        word(1)
        XCTAssertEqual(live.count, 1)
        XCTAssertEqual(live.first?.currentWordLineIndex, 0)
        XCTAssertEqual(live.first?.currentWordIndex, 1)
        XCTAssertEqual(live.first?.lyric, "line")
        var global = 0
        let subscription = manager.objectWillChange.sink { global += 1 }
        defer { subscription.cancel() }
        for seq in 2...40 { word(seq) }
        XCTAssertEqual(manager.currentWordPushCount, 40)
        XCTAssertEqual(live.count, 40)
        XCTAssertEqual(positions.count, 40)
        XCTAssertEqual(positions.map(\.positionMs), (1...40).map { Int64($0 * 50) })
        XCTAssertTrue(positions.allSatisfy {
            $0.positionMs == $0.displayPositionMs && $0.positionMs == $0.seekPositionMs
        })
        XCTAssertEqual(manager.playbackStore.timeline.displayPositionMs, 2_000)
        XCTAssertEqual(manager.lyricsStore.live.currentWordIndex, 40)
        XCTAssertEqual(global, 0)
        word(40)
        word(41, track: "old")
        XCTAssertEqual(manager.currentWordDropCount, 2)
        XCTAssertEqual(live.count, 40)
        XCTAssertEqual(positions.count, 40)

        manager.beginSeeking()
        manager.updateSeekPosition(30_000)
        word(42)
        XCTAssertEqual(manager.playbackStore.timeline.seekPositionMs, 30_000)
        XCTAssertEqual(manager.lyricsStore.live.currentWordIndex, 42)
        manager.finishSeeking()
        XCTAssertFalse(manager.playbackStore.timeline.isSeeking)
        XCTAssertEqual(manager.playbackStore.timeline.displayPositionMs, 30_000)
    }

    @MainActor
    func testStatusBurstMaintainsSequenceAndNotifyGapWithoutRebuildingUI() {
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureResponseTests()
        defer { manager.disconnectResponseTests() }
        manager.receiveStatusForTesting(["type": "clientCapabilitiesAck", "protocolVersion": 3,
                                         "sid": "session", "f2": 0, "f3": 1])
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        manager.markStatusForTesting(type: "link", at: first)
        manager.markStatusForTesting(type: "link", at: first.addingTimeInterval(2))
        var changes = 0
        let subscription = manager.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }
        for seq in 1...362 {
            manager.markStatusForTesting(type: "lyricSecondaryPart",
                at: first.addingTimeInterval(2 + Double(seq) * 0.01))
            manager.receiveStatusForTesting(["type": "link", "sid": "session", "es": seq])
        }
        XCTAssertEqual(manager.lastServerEventSequence, 362)
        XCTAssertEqual(manager.connectionHealthMaxNotifyGapMs, 2_000)
        XCTAssertEqual(changes, 0)
        manager.markStatusForTesting(type: "link", at: first.addingTimeInterval(9))
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(Double(manager.connectionHealthMaxNotifyGapMs), 3380, accuracy: 1)
    }

    func testHighVolumeLogsSkipPayloadAndKeepInvalidJSONDiagnostics() {
        let data = Data("payload".utf8)
        for type in ["lyricSecondaryPart", "currentWord", "link", "albumArtChunk",
                     "trackInfoChunk", "historyPayloadChunk", "fullLyricsChunk"] {
            XCTAssertNil(BLETestManager.statusLogText(data, type: type))
        }
        XCTAssertEqual(BLETestManager.statusLogText(data, type: "commandError"), "payload")
        XCTAssertEqual(BLETestManager.statusLogText(data, type: nil), "payload")
        XCTAssertNil(BLETestManager.statusLogText(Data([0xff]), type: nil))
    }

    func testKaraokeCachedProgressMatchesLegacyUnicodeFallbackAndTiming() {
        let cache = KaraokeHighlightCache()
        var seed: UInt64 = 751
        func next(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 32) % UInt64(n))
        }
        let pieces = ["", "a", " ", "再", "再", "e\u{301}", "🚲", "👩🏽‍🚀", "🎵", "!", "unmatched", "\n"]
        for sample in 0..<240 {
            let tokens = (0..<next(15)).map { _ in pieces[next(pieces.count)] }
            let text = sample % 3 == 0 ? "再 再 再 👩🏽‍🚀" : tokens.joined(separator: sample % 2 == 0 ? "" : " ")
            let words = tokens.enumerated().map { index, token in
                LyricWord(id: index, startMs: Int64(index * 120 + next(220) - 80),
                          durationMs: Int64(next(210) - 20),
                          text: next(4) == 0 ? pieces[next(pieces.count)] : token)
            }
            for position: Int64? in [nil, -100, 0, 110, 250, 410, 610, 940, 1600, 5000] {
                let lookAhead = Int64(next(200) - 30)
                let fallback = Double(next(140) - 20) / 100
                let reference = BaselineKaraokeResolver.resolve(text: text, words: words, positionMs: position,
                    fallbackProgress: fallback, lookAheadMs: lookAhead)
                XCTAssertEqual(KaraokeHighlightResolver.resolve(text: text, words: words, positionMs: position,
                    fallbackProgress: fallback, lookAheadMs: lookAhead), reference)
                XCTAssertEqual(cache.progress(text: text, words: words, positionMs: position,
                    fallbackProgress: fallback, lookAheadMs: lookAhead), reference.normalizedProgress)
            }
        }
        let overflow = [LyricWord(id: 0, startMs: .min, durationMs: 1, text: "再")]
        XCTAssertEqual(cache.progress(text: "再", words: overflow, positionMs: .max,
                                      fallbackProgress: 0, lookAheadMs: 500), 1)
        XCTAssertEqual(cache.progress(text: "再", words: [], positionMs: nil, fallbackProgress: .nan), 0)
    }

    func testPairedKaraokeProgressCPU() {
        let lines = (0..<100).map { index -> (String, [LyricWord]) in
            let tokens = ["逐", "字", "亮", "起", " ", "lyrics", " 👩🏽‍🚀", "短", "句", "再", "再", String(index)]
            let words = tokens.enumerated().map { word, token in
                LyricWord(id: word, startMs: Int64(word * 300), durationMs: 270, text: token)
            }
            return (tokens.joined(), words)
        }
        func run(cached: Bool) -> (UInt64, Double) {
            let start = DispatchTime.now().uptimeNanoseconds
            let cache = KaraokeHighlightCache()
            var checksum = 0.0
            for (text, words) in lines {
                for tick in 0..<40 {
                    let position = Int64(tick * 90)
                    checksum += cached
                        ? cache.progress(text: text, words: words, positionMs: position,
                                         fallbackProgress: 0, lookAheadMs: 90)
                        : BaselineKaraokeResolver.resolve(text: text, words: words, positionMs: position,
                            fallbackProgress: 0, lookAheadMs: 90).normalizedProgress
                }
            }
            return (DispatchTime.now().uptimeNanoseconds - start, checksum)
        }
        for round in -3..<30 {
            let first = run(cached: round.isMultiple(of: 2))
            let second = run(cached: !round.isMultiple(of: 2))
            let (baseline, cached) = round.isMultiple(of: 2) ? (second, first) : (first, second)
            XCTAssertEqual(baseline.1, cached.1)
            if round >= 0 {
                print(#"BENCH_KARAOKE {"round":\#(round),"ticks":4000,"beforeNs":\#(baseline.0),"afterNs":\#(cached.0),"checksum":\#(cached.1)}"#)
            }
        }
    }

    func testKaraokeHighlightUsesWordDurationWithinWord() {
        let words = [
            LyricWord(id: 0, startMs: 1_000, durationMs: 500, text: "Hello"),
            LyricWord(id: 1, startMs: 2_000, durationMs: 500, text: "world")
        ]
        let firstHalf = KaraokeHighlightResolver.resolve(
            text: "Hello world",
            words: words,
            positionMs: 1_250,
            fallbackProgress: 0
        )
        XCTAssertEqual(firstHalf.highlightedCharacterCount, 2)
        XCTAssertEqual(firstHalf.highlightedText, "He")
        XCTAssertEqual(firstHalf.highlightedCharacterProgress, 2.5, accuracy: 0.001)
        XCTAssertEqual(firstHalf.normalizedProgress, 2.5 / 11.0, accuracy: 0.001)

        let betweenWords = KaraokeHighlightResolver.resolve(
            text: "Hello world",
            words: words,
            positionMs: 1_750,
            fallbackProgress: 0
        )
        XCTAssertEqual(betweenWords.highlightedText, "Hello")

        let secondHalf = KaraokeHighlightResolver.resolve(
            text: "Hello world",
            words: words,
            positionMs: 2_250,
            fallbackProgress: 0
        )
        XCTAssertEqual(secondHalf.highlightedText, "Hello wo")

        let chineseHalf = KaraokeHighlightResolver.resolve(
            text: "你",
            words: [LyricWord(id: 0, startMs: 1_000, durationMs: 500, text: "你")],
            positionMs: 1_250,
            fallbackProgress: 0
        )
        XCTAssertEqual(chineseHalf.highlightedCharacterCount, 0)
        XCTAssertEqual(chineseHalf.highlightedCharacterProgress, 0.5, accuracy: 0.001)
        XCTAssertEqual(chineseHalf.normalizedProgress, 0.5, accuracy: 0.001)

        let projected = KaraokeHighlightResolver.resolve(
            text: "你好",
            words: [
                LyricWord(id: 0, startMs: 1_000, durationMs: 500, text: "你"),
                LyricWord(id: 1, startMs: 1_500, durationMs: 500, text: "好")
            ],
            positionMs: 1_250,
            fallbackProgress: 0,
            lookAheadMs: 250
        )
        XCTAssertEqual(projected.highlightedCharacterProgress, 1, accuracy: 0.001)
    }

    func testKaraokeProgressAnimationPolicySnapsCorrectionsAndReduceMotion() {
        XCTAssertEqual(
            KaraokeProgressAnimationPolicy.duration(
                for: .automatic,
                isLowPowerModeEnabled: false
            ),
            0.25,
            accuracy: 0.001
        )
        XCTAssertTrue(
            KaraokeProgressAnimationPolicy.shouldAnimate(
                from: 0.2,
                to: 0.3,
                isPlaying: true,
                reduceMotion: false
            )
        )
        XCTAssertFalse(
            KaraokeProgressAnimationPolicy.shouldAnimate(
                from: 0.6,
                to: 0.2,
                isPlaying: true,
                reduceMotion: false
            )
        )
        XCTAssertFalse(
            KaraokeProgressAnimationPolicy.shouldAnimate(
                from: 0.2,
                to: 0.3,
                isPlaying: true,
                reduceMotion: true
            )
        )
        XCTAssertFalse(
            KaraokeProgressAnimationPolicy.shouldAnimate(
                from: 0.2,
                to: 0.7,
                isPlaying: true,
                reduceMotion: false
            )
        )
    }

    func testFullLyricsCacheRejectsExpiredMismatchedAndCorruptEntries() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("entry.json")
        let now = Date()
        let entry = FullLyricsCacheEntry(
            version: FullLyricsCacheEntry.version,
            trackId: "track-1",
            title: "Song",
            artist: "Artist",
            album: "Album",
            lines: [
                FullLyricsCacheEntry.Line(
                    index: 0,
                    timeMs: 0,
                    durationMs: 1_000,
                    text: "line",
                    translation: "翻译",
                    romanization: nil,
                    words: [
                        FullLyricsCacheEntry.Word(
                            id: 0,
                            startMs: 0,
                            durationMs: 1_000,
                            text: "line"
                        )
                    ]
                )
            ],
            savedAt: now
        )
        try JSONEncoder().encode(entry).write(to: fileURL, options: .atomic)
        XCTAssertTrue(entry.matches(title: " song ", artist: "ARTIST"))
        XCTAssertFalse(entry.matches(title: "Other Song", artist: "Artist"))
        XCTAssertEqual(
            FullLyricsCacheStore.readEntry(
                fileURL: fileURL,
                expectedTrackId: "track-1",
                now: now
            )?.lines.first?.translation,
            "翻译"
        )
        XCTAssertNil(
            FullLyricsCacheStore.readEntry(
                fileURL: fileURL,
                expectedTrackId: "track-2",
                now: now
            )
        )
        XCTAssertNil(
            FullLyricsCacheStore.readEntry(
                fileURL: fileURL,
                expectedTrackId: "track-1",
                now: now.addingTimeInterval(FullLyricsCacheEntry.maximumAge + 1)
            )
        )

        try Data([0x00, 0x01, 0x02]).write(to: fileURL, options: .atomic)
        XCTAssertNil(
            FullLyricsCacheStore.readEntry(
                fileURL: fileURL,
                expectedTrackId: "track-1",
                now: now
            )
        )
    }

    func testFullLyricsCacheValidationRequiresExactContentAndGeneration() {
        let lines = [
            FullLyricsCacheEntry.Line(
                index: 0,
                timeMs: 0,
                durationMs: 1_000,
                text: "line",
                translation: "translation",
                romanization: nil,
                words: []
            )
        ]
        let fingerprint = FullLyricsCacheValidationDescriptor.contentFingerprint(
            title: "Song",
            artist: "Artist",
            lines: lines
        )
        XCTAssertEqual(fingerprint, "3e1c8ce388901c3763a5b1c3")
        let descriptor = FullLyricsCacheValidationDescriptor(
            // The remote QRC descriptor may cover word timing omitted from the
            // compact iOS cache, so it is intentionally independent here.
            fingerprint: "ab" + String(repeating: "01", count: 11),
            schemaVersion: 1,
            lineCount: 1,
            translationLineCount: 1,
            romanizationLineCount: 0
        )
        let entry = FullLyricsCacheEntry(
            version: FullLyricsCacheEntry.version,
            trackId: "track-1",
            title: "Song",
            artist: "Artist",
            album: "Album",
            lines: lines,
            savedAt: Date(),
            fingerprint: descriptor.fingerprint,
            localContentFingerprint: fingerprint,
            schemaVersion: descriptor.schemaVersion,
            expectedLineCount: descriptor.lineCount,
            expectedTranslationLineCount: descriptor.translationLineCount,
            expectedRomanizationLineCount: descriptor.romanizationLineCount
        )
        XCTAssertNotEqual(descriptor.fingerprint, fingerprint)
        XCTAssertEqual(entry.validationDescriptor, descriptor)
        XCTAssertEqual(descriptor.requestFields["n"] as? Int, 1)

        let tamperedEntry = FullLyricsCacheEntry(
            version: FullLyricsCacheEntry.version,
            trackId: "track-1",
            title: "Song",
            artist: "Artist",
            album: "Album",
            lines: lines.map {
                .init(
                    index: $0.index,
                    timeMs: $0.timeMs,
                    durationMs: $0.durationMs,
                    text: "tampered",
                    translation: $0.translation,
                    romanization: $0.romanization,
                    words: $0.words
                )
            },
            savedAt: Date(),
            fingerprint: descriptor.fingerprint,
            localContentFingerprint: fingerprint,
            schemaVersion: descriptor.schemaVersion,
            expectedLineCount: descriptor.lineCount,
            expectedTranslationLineCount: descriptor.translationLineCount,
            expectedRomanizationLineCount: descriptor.romanizationLineCount
        )
        XCTAssertNil(tamperedEntry.validationDescriptor)

        let payload: [String: Any] = [
            "id": "track-1",
            "g": 7,
            "fp": descriptor.fingerprint,
            "sv": 1,
            "n": 1,
            "tc": 1,
            "rc": 0
        ]
        XCTAssertEqual(
            FullLyricsCacheValidationDescriptor(
                object: payload,
                trackId: "track-1",
                currentTrackId: "track-1",
                generation: 7,
                currentGeneration: 7
            ),
            descriptor
        )
        XCTAssertNil(
            FullLyricsCacheValidationDescriptor(
                object: payload,
                trackId: "track-1",
                currentTrackId: "track-1",
                generation: 7,
                currentGeneration: 8
            )
        )

        let incompleteEntry = FullLyricsCacheEntry(
            version: FullLyricsCacheEntry.version,
            trackId: "track-1",
            title: "Song",
            artist: "Artist",
            album: "Album",
            lines: lines.map {
                .init(
                    index: $0.index,
                    timeMs: $0.timeMs,
                    durationMs: $0.durationMs,
                    text: $0.text,
                    translation: nil,
                    romanization: nil,
                    words: $0.words
                )
            },
            savedAt: Date(),
            fingerprint: descriptor.fingerprint,
            localContentFingerprint: fingerprint,
            schemaVersion: descriptor.schemaVersion,
            expectedLineCount: descriptor.lineCount,
            expectedTranslationLineCount: descriptor.translationLineCount,
            expectedRomanizationLineCount: descriptor.romanizationLineCount
        )
        XCTAssertNil(incompleteEntry.validationDescriptor)

        var compactRequest: [String: Any] = [
            "cmd": "GET_FULL_LYRICS",
            "seq": 9,
            "id": "0123456789abcdef01234567",
            "p": 123_456,
            "w": true,
            "f": "z"
        ]
        descriptor.requestFields.forEach { compactRequest[$0.key] = $0.value }
        let encodedRequest = try? JSONSerialization.data(withJSONObject: compactRequest)
        XCTAssertNotNil(encodedRequest)
        XCTAssertLessThanOrEqual(encodedRequest?.count ?? .max, 182)
    }

    func testWriteTimeoutDoesNotAdvanceQueueAndSuspendsInBackground() {
        XCTAssertEqual(
            CommandWriteTimeoutPolicy.action(
                appIsActive: false,
                transportReady: true,
                linkRecentlyActive: true,
                timeoutCountAfterIncrement: 1,
                reconnectThreshold: 2
            ),
            .suspendUntilForeground
        )
        XCTAssertEqual(
            CommandWriteTimeoutPolicy.action(
                appIsActive: true,
                transportReady: true,
                linkRecentlyActive: true,
                timeoutCountAfterIncrement: 1,
                reconnectThreshold: 2
            ),
            .extendWithoutAdvancingQueue
        )
        XCTAssertEqual(
            CommandWriteTimeoutPolicy.action(
                appIsActive: true,
                transportReady: true,
                linkRecentlyActive: true,
                timeoutCountAfterIncrement: 2,
                reconnectThreshold: 2
            ),
            .reconnectPreservingPresentation
        )
        XCTAssertEqual(
            CommandWriteTimeoutPolicy.action(
                appIsActive: true,
                transportReady: true,
                linkRecentlyActive: false,
                timeoutCountAfterIncrement: 2,
                reconnectThreshold: 2
            ),
            .reconnect
        )
        XCTAssertEqual(
            CommandWriteTimeoutPolicy.action(
                appIsActive: true,
                transportReady: false,
                linkRecentlyActive: false,
                timeoutCountAfterIncrement: 1,
                reconnectThreshold: 2
            ),
            .reconnect
        )
    }

    func testControlWriteSupersedesOnlyUnprotectedPlaybackRefreshes() {
        XCTAssertTrue(
            CommandWriteQueuePolicy.shouldDropPending(
                existingCommand: "GET_PLAYBACK_STATE",
                existingIsProtected: false,
                incomingCommand: "NEXT",
                incomingIsControl: true
            )
        )
        XCTAssertTrue(
            CommandWriteQueuePolicy.shouldDropPending(
                existingCommand: "GET_PLAYBACK_STATE",
                existingIsProtected: false,
                incomingCommand: "GET_PLAYBACK_STATE",
                incomingIsControl: false
            )
        )
        XCTAssertFalse(
            CommandWriteQueuePolicy.shouldDropPending(
                existingCommand: "GET_PLAYBACK_STATE",
                existingIsProtected: true,
                incomingCommand: "PREVIOUS",
                incomingIsControl: true
            )
        )
        XCTAssertFalse(
            CommandWriteQueuePolicy.shouldDropPending(
                existingCommand: "GET_FULL_LYRICS",
                existingIsProtected: false,
                incomingCommand: "NEXT",
                incomingIsControl: true
            )
        )
    }

    func testTrackSkipFallbackWaitsForAuthoritativeIdentityWindow() {
        XCTAssertEqual(CommandRefreshPolicy.fallbackDelay(for: "NEXT"), 1.0)
        XCTAssertEqual(CommandRefreshPolicy.fallbackDelay(for: "PREVIOUS"), 1.0)
        XCTAssertEqual(CommandRefreshPolicy.fallbackDelay(for: "PLAY_PAUSE"), 0.5)
        XCTAssertEqual(CommandRefreshPolicy.fallbackDelay(for: "SEEK_TO"), 0.5)
    }

    func testClockSyncProbeDefersOnlyForActiveLargeMediaReception() {
        XCTAssertTrue(
            ClockSyncProbeMediaPolicy.shouldDefer(
                isFullLyricsReceiving: true,
                artworkTransferState: "idle"
            )
        )
        XCTAssertTrue(
            ClockSyncProbeMediaPolicy.shouldDefer(
                isFullLyricsReceiving: false,
                artworkTransferState: "receiving"
            )
        )
        XCTAssertTrue(
            ClockSyncProbeMediaPolicy.shouldDefer(
                isFullLyricsReceiving: false,
                artworkTransferState: "DECODING"
            )
        )
        for state in ["idle", "failed", "timeout"] {
            XCTAssertFalse(
                ClockSyncProbeMediaPolicy.shouldDefer(
                    isFullLyricsReceiving: false,
                    artworkTransferState: state
                )
            )
        }
    }

    func testCurrentWordOrderingFenceRejectsDuplicatesAndSmallRegression() {
        var fence = CurrentWordOrderingFence()
        XCTAssertTrue(fence.shouldAccept(generation: 7, sequence: 1, positionMs: 1_000))
        XCTAssertFalse(fence.shouldAccept(generation: 7, sequence: 1, positionMs: 1_050))
        XCTAssertFalse(fence.shouldAccept(generation: 7, sequence: 2, positionMs: 900))
        XCTAssertTrue(fence.shouldAccept(generation: 7, sequence: 3, positionMs: 1_700))
        XCTAssertTrue(fence.shouldAccept(generation: 7, sequence: 4, positionMs: 100))
        XCTAssertEqual(fence.sequence, 4)
        XCTAssertEqual(fence.positionMs, 100)

        fence.reset()
        XCTAssertTrue(fence.shouldAccept(generation: 1, sequence: 1, positionMs: 20))
    }

    func testMonotonicClockSyncAndAutomaticPlaybackCompensation() {
        var synchronizer = MonotonicClockSynchronizer()
        XCTAssertEqual(
            synchronizer.record(
                clientSendElapsedMs: 1_000,
                serverReceiveElapsedMs: 920,
                serverSendElapsedMs: 922,
                clientReceiveElapsedMs: 1_042
            )?.isConfident,
            false
        )
        _ = synchronizer.record(
            clientSendElapsedMs: 2_000,
            serverReceiveElapsedMs: 1_922,
            serverSendElapsedMs: 1_924,
            clientReceiveElapsedMs: 2_046
        )
        let snapshot = synchronizer.record(
            clientSendElapsedMs: 3_000,
            serverReceiveElapsedMs: 2_919,
            serverSendElapsedMs: 2_921,
            clientReceiveElapsedMs: 3_041
        )
        XCTAssertEqual(snapshot?.isConfident, true)
        XCTAssertEqual(snapshot?.bestRoundTripMs, 39)
        XCTAssertEqual(Int64(snapshot?.localMinusServerMs.rounded() ?? 0), 100)

        XCTAssertEqual(
            RemotePlaybackAnchorPolicy.resolve(
                remotePositionMs: 10_000,
                serverSampleElapsedMs: 4_000,
                localReceiveElapsedMs: 4_220,
                playbackSpeed: 1.0,
                isPlaying: true,
                durationMs: 60_000,
                synchronizer: synchronizer
            ),
            .resolved(positionMs: 10_120, transportAgeMs: 120)
        )
        XCTAssertEqual(
            RemotePlaybackAnchorPolicy.resolve(
                remotePositionMs: 10_000,
                measuredTransportAgeMs: 2_000,
                playbackSpeed: 1.0,
                isPlaying: true,
                durationMs: 60_000
            ),
            .stale(transportAgeMs: 2_000)
        )
        XCTAssertEqual(
            RemotePlaybackAnchorPolicy.resolve(
                remotePositionMs: 10_000,
                measuredTransportAgeMs: 200,
                playbackSpeed: 1.0,
                isPlaying: false,
                durationMs: 60_000
            ),
            .resolved(positionMs: 10_000, transportAgeMs: 200)
        )
        XCTAssertEqual(
            RemotePlaybackAnchorPolicy.smoothedPosition(
                currentPositionMs: 10_000,
                targetPositionMs: 10_200
            ),
            10_100
        )
    }

    func testAutomaticLyricSyncMigratesOnlyLegacyDefaultOffset() {
        XCTAssertEqual(
            PreferencesStore.migratedLegacyLyricOffset(
                storedOffset: 600,
                migrationCompleted: false
            ),
            0
        )
        XCTAssertEqual(
            PreferencesStore.migratedLegacyLyricOffset(
                storedOffset: 300,
                migrationCompleted: false
            ),
            300
        )
        XCTAssertEqual(
            PreferencesStore.migratedLegacyLyricOffset(
                storedOffset: 600,
                migrationCompleted: true
            ),
            600
        )
    }

    func testVolumeReleaseRequiresWriteSuccessAndMatchingEchoInEitherOrder() {
        for earlyEcho in [true, false] {
            var volume = VolumeInteraction()
            volume.receive(current: 3, maximum: 15, nowMs: 0)
            volume.begin()
            XCTAssertTrue(volume.drag(6.1, nowMs: 10))
            XCTAssertFalse(volume.drag(6.3, nowMs: 11))
            XCTAssertEqual(volume.next(nowMs: 11, busy: false), .send(.init(value: 6, final: false, createdMs: 10)))
            volume.started(seq: 1, value: 6, nowMs: 11)
            if earlyEcho { volume.receive(current: 6, maximum: 15, nowMs: 12) }
            volume.finish(nowMs: 15)
            XCTAssertEqual(volume.next(nowMs: 15, busy: false), .none)
            volume.completed(seq: 99, success: true)
            XCTAssertEqual(volume.inFlight, 1)
            volume.completed(seq: 1, success: true)
            if !earlyEcho {
                XCTAssertEqual(volume.next(nowMs: 20, busy: false), .wait(111))
                volume.receive(current: 6, maximum: 15, nowMs: 22)
            }
            XCTAssertEqual(volume.next(nowMs: 200, busy: false), .none)
            XCTAssertNil(volume.pending)
            XCTAssertEqual(volume.view.current, 6)
        }
    }

    func testVolumeReleaseRetriesRejectedOrUnconfirmedPreviewAndExpiresStaleFeedback() {
        for success in [true, false] {
            var volume = VolumeInteraction()
            volume.receive(current: 4, maximum: 15, nowMs: 0)
            volume.drag(7, nowMs: 10)
            _ = volume.next(nowMs: 10, busy: false)
            volume.started(seq: 1, value: 7, nowMs: 10)
            volume.completed(seq: 1, success: success)
            volume.finish(nowMs: 16)
            if success { XCTAssertEqual(volume.next(nowMs: 16, busy: false), .wait(114)) }
            let sentAt: Int64 = success ? 130 : 16
            XCTAssertEqual(volume.next(nowMs: sentAt, busy: false), .send(.init(value: 7, final: true, createdMs: 16)))
            volume.started(seq: 2, value: 7, nowMs: sentAt)
            volume.receive(current: 3, maximum: 15, nowMs: 150)
            volume.receive(current: 5, maximum: 15, nowMs: 240)
            volume.expireHold(nowMs: 665)
            XCTAssertEqual(volume.view.current, 7)
            volume.expireHold(nowMs: 666)
            XCTAssertEqual(volume.view.current, 5)
            XCTAssertNil(volume.holdUntilMs)
        }
    }

    func testVolumeOnlyLatestTargetSurvivesBusyQueueAndRangeChangesEndDrag() {
        var volume = VolumeInteraction()
        volume.receive(current: 5, maximum: 30, nowMs: 0)
        XCTAssertFalse(volume.drag(.nan, nowMs: 0))
        for value in 6...28 {
            volume.drag(Double(value), nowMs: Int64(value))
            XCTAssertEqual(volume.next(nowMs: Int64(value), busy: true), .none)
        }
        volume.finish(nowMs: 35)
        XCTAssertEqual(volume.next(nowMs: 40, busy: false), .send(.init(value: 28, final: true, createdMs: 35)))
        volume.drag(9, nowMs: 45)
        XCTAssertEqual(volume.next(nowMs: 1_046, busy: false), .none)
        volume.receive(current: 12, maximum: 10, nowMs: 1_047)
        XCTAssertFalse(volume.view.isSeeking)
        XCTAssertEqual(volume.view.current, 10)
        volume.finish(nowMs: 1_048)
        XCTAssertEqual(volume.next(nowMs: 1_050, busy: false), .none)
    }

    func testVolumeCancellationRetainsTheInFlightWriteAndOnlyDropsTheNewPreview() {
        var volume = VolumeInteraction()
        volume.receive(current: 3, maximum: 15, nowMs: 0)
        volume.begin()
        XCTAssertTrue(volume.drag(6, nowMs: 1))
        XCTAssertEqual(volume.next(nowMs: 1, busy: false), .send(.init(value: 6, final: false, createdMs: 1)))
        volume.started(seq: 7, value: 6, nowMs: 1)
        XCTAssertTrue(volume.drag(11, nowMs: 2))
        volume.receive(current: 6, maximum: 15, nowMs: 3)
        volume.cancel()
        volume.finish(nowMs: 4)
        XCTAssertFalse(volume.view.isSeeking)
        XCTAssertEqual(volume.inFlight, 7)
        XCTAssertNil(volume.pending)
        XCTAssertEqual(volume.view.seekValue, 6)
        volume.completed(seq: 7, success: true)
        XCTAssertEqual(volume.next(nowMs: 132, busy: false), .none)
        volume.begin()
        XCTAssertTrue(volume.drag(10, nowMs: 133))
        volume.finish(nowMs: 134)
        let pending = volume.pending
        volume.begin()
        volume.cancel()
        XCTAssertEqual(volume.pending, pending, "Cancelling a touch with no change must preserve the previous release")
        XCTAssertEqual(volume.view.current, 10)
        volume.expireHold(nowMs: 785)
        XCTAssertEqual(volume.view.current, 6)
    }

    @MainActor
    func testInterruptedSeekAndVolumeReturnToDeviceValuesWithoutFinalCommands() async throws {
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureResponseTests()
        defer { manager.disconnectResponseTests() }
        var writes: [String] = []
        manager.commandSenderForTesting = { command, _ in
            if command == "SEEK_TO" || command == "SET_VOLUME" { writes.append(command) }
            return true
        }
        manager.receiveStatusForTesting(["type": "playbackState", "playing": false,
                                         "duration": 60_000, "position": 1_000])
        manager.receiveStatusForTesting(["type": "volumeState", "current": 3, "max": 15])
        manager.beginSeeking()
        manager.updateSeekPosition(30_000)
        manager.updateSeekPosition(.nan)
        XCTAssertEqual(manager.seekPositionMs, 30_000)
        manager.beginVolumeSeeking()
        manager.updateVolumeSeekValue(7)
        manager.updateVolumeSeekValue(12)
        manager.cancelVolumeSeeking()
        XCTAssertTrue(manager.isSeeking)
        manager.finishVolumeSeeking()
        manager.cancelSeeking()
        manager.finishSeeking()
        XCTAssertFalse(manager.isSeeking)
        XCTAssertFalse(manager.isVolumeSeeking)
        XCTAssertEqual(manager.displayPositionMs, 1_000)
        XCTAssertEqual(manager.seekPositionMs, 1_000)
        XCTAssertEqual(manager.volumeSeekValue, 3)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(writes, ["SET_VOLUME"], "Only the already issued preview may survive interruption")
        manager.receiveStatusForTesting(["type": "volumeState", "current": 7, "max": 15])
        XCTAssertEqual(manager.volumeSeekValue, 7)
    }

    @MainActor
    func testVolumeCommandsCoalesceAndOldCallbacksCannotBlockReconnect() async throws {
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureResponseTests()
        defer { manager.disconnectResponseTests() }
        var values: [Int] = []
        var gets = 0
        manager.commandSenderForTesting = { command, payload in
            if command == "SET_VOLUME" { values.append(payload["volume"] as? Int ?? -1) }
            if command == "GET_VOLUME" { gets += 1 }
            return true
        }
        func remote(_ value: Int) {
            manager.receiveStatusForTesting(["type": "volumeState", "current": value, "max": 15])
        }
        remote(4)
        manager.beginVolumeSeeking()
        manager.updateVolumeSeekValue(6)
        remote(6)
        manager.finishVolumeSeeking()
        manager.finishVolumeSeeking()
        XCTAssertEqual(values, [6])
        manager.beginVolumeSeeking()
        manager.updateVolumeSeekValue(8)
        manager.updateVolumeSeekValue(10)
        manager.updateVolumeSeekValue(11)
        manager.finishVolumeSeeking()
        remote(6)
        XCTAssertEqual(manager.playbackStore.volume.current, 11)
        XCTAssertEqual(values, [6, 11])
        manager.disconnectResponseTests()
        XCTAssertFalse(manager.playbackStore.volume.isSeeking)
        XCTAssertEqual(manager.volumeMax, 0)
        manager.configureResponseTests()
        remote(2)
        manager.updateVolumeSeekValue(5)
        manager.finishVolumeSeeking()
        remote(5)
        try await Task.sleep(nanoseconds: 750_000_000)
        XCTAssertEqual(values, [6, 11, 5])
        XCTAssertEqual(manager.playbackStore.volume.current, 5)
        XCTAssertEqual(gets, 0)
    }

    func testCompactConnectionAndVolumePresentation() {
        XCTAssertEqual(
            DarkControlConnectionState.connected.compactTitle,
            "Sony"
        )
        XCTAssertEqual(
            DarkControlConnectionState.disconnected.compactTitle,
            "连接"
        )
        XCTAssertTrue(DarkControlConnectionState.connecting.showsProgressIndicator)
        XCTAssertTrue(DarkControlConnectionState.reconnecting.showsProgressIndicator)
        XCTAssertFalse(DarkControlConnectionState.connected.showsProgressIndicator)

        XCTAssertEqual(
            CompactVolumePresentation.normalizedProgress(current: 8, maximum: 16),
            0.5,
            accuracy: 0.001
        )
        XCTAssertEqual(
            CompactVolumePresentation.normalizedProgress(current: 20, maximum: 15),
            1,
            accuracy: 0.001
        )
        XCTAssertEqual(
            CompactSliderPresentation.normalizedProgress(
                value: 35,
                lowerBound: 10,
                upperBound: 60
            ),
            0.5,
            accuracy: 0.001
        )
        XCTAssertEqual(
            CompactSliderPresentation.normalizedProgress(
                value: -10,
                lowerBound: 0,
                upperBound: 100
            ),
            0,
            accuracy: 0.001
        )
        XCTAssertEqual(
            CompactSliderPresentation.normalizedProgress(
                value: 140,
                lowerBound: 0,
                upperBound: 100
            ),
            1,
            accuracy: 0.001
        )
        XCTAssertGreaterThanOrEqual(CompactSliderPresentation.interactionHeight, 44)
    }

    @MainActor
    func testPlayerSliderParticipatesInHitTesting() throws {
        var value = 5.0
        try withHostedPlayerSlider(value: Binding(get: { value }, set: { value = $0 })) { slider, window in
            var effectiveAlpha: CGFloat = 1
            var ancestor: UIView? = slider
            while let view = ancestor {
                effectiveAlpha *= view.alpha
                ancestor = view.superview
            }
            XCTAssertGreaterThan(effectiveAlpha, 0.01, "The real control must stay in the hit-test tree")
            let point = slider.convert(CGPoint(x: slider.bounds.midX, y: slider.bounds.midY), to: window)
            let hitView = try XCTUnwrap(window.hitTest(point, with: nil))
            XCTAssertTrue(hitView === slider || hitView.isDescendant(of: slider), "Visible track must hit the actual slider")
            XCTAssertGreaterThanOrEqual(slider.bounds.height, 44)
        }
    }

    @MainActor
    func testPlayerSliderDragUpdatesAndFinishesOnce() throws {
        for step: Double? in [1, nil] {
            var value = 5.0
            var edits: [Bool] = []
            try withHostedPlayerSlider(
                value: Binding(get: { value }, set: { value = $0 }),
                step: step,
                onEditingChanged: { edits.append($0) }
            ) { slider, _ in
                slider.sendActions(for: .touchDown)
                slider.value = 8
                slider.sendActions(for: .valueChanged)
                slider.value = 12
                slider.sendActions(for: .valueChanged)
                XCTAssertEqual(value, 12, accuracy: 0.001)
                XCTAssertEqual(edits, [true], "Dragging must keep one edit open until release")
                slider.sendActions(for: .touchUpInside)
                XCTAssertEqual(edits, [true, false])
            }
        }
    }

    @MainActor
    func testSystemCancelledSliderDoesNotCommitOrLeakIntoNextGesture() throws {
        for step: Double? in [1, nil] {
            var value = 5.0
            var commits = [Double]()
            var cancellations = 0
            try withHostedPlayerSlider(
                value: Binding(get: { value }, set: { value = $0 }),
                step: step,
                onEditingChanged: { if !$0 { commits.append(value) } },
                onEditingCancelled: { cancellations += 1 }
            ) { slider, _ in
                slider.sendActions(for: .touchDown)
                slider.value = 12
                slider.sendActions(for: .valueChanged)
                slider.sendActions(for: .touchCancel)
                slider.sendActions(for: .touchUpInside)
                XCTAssertTrue(commits.isEmpty, "Interrupted gesture committed a final command")
                XCTAssertEqual(cancellations, 1)
                slider.sendActions(for: .touchDown)
                slider.value = 7
                slider.sendActions(for: .valueChanged)
                slider.sendActions(for: .touchUpOutside)
                XCTAssertEqual(commits, [7])
            }
        }
    }

    @MainActor
    func testPlayerSliderAccessibilityAdjustmentCompletesEdit() throws {
        for step: Double? in [1, nil] {
            var value = 5.0
            var edits: [Bool] = []
            try withHostedPlayerSlider(
                value: Binding(get: { value }, set: { value = $0 }),
                step: step,
                onEditingChanged: { edits.append($0) }
            ) { slider, _ in
                slider.accessibilityIncrement()
                XCTAssertGreaterThan(value, 5)
                XCTAssertEqual(edits, [true, false], "A non-touch adjustment must commit seek/volume state")
            }
        }
    }

    @MainActor
    func testDisabledPlayerSliderDoesNotChangeValueOrStartEditing() throws {
        var value = 5.0
        var edits: [Bool] = []
        try withHostedPlayerSlider(
            value: Binding(get: { value }, set: { value = $0 }),
            isEnabled: false,
            onEditingChanged: { edits.append($0) }
        ) { slider, _ in
            XCTAssertFalse(slider.isEnabled)
            slider.sendActions(for: .touchDown)
            slider.value = 12
            slider.sendActions(for: .valueChanged)
            slider.sendActions(for: .touchUpInside)
            slider.accessibilityIncrement()
            XCTAssertEqual(value, 5)
            XCTAssertTrue(edits.isEmpty)
        }
    }

    @MainActor
    private func withHostedPlayerSlider(
        value: Binding<Double>,
        step: Double? = 1,
        isEnabled: Bool = true,
        onEditingChanged: @escaping (Bool) -> Void = { _ in },
        onEditingCancelled: @escaping () -> Void = {},
        assertions: (UISlider, UIWindow) throws -> Void
    ) throws {
        let host = UIHostingController(rootView: CompactPlayerSlider(
            value: value,
            range: 0...15,
            step: step,
            accentColor: .green,
            isEnabled: isEnabled,
            accessibilityLabel: "Volume",
            accessibilityValue: "5 of 15",
            onEditingChanged: onEditingChanged,
            onEditingCancelled: onEditingCancelled
        ).frame(width: 280, height: 44))
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let previousKeyWindow = scene?.windows.first(where: \.isKeyWindow)
        let window = scene.map(UIWindow.init(windowScene:)) ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 160))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKeyAndVisible()
        }
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        host.view.layoutIfNeeded()

        func findSlider(in view: UIView) -> UISlider? {
            if let slider = view as? UISlider { return slider }
            return view.subviews.lazy.compactMap { findSlider(in: $0) }.first
        }
        let slider = try XCTUnwrap(findSlider(in: host.view))
        try assertions(slider, window)
    }

    @MainActor
    func testLiveActivityArtworkWriterPublishesReadableRevisionAndRejectsOversizedData() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = LiveActivityArtworkFileWriter(directoryOverride: directory)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 80)).image { context in
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 80, height: 80))
        }
        let data = try XCTUnwrap(image.jpegData(compressionQuality: 0.78))
        let result = await writer.write(data: data, key: "fixture", revision: 1)
        XCTAssertTrue(result.succeeded)
        let url = directory.appendingPathComponent(LiveActivitySharedConstants.artworkFileName(key: "fixture", revision: 1))
        XCTAssertEqual(try Data(contentsOf: url), data)
        XCTAssertNotNil(UIImage(contentsOfFile: url.path))
        let oversized = await writer.write(data: Data(repeating: 0, count: 20_000), key: "fixture", revision: 2)
        XCTAssertFalse(oversized.succeeded)
        XCTAssertEqual(try Data(contentsOf: url), data, "A failed write must retain the last published revision")
        await writer.removeAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testBackgroundCommandPolicyAllowsCurrentPreviewWithoutUnfreezingHeavyWork() {
        func allowed(_ command: String, quality: String? = nil, id: String? = nil, control: Bool = false) -> Bool {
            CommandWriteQueuePolicy.canRun(
                appIsActive: false, isControl: control, command: command,
                artworkID: id, artworkQuality: quality, currentArtworkID: "current"
            )
        }
        XCTAssertTrue(allowed("ALBUM_ART_REQUEST", quality: "preview", id: "current"))
        XCTAssertFalse(allowed("ALBUM_ART_REQUEST", quality: "hq", id: "current"))
        XCTAssertFalse(allowed("ALBUM_ART_REQUEST", quality: "preview", id: "old"))
        XCTAssertFalse(allowed("GET_PLAY_HISTORY_SINCE"))
        XCTAssertFalse(allowed("GET_LYRIC_DIAGNOSTIC"))
        XCTAssertTrue(allowed("NEXT", control: true))
        let requests = [("GET_PLAY_HISTORY_SINCE", ""), ("ALBUM_ART_REQUEST", "hq"), ("ALBUM_ART_REQUEST", "preview")]
        XCTAssertEqual(requests.firstIndex { allowed($0.0, quality: $0.1, id: "current") }, 2)
    }

    @MainActor
    func testHistorySuccessfulPaginationStatsAndLoadMoreReleaseBusyState() async throws {
        let store = PlaybackHistoryStore.shared
        await clearPlaybackHistory(store)
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureResponseTests()
        defer { manager.disconnectResponseTests() }
        var requests: [(command: String, payload: [String: Any])] = []
        let secondPageRequested = expectation(description: "next history page requested")
        let statsRequested = expectation(description: "statistics requested after history completes")
        manager.commandSenderForTesting = { command, payload in
            requests.append((command, payload))
            if command == "GET_PLAY_HISTORY_SINCE",
               requests.filter({ $0.command == command }).count == 2 {
                secondPageRequested.fulfill()
            }
            if command == "GET_PLAY_STATS", payload["range"] as? String == "TODAY" {
                statsRequested.fulfill()
            }
            return true
        }

        manager.syncPlaybackHistory()
        let firstID = try XCTUnwrap(requests.last?.payload["requestId"] as? String)
        manager.receiveStatusForTesting(["type": "playHistorySince", "requestId": firstID,
            "items": [["sessionId": 1, "title": "First", "endedAt": 1234]], "hasMore": true, "lastSessionId": 1])
        await fulfillment(of: [secondPageRequested], timeout: 2)
        XCTAssertTrue(manager.isPlaybackHistorySyncing)
        XCTAssertEqual(requests.last?.payload["afterSessionId"] as? Int64, 1)
        let checkpoint = await loadPlaybackSyncState(store)
        XCTAssertEqual(checkpoint.lastSyncedSessionId, 0)
        let uncommitted = await loadPlaybackHistorySessions(store)
        XCTAssertTrue(uncommitted.isEmpty)
        let secondID = try XCTUnwrap(requests.last?.payload["requestId"] as? String)
        XCTAssertNotEqual(firstID, secondID)
        manager.receiveStatusForTesting(["type": "playHistorySince", "requestId": secondID,
            "items": [["sessionId": 2, "title": "Second", "endedAt": 1234]], "hasMore": false, "lastSessionId": 2])
        await fulfillment(of: [statsRequested], timeout: 2)
        XCTAssertFalse(manager.isPlaybackHistorySyncing)
        XCTAssertEqual(manager.playbackHistorySessions.map(\.sessionId), [2, 1])
        let savedSyncState = await loadPlaybackSyncState(store)
        XCTAssertEqual(savedSyncState.lastSyncedSessionId, 2)

        for range in ["TODAY", "WEEK", "MONTH"] {
            XCTAssertEqual(requests.last?.payload["range"] as? String, range)
            let requestID = try XCTUnwrap(requests.last?.payload["requestId"] as? String)
            manager.receiveStatusForTesting(["type": "playStats", "requestId": requestID,
                "range": range, "playCount": 2])
        }
        XCTAssertEqual(Set(manager.playbackStats.keys), Set(["TODAY", "WEEK", "MONTH"]))
        XCTAssertEqual(manager.playbackStats["WEEK"]?.playCount, 2)

        manager.loadMorePlaybackHistory()
        XCTAssertEqual(requests.last?.command, "GET_PLAY_HISTORY_PAGE")
        XCTAssertEqual(requests.last?.payload["beforeSessionId"] as? Int64, 1)
        let requestsWhileLoading = requests.count
        manager.loadMorePlaybackHistory()
        XCTAssertEqual(requests.count, requestsWhileLoading, "Loading must prevent a duplicate page request")
        let olderID = try XCTUnwrap(requests.last?.payload["requestId"] as? String)
        manager.receiveStatusForTesting(["type": "playHistoryPage", "requestId": olderID,
            "items": [], "hasMore": false])
        let pageComplete = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in manager.playbackHistoryStatus == "没有更多历史" }, object: nil
        )
        await fulfillment(of: [pageComplete], timeout: 2)
        XCTAssertEqual(manager.playbackHistorySessions.map(\.sessionId), [2, 1])
        manager.loadMorePlaybackHistory()
        XCTAssertEqual(requests.count, requestsWhileLoading, "Do not repeat an exhausted page")
        await clearPlaybackHistory(store)
    }

    @MainActor
    func testHistoryMissingChunksAndDisconnectReleaseBusyStateAndIgnoreOldResponses() throws {
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureResponseTests()
        var requests: [[String: Any]] = []
        manager.commandSenderForTesting = { _, payload in requests.append(payload); return true }
        defer { manager.disconnectResponseTests() }
        manager.syncPlaybackHistory()
        let firstID = try XCTUnwrap(requests.last?["requestId"] as? String)
        XCTAssertTrue(manager.isPlaybackHistorySyncing)
        manager.receiveStatusForTesting(["type": "historyPayloadStart", "requestId": firstID,
            "responseType": "playHistorySince", "size": 10, "chunks": 2])
        manager.receiveStatusForTesting(["type": "historyPayloadEnd", "requestId": firstID])
        XCTAssertFalse(manager.isPlaybackHistorySyncing)
        manager.syncPlaybackHistory()
        XCTAssertTrue(manager.isPlaybackHistorySyncing)
        manager.disconnectResponseTests()
        XCTAssertFalse(manager.isPlaybackHistorySyncing)
        manager.configureResponseTests()
        manager.syncPlaybackHistory()
        let newID = try XCTUnwrap(requests.last?["requestId"] as? String)
        XCTAssertNotEqual(firstID, newID)
        manager.receiveStatusForTesting(["type": "playHistorySince", "requestId": firstID,
            "items": [], "hasMore": false, "lastSessionId": 0])
        XCTAssertTrue(manager.isPlaybackHistorySyncing, "An old response must not finish a new request")
    }

    @MainActor
    func testHistoryMalformedPayloadFailsAndAllowsRetry() async throws {
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureResponseTests()
        var requestID = ""
        manager.commandSenderForTesting = { _, payload in requestID = payload["requestId"] as? String ?? ""; return true }
        defer { manager.disconnectResponseTests() }
        manager.syncPlaybackHistory()
        manager.receiveStatusForTesting(["type": "historyPayloadStart", "requestId": requestID,
            "responseType": "playHistorySince", "size": 4, "chunks": 1])
        manager.receiveStatusForTesting(["type": "historyPayloadChunk", "requestId": requestID,
            "index": 0, "data": Data("nope".utf8).base64EncodedString()])
        manager.receiveStatusForTesting(["type": "historyPayloadEnd", "requestId": requestID])
        let failed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !manager.isPlaybackHistorySyncing }, object: nil)
        await fulfillment(of: [failed], timeout: 2)
        manager.syncPlaybackHistory()
        XCTAssertTrue(manager.isPlaybackHistorySyncing)
    }

    @MainActor
    func testHistoryTimeoutAndSendFailureAllowRetry() async {
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureResponseTests()
        manager.commandSenderForTesting = { _, _ in false }
        defer { manager.disconnectResponseTests() }
        manager.syncPlaybackHistory()
        XCTAssertFalse(manager.isPlaybackHistorySyncing)
        manager.commandSenderForTesting = { _, _ in true }
        manager.responseTimeoutForTesting = 0.05
        manager.syncPlaybackHistory()
        XCTAssertTrue(manager.isPlaybackHistorySyncing)
        let timedOut = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !manager.isPlaybackHistorySyncing }, object: nil)
        await fulfillment(of: [timedOut], timeout: 2)
        manager.syncPlaybackHistory()
        XCTAssertTrue(manager.isPlaybackHistorySyncing)
    }

    @MainActor
    func testStatsFailureAdvancesQueueAndDisconnectAllowsFreshRefresh() throws {
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureResponseTests()
        var requests: [[String: Any]] = []
        manager.commandSenderForTesting = { _, payload in requests.append(payload); return true }
        defer { manager.disconnectResponseTests() }
        manager.refreshPlaybackStats()
        XCTAssertEqual(requests.last?["range"] as? String, "TODAY")
        let requestID = try XCTUnwrap(requests.last?["requestId"] as? String)
        manager.receiveStatusForTesting(["type": "playHistoryError", "requestId": requestID, "message": "failure"])
        XCTAssertEqual(requests.last?["range"] as? String, "WEEK")
        manager.disconnectResponseTests()
        manager.configureResponseTests()
        manager.refreshPlaybackStats()
        XCTAssertEqual(requests.last?["range"] as? String, "TODAY")
    }

    @MainActor
    func testDiagnosticSendFailureAndDisconnectedRefreshDoNotStayLoading() {
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureResponseTests()
        var attempts = 0
        manager.commandSenderForTesting = { _, _ in attempts += 1; return false }
        manager.requestLyricDiagnostic(manual: true)
        XCTAssertFalse(manager.lyricDiagnosticLoading)
        XCTAssertNotNil(manager.lyricDiagnosticRequestError)
        XCTAssertEqual(attempts, 1)
        manager.disconnectResponseTests()
        manager.requestLyricDiagnostic(manual: true)
        XCTAssertFalse(manager.lyricDiagnosticLoading)
        XCTAssertEqual(attempts, 1, "A cached song must not trigger an offline request")
    }

    @MainActor
    func testDiagnosticDeadlineIsCancelledByNewRequestAndSuccessfulResponse() async {
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureResponseTests()
        manager.commandSenderForTesting = { _, _ in true }
        defer { manager.disconnectResponseTests() }
        manager.responseTimeoutForTesting = 0.05
        manager.requestLyricDiagnostic(manual: true)
        manager.responseTimeoutForTesting = 1
        manager.requestLyricDiagnostic(manual: true)
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertTrue(manager.lyricDiagnosticLoading, "The cancelled old deadline must not finish the new request")
        manager.receiveStatusForTesting(["type": "lyricDiagnostic", "trackId": "fixture-track", "status": "loaded"])
        XCTAssertFalse(manager.lyricDiagnosticLoading)
        XCTAssertNil(manager.lyricDiagnosticRequestError)
        manager.responseTimeoutForTesting = 0.05
        manager.requestLyricDiagnostic(manual: true)
        let timedOut = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !manager.lyricDiagnosticLoading }, object: nil)
        await fulfillment(of: [timedOut], timeout: 2)
        XCTAssertEqual(manager.lyricDiagnosticRequestError, "诊断请求超时，请重试")
    }

    func testA1AndA2DispatchAndOutOfOrderAssembly() {
        let a1 = packet(magic: 0xA1, kind: 3, index: 0, total: 1, payload: Data([9]))
        let decodedA1 = BLEBinaryChunkCodec.decode(a1, expectedMagic: 0xA1)
        XCTAssertEqual(decodedA1?.kindCode, 3)
        XCTAssertEqual(decodedA1?.payload, Data([9]))
        XCTAssertNil(BLEBinaryChunkCodec.decode(a1, expectedMagic: 0xA2))

        let payloads = [Data("one".utf8), Data("two".utf8), Data("three".utf8)]
        let packets = payloads.enumerated().map {
            packet(
                magic: 0xA2,
                kind: 1,
                index: $0.offset,
                total: payloads.count,
                payload: $0.element
            )
        }
        var chunks: [Int: Data] = [:]
        for packetData in packets.reversed() {
            let chunk = try! XCTUnwrap(
                BLEBinaryChunkCodec.decode(packetData, expectedMagic: 0xA2)
            )
            chunks[chunk.index] = chunk.payload
        }
        let duplicate = try! XCTUnwrap(
            BLEBinaryChunkCodec.decode(packets[1], expectedMagic: 0xA2)
        )
        chunks[duplicate.index] = duplicate.payload
        XCTAssertEqual(
            BLEBinaryChunkCodec.reassemble(chunks: chunks, expectedCount: 3),
            Data("onetwothree".utf8)
        )
        chunks.removeValue(forKey: 1)
        XCTAssertEqual(
            BLEBinaryChunkCodec.missingIndexes(chunks: chunks, expectedCount: 3),
            [1]
        )
        XCTAssertNil(BLEBinaryChunkCodec.reassemble(chunks: chunks, expectedCount: 3))
    }

    func testCRCAndZlibFixedVector() {
        XCTAssertEqual(
            BLEBinaryChunkCodec.crc32(Data("123456789".utf8)),
            0xcbf4_3926
        )
        let raw = Data(
            "{\"trackId\":\"fixed\",\"generation\":7,\"lines\":[{\"index\":0,\"timeMs\":0,\"durationMs\":1000,\"text\":\"hello\"}]}"
                .utf8
        )
        let compressed = dataFromHex(
            "7801ab562a294a4ccef64c51b2524acbac484d51d2514a4fcd4b2d4a2cc9cccf53b232d751cac9cc4b2d56b28aae56cacc4b49ad50b232d0512ac9cc4df5050a029929a510b520aea181014832b5a204685c466a4e4ebe526d6c2d0075732076"
        )
        XCTAssertEqual(
            BLETestManager.zlibDecompress(compressed, expectedSize: raw.count),
            raw
        )
        XCTAssertEqual(BLETestManager.crc32(compressed), 0x74f3_85b3)
    }

    func testSnapshotValidExpiredAndCorrupted() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("LastNowPlayingSnapshot-v1.json")
        let now = Date()
        let snapshot = LastNowPlayingSnapshot(
            version: LastNowPlayingSnapshot.version,
            trackId: "track-1",
            title: "Title",
            artist: "Artist",
            album: "Album",
            wasPlaying: true,
            positionMs: 2_000,
            durationMs: 20_000,
            lyricLines: [],
            albumArtId: "art-1",
            savedAt: now
        )
        try JSONEncoder().encode(snapshot).write(to: fileURL, options: .atomic)
        XCTAssertEqual(
            LastNowPlayingSnapshotStore.readSnapshot(fileURL: fileURL, now: now),
            snapshot
        )
        XCTAssertNil(
            LastNowPlayingSnapshotStore.readSnapshot(
                fileURL: fileURL,
                now: now.addingTimeInterval(LastNowPlayingSnapshot.maximumAge + 1)
            )
        )
        try Data("{broken".utf8).write(to: fileURL, options: .atomic)
        XCTAssertNil(LastNowPlayingSnapshotStore.readSnapshot(fileURL: fileURL))
    }

    func testArtworkDownsamplingAndCorruptData() throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1_024, height: 768))
        let image = renderer.image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1_024, height: 768))
        }
        let data = try XCTUnwrap(image.jpegData(compressionQuality: 0.8))
        let downsampled = try XCTUnwrap(
            ArtworkImageCache.downsampledImage(data: data, maximumPixelSize: 128)
        )
        XCTAssertLessThanOrEqual(max(downsampled.pixelWidth, downsampled.pixelHeight), 128)
        XCTAssertNil(
            ArtworkImageCache.downsampledImage(
                data: Data("not-an-image".utf8),
                maximumPixelSize: 128
            )
        )
    }

    func testQQFallbackIsRejectedAndForceRefreshRetainsRealArtwork() async throws {
        let delegate = AlbumArtReceiverTestDelegate()
        let receiver = AlbumArtReceiver(delegate: delegate)
        let artworkID = "low-information-\(UUID().uuidString)"
        delegate.trackID = artworkID
        receiver.handleIdentity(id: artworkID)
        defer { receiver.clearCurrentIdentity(reason: "test cleanup") }

        let rendererFormat = UIGraphicsImageRendererFormat()
        rendererFormat.scale = 1
        let fallbackRenderer = UIGraphicsImageRenderer(
            size: CGSize(width: 228, height: 228),
            format: rendererFormat
        )
        let fallbackImage = fallbackRenderer.image { context in
            UIColor(white: 0.42, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 228, height: 228))
        }
        let fallbackData = try XCTUnwrap(fallbackImage.jpegData(compressionQuality: 0.8))
        XCTAssertEqual(
            AlbumArtPlaceholderPolicy.disposition(
                image: fallbackImage,
                dataSize: fallbackData.count
            ),
            .provisional
        )

        let rejected = expectation(description: "QQ fallback rejected")
        var didFulfillRejection = false
        receiver.onStateChanged = { state in
            guard !didFulfillRejection,
                  state.artworkEnhancementStatus.lastMessage == "waiting for real artwork" else {
                return
            }
            didFulfillRejection = true
            rejected.fulfill()
        }
        receiver.handleLegacyStart(
            id: artworkID,
            quality: "hq",
            size: fallbackData.count,
            chunks: 1
        )
        receiver.handleLegacyChunk(
            id: artworkID,
            quality: "hq",
            index: 0,
            base64: fallbackData.base64EncodedString()
        )
        receiver.handleLegacyEnd(id: artworkID, quality: "hq")
        await fulfillment(of: [rejected], timeout: 5)
        XCTAssertNil(receiver.albumArtImage)
        XCTAssertEqual(receiver.artworkDisplayQuality, .placeholder)

        let realRenderer = UIGraphicsImageRenderer(
            size: CGSize(width: 280, height: 280),
            format: rendererFormat
        )
        let realImage = realRenderer.image { context in
            UIColor.systemRed.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 140, height: 280))
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 140, y: 0, width: 140, height: 280))
            UIColor.systemGreen.setFill()
            context.fill(CGRect(x: 70, y: 70, width: 140, height: 140))
        }
        let realData = try XCTUnwrap(realImage.jpegData(compressionQuality: 0.8))
        XCTAssertEqual(
            AlbumArtPlaceholderPolicy.disposition(
                image: realImage,
                dataSize: realData.count
            ),
            .normal
        )

        let displayed = expectation(description: "real artwork displayed")
        var didFulfillDisplay = false
        receiver.onStateChanged = { state in
            guard !didFulfillDisplay, state.albumArtImage != nil else { return }
            didFulfillDisplay = true
            displayed.fulfill()
        }
        receiver.handleLegacyStart(
            id: artworkID,
            quality: "preview",
            size: realData.count,
            chunks: 1
        )
        receiver.handleLegacyChunk(
            id: artworkID,
            quality: "preview",
            index: 0,
            base64: realData.base64EncodedString()
        )
        receiver.handleLegacyEnd(id: artworkID, quality: "preview")
        await fulfillment(of: [displayed], timeout: 5)

        let displayedImage = try XCTUnwrap(receiver.albumArtImage)
        delegate.commands.removeAll()
        XCTAssertTrue(receiver.forceRefreshCurrentAlbumArt())
        XCTAssertTrue(receiver.albumArtImage === displayedImage)

        let previewRefresh = try XCTUnwrap(
            delegate.commands.first {
                $0.command == "ALBUM_ART_REQUEST" &&
                    ($0.extra["quality"] as? String) == "preview"
            }
        )
        XCTAssertEqual(previewRefresh.extra["forceRefresh"] as? Bool, true)
    }

    func testSourceRefreshSecondOfferDoesNotBecomeFalseCacheHit() {
        XCTAssertTrue(
            AlbumArtSourceRefreshPolicy.needsRefresh(
                cacheRequiresRefresh: true,
                refreshAttempted: false,
                refreshInFlight: false
            )
        )
        XCTAssertTrue(
            AlbumArtSourceRefreshPolicy.needsRefresh(
                cacheRequiresRefresh: true,
                refreshAttempted: true,
                refreshInFlight: true
            )
        )
        XCTAssertFalse(
            AlbumArtSourceRefreshPolicy.needsRefresh(
                cacheRequiresRefresh: true,
                refreshAttempted: true,
                refreshInFlight: false
            )
        )
        XCTAssertFalse(
            AlbumArtSourceRefreshPolicy.needsRefresh(
                cacheRequiresRefresh: false,
                refreshAttempted: false,
                refreshInFlight: false
            )
        )
    }

    func testRepeatedOfferDuringSourceRefreshDoesNotSkipHQ() async throws {
        let delegate = AlbumArtReceiverTestDelegate()
        let receiver = AlbumArtReceiver(delegate: delegate)
        let artworkID = "source-refresh-\(UUID().uuidString)"
        delegate.trackID = artworkID
        receiver.handleIdentity(id: artworkID)
        defer { receiver.clearCurrentIdentity(reason: "test cleanup") }

        let rendererFormat = UIGraphicsImageRendererFormat()
        rendererFormat.scale = 1
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: 228, height: 228),
            format: rendererFormat
        )
        let image = renderer.image { context in
            UIColor.systemPurple.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 114, height: 228))
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 114, y: 0, width: 114, height: 228))
        }
        let data = try XCTUnwrap(image.jpegData(compressionQuality: 0.8))

        let cacheSaved = expectation(description: "transient HQ cache saved")
        delegate.onLog = { message in
            if message.contains("[AlbumArtCache] saved id=\(artworkID) quality=hq") {
                cacheSaved.fulfill()
            }
        }
        receiver.handleLegacyStart(
            id: artworkID,
            quality: "hq",
            size: data.count,
            chunks: 1
        )
        receiver.handleLegacyChunk(
            id: artworkID,
            quality: "hq",
            index: 0,
            base64: data.base64EncodedString()
        )
        receiver.handleLegacyEnd(id: artworkID, quality: "hq")
        await fulfillment(of: [cacheSaved], timeout: 5)

        delegate.commands.removeAll()
        let forcedPreview = expectation(description: "source refresh preview requested")
        delegate.onCommand = { command, extra in
            guard command == "ALBUM_ART_REQUEST",
                  (extra["quality"] as? String) == "preview",
                  (extra["forceRefresh"] as? Bool) == true else {
                return
            }
            forcedPreview.fulfill()
        }
        receiver.handleOffer(id: artworkID)
        await fulfillment(of: [forcedPreview], timeout: 5)

        let secondOfferHeld = expectation(description: "second offer remains in refresh")
        delegate.onLog = { message in
            if message.contains("refresh_already_requested id=\(artworkID)") {
                secondOfferHeld.fulfill()
            }
        }
        receiver.handleOffer(id: artworkID)
        await fulfillment(of: [secondOfferHeld], timeout: 5)
        XCTAssertFalse(
            delegate.commands.contains {
                $0.command == "ALBUM_ART_SKIP" &&
                    ($0.extra["quality"] as? String) == "hq"
            }
        )
    }

    func testArtworkPublicationTraceContextRejectsDifferentTrackAndOldGeneration() throws {
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.receiveStatusForTesting([
            "type": "trackInfo", "trackId": "art-trace-first", "generation": 21,
            "title": "Fixture", "artist": "Artist"
        ])
        let first = try XCTUnwrap(manager.albumArtPublicationTraceContext(for: "art-trace-first"))
        XCTAssertEqual(first.generation, 21)
        XCTAssertEqual(first.trackId, "art-trace-first")
        XCTAssertNil(manager.albumArtPublicationTraceContext(for: "art-trace-other"))
        manager.receiveStatusForTesting([
            "type": "trackInfo", "trackId": "art-trace-second", "generation": 22,
            "title": "Second", "artist": "Artist"
        ])
        XCTAssertNil(manager.albumArtPublicationTraceContext(for: "art-trace-first"))
        let second = try XCTUnwrap(manager.albumArtPublicationTraceContext(for: "art-trace-second"))
        XCTAssertEqual(second.generation, 22)
        XCTAssertNotEqual(first.handoffId, second.handoffId)
    }

    func testObservableSliceDeduplicatesAndPlaybackClockPauses() {
        let slice = ObservableStateSlice(BLEConnectionViewState())
        var emissions = 0
        let cancellable = slice.$value.dropFirst().sink { _ in emissions += 1 }
        slice.update(BLEConnectionViewState())
        XCTAssertEqual(emissions, 0)
        var connected = BLEConnectionViewState()
        connected.status = "已连接"
        slice.update(connected)
        XCTAssertEqual(emissions, 1)
        withExtendedLifetime(cancellable) {}

        XCTAssertTrue(
            PlaybackClockPolicy.shouldRun(
                isPlaying: true,
                durationMs: 10_000,
                appLifecycleState: "active"
            )
        )
        XCTAssertFalse(
            PlaybackClockPolicy.shouldRun(
                isPlaying: false,
                durationMs: 10_000,
                appLifecycleState: "active"
            )
        )
        XCTAssertFalse(
            PlaybackClockPolicy.shouldRun(
                isPlaying: true,
                durationMs: 10_000,
                appLifecycleState: "background"
            )
        )
    }

    func testPlaybackClockRefreshMatchesLyricAnimationForEveryModeAndPowerState() {
        let cases: [(PlaybackPerformanceMode, Bool, TimeInterval)] = [
            (.smooth, false, 0.1), (.smooth, true, 0.1),
            (.automatic, false, 0.25), (.automatic, true, 0.5),
            (.powerSaving, false, 0.5), (.powerSaving, true, 0.5)
        ]
        for (mode, lowPower, expectedInterval) in cases {
            XCTAssertEqual(
                PlaybackClockPolicy.refreshInterval(for: mode, isLowPowerModeEnabled: lowPower),
                expectedInterval,
                accuracy: 0.0001
            )
            XCTAssertEqual(
                KaraokeProgressAnimationPolicy.duration(for: mode, isLowPowerModeEnabled: lowPower),
                expectedInterval,
                accuracy: 0.0001
            )
        }
    }

    func testProtocolCapabilitiesV1V2AndV3Negotiation() {
        let v1 = BLEProtocolV3Parser.capabilitiesAck(from: [:])
        XCTAssertEqual(v1.protocolVersion, 1)
        XCTAssertTrue(v1.v2Features.isEmpty)
        XCTAssertTrue(v1.v3Features.isEmpty)

        let v2 = BLEProtocolV3Parser.capabilitiesAck(from: [
            "protocolVersion": 2,
            "albumArtBinary": true,
            "fullLyricsZlib": true,
            "lyricWindow": true,
            "ping": true,
            "clockSyncV1": true,
            "transferRetry": true,
            "unknownCapability": true
        ])
        XCTAssertEqual(v2.protocolVersion, 2)
        XCTAssertEqual(v2.v2Features.rawValue, 63)
        XCTAssertTrue(v2.v3Features.isEmpty)

        let v3 = BLEProtocolV3Parser.capabilitiesAck(from: [
            "protocolVersion": 3,
            "f2": 63 | (1 << 12),
            "f3": 7 | (1 << 10),
            "sid": "sony-session-1"
        ])
        XCTAssertEqual(v3.protocolVersion, 3)
        XCTAssertTrue(v3.v2Features.contains(.albumArtBinary))
        XCTAssertTrue(v3.v2Features.contains(.transferRetry))
        XCTAssertTrue(v3.v3Features.contains(.statusMetaV1))
        XCTAssertTrue(v3.v3Features.contains(.structuredErrorV1))
        XCTAssertTrue(v3.v3Features.contains(.mediaLoadStateV1))
        XCTAssertFalse(v3.v3Features.contains(.mediaCacheValidationV1))
        XCTAssertEqual(v3.sessionId, "sony-session-1")
        XCTAssertEqual(v3.v3Features.intersection(.all).rawValue, 7)

        let cacheValidation = BLEProtocolV3Parser.capabilitiesAck(from: [
            "protocolVersion": 3,
            "f2": 0,
            "f3": 1 << 3
        ])
        XCTAssertTrue(cacheValidation.v3Features.contains(.mediaCacheValidationV1))
    }

    func testProtocolRejectsMalformedAndOversizedJSON() {
        XCTAssertNil(BLEProtocolV3Parser.jsonObject(from: Data("{".utf8)))
        XCTAssertNil(BLEProtocolV3Parser.jsonObject(from: Data()))
        XCTAssertNil(
            BLEProtocolV3Parser.jsonObject(
                from: Data(repeating: 0x61, count: BLEProtocolV3Parser.maximumJSONNotifyBytes + 1)
            )
        )
        let unknown = BLEProtocolV3Parser.jsonObject(
            from: Data("{\"type\":\"futureNotify\",\"future\":true}".utf8)
        )
        XCTAssertEqual(unknown?["type"] as? String, "futureNotify")
    }

    func testStructuredCommandErrorAndMediaLoadStateParsing() throws {
        let commandError = try XCTUnwrap(BLEProtocolV3Parser.commandError(from: [
            "type": "commandError",
            "seq": 42,
            "cmd": "GET_FULL_LYRICS",
            "domain": "lyrics",
            "code": "qrc_not_ready",
            "retryable": true,
            "retryAfterMs": 800,
            "trackId": "track-1",
            "generation": 7,
            "sid": "session-1",
            "es": 10
        ]))
        XCTAssertEqual(commandError.sequence, 42)
        XCTAssertEqual(commandError.domain, .lyrics)
        XCTAssertTrue(commandError.retryable)
        XCTAssertEqual(commandError.retryAfterMs, 800)
        XCTAssertEqual(commandError.metadata?.eventSequence, 10)
        XCTAssertNil(BLEProtocolV3Parser.commandError(from: ["cmd": "GET_FULL_LYRICS"]))

        let media = try XCTUnwrap(BLEProtocolV3Parser.mediaLoadState(from: [
            "resource": "artwork",
            "stage": "transferring",
            "reason": "hq",
            "retryable": false,
            "trackId": "track-1",
            "generation": 7
        ]))
        XCTAssertEqual(media.resource, .artwork)
        XCTAssertEqual(media.stage, .transferring)
        XCTAssertEqual(media.deduplicationKey, "track-1|7|artwork|transferring|hq")
        XCTAssertEqual(media.deduplicationKey, media.deduplicationKey)
        XCTAssertNil(BLEProtocolV3Parser.mediaLoadState(from: [
            "resource": "future-resource",
            "stage": "ready",
            "trackId": "track-1"
        ]))
    }

    func testEventSequenceDiagnosticsNeverActsAsGlobalDropFence() {
        var diagnostics = BLEEventSequenceDiagnostics()
        XCTAssertEqual(
            diagnostics.observe(BLEStatusMetadata(sessionId: "s1", eventSequence: 1)),
            .first
        )
        XCTAssertEqual(
            diagnostics.observe(BLEStatusMetadata(sessionId: "s1", eventSequence: 1)),
            .duplicate
        )
        XCTAssertEqual(
            diagnostics.observe(BLEStatusMetadata(sessionId: "s1", eventSequence: 4)),
            .gap(missing: 2)
        )
        XCTAssertEqual(
            diagnostics.observe(BLEStatusMetadata(sessionId: "s1", eventSequence: 2)),
            .outOfOrder
        )
        XCTAssertEqual(diagnostics.highestSequence, 4)
        XCTAssertEqual(
            diagnostics.observe(BLEStatusMetadata(sessionId: "s2", eventSequence: 1)),
            .newSession
        )
    }

    func testTrackIdentityGenerationPolicyRejectsRollbackAndConflict() {
        XCTAssertEqual(
            TrackIdentityGenerationPolicy.decision(
                currentTrackId: "track-new",
                currentGeneration: 41,
                currentSessionId: "session-1",
                incomingTrackId: "track-old",
                incomingGeneration: 40,
                incomingSessionId: "session-1"
            ),
            .rejectStale
        )
        XCTAssertEqual(
            TrackIdentityGenerationPolicy.decision(
                currentTrackId: "track-a",
                currentGeneration: 41,
                currentSessionId: "session-1",
                incomingTrackId: "track-b",
                incomingGeneration: 41,
                incomingSessionId: "session-1"
            ),
            .rejectConflict
        )
    }

    func testTrackIdentityGenerationPolicyAllowsNewSessionAndLegacyPayload() {
        XCTAssertEqual(
            TrackIdentityGenerationPolicy.decision(
                currentTrackId: "track-a",
                currentGeneration: 41,
                currentSessionId: "session-1",
                incomingTrackId: "track-b",
                incomingGeneration: 1,
                incomingSessionId: "session-2"
            ),
            .acceptSessionReset
        )
        XCTAssertEqual(
            TrackIdentityGenerationPolicy.decision(
                currentTrackId: "legacy-a",
                currentGeneration: 0,
                currentSessionId: "",
                incomingTrackId: "legacy-b",
                incomingGeneration: 0,
                incomingSessionId: ""
            ),
            .accept
        )
    }

    func testFocusedStoresAndResponsiveLayoutModes() {
        let connection = ConnectionStore()
        connection.update(
            state: BLEConnectionViewState(status: "已连接"),
            presentation: .connected(deviceName: "Sony", health: "healthy")
        )
        XCTAssertTrue(connection.presentation.isConnected)

        let playback = PlaybackStore()
        playback.updateMetadata(BLEPlaybackMetadataState(title: "Song", artist: "Artist", album: "Album"))
        playback.updateTimeline(BLEPlaybackTimelineState(isPlaying: true, durationMs: 60_000))
        playback.updateVolume(BLEVolumeViewState(current: 8, maximum: 15, seekValue: 8))
        XCTAssertEqual(playback.metadata.title, "Song")
        XCTAssertTrue(playback.timeline.isPlaying)
        XCTAssertEqual(playback.volume.current, 8)

        XCTAssertEqual(
            PlayerLayoutMode.resolve(availableHeight: 667, dynamicTypeSize: .large),
            .compact
        )
        XCTAssertEqual(
            PlayerLayoutMode.resolve(availableHeight: 852, dynamicTypeSize: .large),
            .regular
        )
        XCTAssertEqual(
            PlayerLayoutMode.resolve(
                availableHeight: 852,
                dynamicTypeSize: .accessibility3
            ),
            .accessibility
        )

        let seMetrics = PlayerLayoutMetrics.resolve(
            availableSize: CGSize(width: 375, height: 667),
            safeAreaInsets: EdgeInsets(top: 20, leading: 0, bottom: 0, trailing: 0),
            dynamicTypeSize: .large,
            artworkPreference: .large
        )
        XCTAssertEqual(seMetrics.mode, .compact)
        XCTAssertTrue((112...144).contains(seMetrics.artworkSize))

        let standardMetrics = PlayerLayoutMetrics.resolve(
            availableSize: CGSize(width: 393, height: 852),
            safeAreaInsets: EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 0),
            dynamicTypeSize: .large,
            artworkPreference: .medium
        )
        XCTAssertEqual(standardMetrics.mode, .regular)
        XCTAssertEqual(standardMetrics.artworkSize, 224)

        let largeMetrics = PlayerLayoutMetrics.resolve(
            availableSize: CGSize(width: 430, height: 932),
            safeAreaInsets: EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 0),
            dynamicTypeSize: .large,
            artworkPreference: .large
        )
        XCTAssertEqual(largeMetrics.mode, .regular)
        XCTAssertEqual(largeMetrics.artworkSize, 272)
    }

    func testProductUiStateMappingsAndLegacyArtworkMigration() {
        XCTAssertEqual(ArtworkDisplaySizeOption.small.pointSize, 184)
        XCTAssertEqual(ArtworkDisplaySizeOption.medium.pointSize, 224)
        XCTAssertEqual(ArtworkDisplaySizeOption.large.pointSize, 272)
        XCTAssertEqual(PreferencesStore.migratedArtworkDisplaySize(storedValue: 200), .small)
        XCTAssertEqual(PreferencesStore.migratedArtworkDisplaySize(storedValue: 220), .medium)
        XCTAssertEqual(PreferencesStore.migratedArtworkDisplaySize(storedValue: 260), .large)

        XCTAssertEqual(
            ConnectionStatusPresentation.resolve(.connected(deviceName: "Sony", health: "healthy")).title,
            "已连接"
        )
        XCTAssertEqual(
            ConnectionStatusPresentation.resolve(.reconnecting(deviceName: "Sony", attempt: 2)).title,
            "正在重连"
        )
        let banner = ReconnectBannerPresentation.resolve(
            connection: .disconnected(lastDeviceName: "Sony"),
            hasSnapshot: true
        )
        XCTAssertEqual(banner?.showsRetry, true)
        XCTAssertNil(ReconnectBannerPresentation.resolve(
            connection: .disconnected(lastDeviceName: "Sony"),
            hasSnapshot: false
        ))
        XCTAssertTrue(NowPlayingSnapshotPolicy.hasDisplayableSnapshot(
            title: "Song",
            artist: "Artist",
            hasArtwork: false,
            isRestoredSnapshot: false
        ))
        XCTAssertFalse(NowPlayingSnapshotPolicy.hasDisplayableSnapshot(
            title: "-",
            artist: "等待同步",
            hasArtwork: false,
            isRestoredSnapshot: false
        ))
    }

    func testFollowOffsetRequiresTheRightTrackViewportAndMeasuredLayout() {
        let geometry = FullLyricsBrowseGeometry()
        geometry.prepare(for: "A")
        let target = FullLyricsFollowTarget(identity: "A", layout: .default, index: 2, lineID: 22)
        geometry.updateRows([22: CGRect(x: 0, y: 300, width: 250, height: 100)], for: "A")
        XCTAssertNil(geometry.followOffset(for: target))
        geometry.updateViewport(CGRect(x: 0, y: 100, width: 250, height: 400))
        XCTAssertEqual(geometry.followOffset(for: target), 150)
        geometry.updateRows([22: CGRect(x: 0, y: 510, width: 250, height: 100)], for: "A")
        XCTAssertNil(geometry.followOffset(for: target), "A prefetched row is not a visible anchor")
        geometry.updateRows([22: CGRect(x: 0, y: 300, width: 250, height: 900)], for: "A")
        XCTAssertEqual(geometry.followOffset(for: target), 300)
        let next = FullLyricsLayoutKey(documentRevision: 1, mode: .original, dynamicTypeSize: .large)
        XCTAssertNil(geometry.followOffset(for: .init(identity: "A", layout: next, index: 2, lineID: 22)))
        geometry.prepare(for: "B")
        XCTAssertNil(geometry.followOffset(for: target))
    }

    func testFollowAnimatesOnlyAdjacentRowsOfTheSameStableDocument() {
        func target(_ index: Int, _ id: Int?, _ track: String = "song", _ revision: UInt64 = 1) -> FullLyricsFollowTarget {
            FullLyricsFollowTarget(identity: track,
                layout: .init(documentRevision: revision, mode: .original, dynamicTypeSize: .large),
                index: index, lineID: id)
        }
        let old = target(2, 22)
        XCTAssertNotEqual(old, target(2, 23))
        XCTAssertTrue(target(3, 23).shouldAnimate(from: old, reduceMotion: false))
        XCTAssertFalse(target(3, 23).shouldAnimate(from: old, reduceMotion: true))
        for next in [target(2, 23), target(3, 23, "other"), target(3, 23, "song", 2),
                     target(12, 32), target(3, nil), target(22, 22)] {
            XCTAssertFalse(next.shouldAnimate(from: old, reduceMotion: false))
        }
    }

    func testFullLyricsFollowStateOnlyResumesExplicitlyOrOnTrackChange() {
        var state = FullLyricsFollowState()
        XCTAssertFalse(state.showsReturnToCurrent)
        state.userDidBrowse()
        XCTAssertTrue(state.showsReturnToCurrent)
        state.returnToCurrent()
        XCTAssertFalse(state.showsReturnToCurrent)
        state.userDidBrowse()
        state.trackDidChange()
        XCTAssertFalse(state.showsReturnToCurrent)
    }

    func testFullLyricsBrowseTimeUsesTheVisibleLineAtTheViewportCenter() {
        let geometry = FullLyricsBrowseGeometry()
        geometry.prepare(for: "song-a")
        geometry.updateRows([
            0: CGRect(x: 0, y: 100, width: 300, height: 44),
            1: CGRect(x: 0, y: 168, width: 300, height: 44),
            2: CGRect(x: 0, y: 236, width: 300, height: 44)
        ], for: "song-a")
        geometry.updateViewport(CGRect(x: 0, y: 90, width: 300, height: 200))
        XCTAssertEqual(geometry.nearestLineIndex, 1)
        geometry.updateViewport(CGRect(x: 0, y: 150, width: 300, height: 200))
        XCTAssertEqual(geometry.nearestLineIndex, 2)
        geometry.updateViewport(CGRect(x: 0, y: 1_000, width: 300, height: 200))
        XCTAssertNil(geometry.nearestLineIndex)
    }

    func testFullLyricsBrowseTimeKeepsTranslatedAndWrappedTextWithItsOriginalRow() {
        let geometry = FullLyricsBrowseGeometry()
        geometry.prepare(for: "song-a")
        geometry.updateRows([
            7: CGRect(x: 0, y: 100, width: 300, height: 300),
            8: CGRect(x: 0, y: 424, width: 300, height: 44)
        ], for: "song-a")
        geometry.updateViewport(CGRect(x: 0, y: 260, width: 300, height: 200))
        XCTAssertEqual(geometry.nearestLineIndex, 7)
        // The center lies halfway between rows: choose deterministically, without flickering.
        geometry.updateViewport(CGRect(x: 0, y: 312, width: 300, height: 200))
        XCTAssertEqual(geometry.nearestLineIndex, 7)
        geometry.updateViewport(CGRect(x: 0, y: 330, width: 300, height: 200))
        XCTAssertEqual(geometry.nearestLineIndex, 8)
    }

    func testFullLyricsBrowseGeometryRejectsOldTrackRowsAndAcceptsReusedLineIndices() {
        let geometry = FullLyricsBrowseGeometry()
        let frame = CGRect(x: 0, y: 100, width: 300, height: 44)
        geometry.prepare(for: "song-a")
        geometry.updateViewport(CGRect(x: 0, y: 20, width: 300, height: 200))
        geometry.updateRows([0: frame], for: "song-a")
        XCTAssertEqual(geometry.nearestLineIndex, 0)
        geometry.prepare(for: "song-b")
        XCTAssertNil(geometry.nearestLineIndex)
        geometry.updateRows([5: frame], for: "song-a")
        XCTAssertNil(geometry.nearestLineIndex)
        geometry.updateRows([0: frame], for: "song-b")
        XCTAssertEqual(geometry.nearestLineIndex, 0)
    }

    func testFullLyricsReadingAnchorUsesFirstHittableStableRowAndRejectsOldTrack() {
        let geometry = FullLyricsBrowseGeometry()
        geometry.prepare(for: "song-a")
        geometry.updateViewport(CGRect(x: 0, y: 100, width: 300, height: 200))
        geometry.updateRows([
            20: CGRect(x: 0, y: 50, width: 300, height: 70),
            21: CGRect(x: 0, y: 130, width: 300, height: 70),
            22: CGRect(x: 0, y: 210, width: 300, height: 70)
        ], for: "song-a")
        XCTAssertEqual(geometry.readingAnchor(for: "song-a"), FullLyricsReadingAnchor(id: 21, screenY: 30))
        geometry.prepare(for: "song-b")
        XCTAssertNil(geometry.readingAnchor(for: "song-a"))
    }

    func testReadingAnchorPrefersCompleteRowWhenClippedPrecedingRowGrows() throws {
        let geometry = FullLyricsBrowseGeometry()
        let oldKey = FullLyricsLayoutKey.default
        let newKey = FullLyricsLayoutKey(documentRevision: 1, mode: .original, dynamicTypeSize: .large)
        geometry.prepare(for: "song-a")
        geometry.updateViewport(CGRect(x: 0, y: 100, width: 300, height: 200), layoutKey: oldKey,
                                viewportGlobalMinY: 200)
        geometry.updateRows([
            // Its center is visible, but its top is clipped by the viewport.
            23: CGRect(x: 0, y: 90, width: 300, height: 44),
            24: CGRect(x: 0, y: 158, width: 300, height: 44),
            25: CGRect(x: 0, y: 226, width: 300, height: 44)
        ], for: "song-a", layoutKey: oldKey, viewportGlobalMinY: 200)
        let anchor = try XCTUnwrap(geometry.readingAnchor(for: "song-a", layoutKey: oldKey))
        XCTAssertEqual(anchor, FullLyricsReadingAnchor(id: 24, screenY: 258))

        geometry.updateViewport(CGRect(x: 0, y: 1_600, width: 300, height: 200), layoutKey: newKey,
                                viewportGlobalMinY: 200)
        geometry.updateRows([
            23: CGRect(x: 0, y: 1_590, width: 300, height: 69.5),
            24: CGRect(x: 0, y: 1_683.5, width: 300, height: 69.5)
        ], for: "song-a", layoutKey: newKey, viewportGlobalMinY: 200)
        let offset = try XCTUnwrap(geometry.anchorContentY(for: anchor, identity: "song-a", layoutKey: newKey,
                                                          lineOrder: [23: 23, 24: 24]))
        XCTAssertEqual(1_683.5 - offset + 200, anchor.screenY, accuracy: 0.001,
                       "Growth of the clipped preceding row must not move the complete reading row")
    }

    func testNewTrackRowsUseCurrentViewportWithoutRequiringAChangedScrollEvent() {
        let geometry = FullLyricsBrowseGeometry()
        geometry.prepare(for: "song-a")
        geometry.updateViewport(CGRect(x: 0, y: 100, width: 300, height: 200))
        geometry.updateRows([1: CGRect(x: 0, y: 130, width: 300, height: 44)], for: "song-a")
        geometry.prepare(for: "song-b")
        geometry.updateRows([2: CGRect(x: 0, y: 130, width: 300, height: 44)], for: "song-b")
        XCTAssertEqual(geometry.nearestLineIndex, 2)
        XCTAssertEqual(geometry.readingAnchor(for: "song-b"), FullLyricsReadingAnchor(id: 2, screenY: 30))
        XCTAssertNil(geometry.readingAnchor(for: "song-a"))
    }

    func testReadingAnchorKeepsPreviousRevisionAndFindsPartiallyVisibleLongRow() {
        let geometry = FullLyricsBrowseGeometry()
        let oldKey = FullLyricsLayoutKey.default
        let newKey = FullLyricsLayoutKey(documentRevision: 1, mode: .original, dynamicTypeSize: .large)
        geometry.prepare(for: "song-a")
        geometry.updateViewport(CGRect(x: 0, y: 100, width: 300, height: 100), layoutKey: oldKey)
        geometry.updateRows([22: CGRect(x: 0, y: -200, width: 300, height: 350)], for: "song-a", layoutKey: oldKey,
                            viewportGlobalMinY: 200)
        geometry.updateViewport(CGRect(x: 0, y: 300, width: 300, height: 100), layoutKey: newKey)
        geometry.updateRows([22: CGRect(x: 0, y: 320, width: 300, height: 350)], for: "song-a", layoutKey: newKey,
                            viewportGlobalMinY: 140)
        XCTAssertEqual(geometry.readingAnchor(for: "song-a", layoutKey: oldKey),
                       FullLyricsReadingAnchor(id: 22, screenY: -100))
        let anchor = FullLyricsReadingAnchor(id: 22, screenY: -100)
        XCTAssertEqual(geometry.anchorContentY(for: anchor, identity: "song-a", layoutKey: newKey,
                                               lineOrder: [22: 22]), 560)
    }

    func testReadingAnchorContentPositionUsesViewportOriginAndRejectsNonfiniteValues() throws {
        let offset = try XCTUnwrap(FullLyricsAnchorPosition.resolve(rowMinY: 2_240.35,
                                                                    viewportGlobalMinY: 235,
                                                                    screenY: 292.73))
        XCTAssertEqual(offset, 2_182.62, accuracy: 0.001)
        XCTAssertEqual(FullLyricsAnchorPosition.resolve(rowMinY: 10, viewportGlobalMinY: 100, screenY: 150), -40)
        XCTAssertNil(FullLyricsAnchorPosition.resolve(rowMinY: .infinity, viewportGlobalMinY: 0, screenY: 0))
    }

    func testReadingRestoreWaitsForOrderedGeometryAndVisibleTarget() {
        let geometry = FullLyricsBrowseGeometry()
        let key = FullLyricsLayoutKey(documentRevision: 1, mode: .original, dynamicTypeSize: .large)
        let anchor = FullLyricsReadingAnchor(id: 22, screenY: 180)
        let order = [0: 0, 10: 10, 20: 20, 22: 22]
        geometry.prepare(for: "song-a")
        geometry.updateViewport(CGRect(x: 0, y: 285, width: 300, height: 400), layoutKey: key,
                                viewportGlobalMinY: 100)
        geometry.updateRows([
            0: CGRect(x: 0, y: 187, width: 300, height: 69),
            10: CGRect(x: 0, y: 1_120, width: 300, height: 69),
            20: CGRect(x: 0, y: 162, width: 300, height: 69),
            22: CGRect(x: 0, y: 298, width: 300, height: 69)
        ], for: "song-a", layoutKey: key, viewportGlobalMinY: 100)
        XCTAssertNil(geometry.anchorContentY(for: anchor, identity: "song-a", layoutKey: key, lineOrder: order))
        geometry.updateRows([22: CGRect(x: 0, y: 330, width: 300, height: 69)],
                            for: "song-a", layoutKey: key, viewportGlobalMinY: 100)
        XCTAssertNotNil(geometry.anchorContentY(for: anchor, identity: "song-a", layoutKey: key, lineOrder: order),
                        "A materialized visible target need not align at the top")
        geometry.updateViewport(CGRect(x: 0, y: 330, width: 300, height: 400), layoutKey: key,
                                viewportGlobalMinY: 100)
        XCTAssertNotNil(geometry.anchorContentY(for: anchor, identity: "song-a", layoutKey: key, lineOrder: order))
        geometry.updateViewport(CGRect(x: 0, y: 1_600, width: 300, height: 400), layoutKey: key,
                                viewportGlobalMinY: 100)
        geometry.updateRows([22: CGRect(x: 0, y: 1_800, width: 300, height: 69)],
                            for: "song-a", layoutKey: key, viewportGlobalMinY: 100)
        XCTAssertNotNil(geometry.anchorContentY(for: anchor, identity: "song-a", layoutKey: key, lineOrder: order),
                        "A visible target remains eligible near the end of the document")
    }

    func testLyricsDocumentRevisionChangesOnlyWhenDocumentChanges() {
        let store = LyricsStore()
        var document = BLEFullLyricsViewState()
        XCTAssertEqual(store.documentRevision, 0)
        store.updateDocument(document)
        XCTAssertEqual(store.documentRevision, 0)
        document.trackId = "song-a"
        store.updateDocument(document)
        XCTAssertEqual(store.documentRevision, 1)
        store.updateDocument(document)
        XCTAssertEqual(store.documentRevision, 1)
        document.translationState = .ready
        store.updateDocument(document)
        XCTAssertEqual(store.documentRevision, 2)
    }

    func testLyricWindowTimelineUsesArrayPositionAndKeepsStableLineIdentity() throws {
        let window = (20...24).map { index in
            LyricLine(index: index, timeMs: Int64(index * 2_000), durationMs: 2_000,
                      text: "Line \(index)", translation: nil, romanization: nil, words: [])
        }
        let full = (0...79).map { index in
            LyricLine(index: index, timeMs: Int64(index * 2_000), durationMs: 2_000,
                      text: "Line \(index)", translation: nil, romanization: nil, words: [])
        }
        let position: Int64 = 45_000
        let windowOffset = try XCTUnwrap(LyricTimelineHelper.currentIndex(lines: window, positionMs: position))
        let fullOffset = try XCTUnwrap(LyricTimelineHelper.currentIndex(lines: full, positionMs: position))
        XCTAssertEqual(windowOffset, 2)
        XCTAssertEqual(window[windowOffset].id, 22)
        XCTAssertEqual(full[fullOffset].id, window[windowOffset].id)
        XCTAssertEqual(LyricTimelineHelper.lineProgress(lines: window, index: windowOffset, positionMs: position), 0.5)
        XCTAssertEqual(LyricTimelineHelper.lineProgress(lines: full, index: fullOffset, positionMs: position), 0.5)
    }

    func testFullLyricsBrowseGeometryReplacesRemovedRowsAndRequiresAValidViewport() {
        let geometry = FullLyricsBrowseGeometry()
        geometry.prepare(for: "song-a")
        geometry.updateRows([0: CGRect(x: 0, y: 100, width: 300, height: 44)], for: "song-a")
        XCTAssertNil(geometry.nearestLineIndex)
        geometry.updateViewport(CGRect(x: 0, y: 20, width: 300, height: 200))
        XCTAssertEqual(geometry.nearestLineIndex, 0)
        geometry.updateRows([:], for: "song-a")
        XCTAssertNil(geometry.nearestLineIndex)
    }

    func testFullLyricsBrowseTimeFormatsLineStartAtSecondMinuteAndHourBoundaries() {
        for (timeMs, expected) in [
            (Int64(0), "00:00"), (999, "00:00"), (59_999, "00:59"),
            (60_000, "01:00"), (83_999, "01:23"),
            (3_599_999, "59:59"), (3_600_000, "1:00:00"), (3_983_000, "1:06:23")
        ] {
            XCTAssertEqual(FullLyricsBrowseTime.text(timeMs: timeMs), expected)
        }
        XCTAssertNil(FullLyricsBrowseTime.text(timeMs: -1))
    }

    func testFullLyricsScrollAllowsAnOrdinaryLyricTap() {
        var state = FullLyricsScrollState()
        XCTAssertTrue(state.canSeek(at: 1))
        state.phaseDidChange(to: .tracking, at: 1)
        XCTAssertTrue(state.canSeek(at: 1.1))
        state.phaseDidChange(to: .idle, at: 1.1)
        XCTAssertTrue(state.canSeek(at: 1.1))
    }

    func testFullLyricsDragAndInertiaCannotSeekOnRelease() {
        var state = FullLyricsScrollState()
        state.phaseDidChange(to: .tracking, at: 1)
        state.phaseDidChange(to: .interacting, at: 1.1)
        XCTAssertFalse(state.canSeek(at: 1.2))
        state.phaseDidChange(to: .decelerating, at: 1.3)
        XCTAssertFalse(state.canSeek(at: 2))
        state.phaseDidChange(to: .idle, at: 2)
        XCTAssertFalse(state.canSeek(at: 2.01))
        XCTAssertTrue(state.canSeek(at: 2.3))
        state.phaseDidChange(to: .tracking, at: 2.4)
        XCTAssertTrue(state.canSeek(at: 2.5))
    }

    func testFullLyricsTouchStoppingInertiaDoesNotSelectTheTouchedLine() {
        var state = FullLyricsScrollState()
        state.phaseDidChange(to: .interacting, at: 1)
        state.phaseDidChange(to: .decelerating, at: 1.1)
        state.phaseDidChange(to: .tracking, at: 1.2)
        XCTAssertFalse(state.canSeek(at: 2))
        state.phaseDidChange(to: .idle, at: 2)
        XCTAssertFalse(state.canSeek(at: 2.01))
        XCTAssertTrue(state.canSeek(at: 2.3))
    }

    func testFullLyricsAutomaticScrollAllowsATapAfterSettling() {
        var state = FullLyricsScrollState()
        state.phaseDidChange(to: .animating, at: 1)
        XCTAssertFalse(state.canSeek(at: 1.1))
        state.phaseDidChange(to: .idle, at: 1.3)
        state.phaseDidChange(to: .tracking, at: 1.4)
        XCTAssertTrue(state.canSeek(at: 1.5))
    }

    func testLiveArtworkRevisionFenceRejectsLateCompletion() {
        var fence = LiveActivityArtworkRevisionFence()
        let first = fence.begin()
        let second = fence.begin()
        XCTAssertFalse(fence.accepts(first))
        XCTAssertTrue(fence.accepts(second))
        fence.invalidate()
        XCTAssertFalse(fence.accepts(second))
    }

    func testDecodeOneThousandV3StatusMessagesPerformance() {
        let payload = Data(
            "{\"type\":\"mediaLoadState\",\"resource\":\"lyrics\",\"stage\":\"transferring\",\"reason\":\"qrc\",\"trackId\":\"t1\",\"generation\":7,\"sid\":\"s1\",\"es\":99}"
                .utf8
        )
        measure {
            for _ in 0..<1_000 {
                let object = BLEProtocolV3Parser.jsonObject(from: payload)
                XCTAssertNotNil(object.flatMap(BLEProtocolV3Parser.mediaLoadState(from:)))
            }
        }
    }

    func testRealtimeTraceUsesMonotonicClockAndFixedRingCapacity() {
        var samples: [Int64] = [100, 90, 110, 120]
        let buffer = RealtimeTraceBuffer(capacity: 3) {
            samples.removeFirst()
        }

        buffer.append(stage: "one")
        buffer.append(stage: "two")
        buffer.append(stage: "three")
        buffer.append(stage: "four")

        let snapshot = buffer.snapshot()
        XCTAssertEqual(snapshot.map(\.stage), ["two", "three", "four"])
        XCTAssertEqual(snapshot.map(\.monoMs), [100, 110, 120])
        XCTAssertEqual(snapshot.map(\.sequence), [2, 3, 4])
    }

    func testRealtimeTraceStableLineAndMissingStageSummary() {
        var lines: [String] = []
        let store = RealtimeTraceStore(
            capacity: 4,
            enabled: true,
            clock: { 42 },
            logSink: { lines.append($0) }
        )
        store.record(
            stage: "playbackStatePublished",
            trackId: "track 1",
            generation: 7,
            result: "ok"
        )
        store.record(stage: "currentWordPublished", result: nil)

        XCTAssertEqual(store.summary().eventCount, 2)
        XCTAssertEqual(store.summary().missingResultCount, 1)
        XCTAssertEqual(store.summary().stageCounts["currentWordPublished"], 1)
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].contains("trackId=track_1"))
        XCTAssertTrue(lines[0].contains("payloadType=-"))
        XCTAssertFalse(lines[0].contains("lyrics="))
        XCTAssertFalse(lines[0].contains("bytes="))
    }

    func testRealtimeHandoffCorrelatesCommandAndTrackWithoutProtocolFields() {
        var correlation = RealtimeHandoffCorrelation()
        let command = correlation.registerCommand(
            sequence: 9,
            command: "NEXT",
            monoMs: 100
        )
        let accepted = correlation.acceptTrack(
            trackId: "track-a",
            generation: 4,
            monoMs: 140
        )

        XCTAssertEqual(command?.handoffId, "command-9")
        XCTAssertEqual(accepted.handoffId, "command-9")
        XCTAssertEqual(accepted.triggerType, .iosNext)
        XCTAssertEqual(correlation.context(for: "track-a"), accepted)
        XCTAssertNil(correlation.context(for: "track-b"))
    }

    func testRealtimeHandoffExpiresPendingCommand() {
        var correlation = RealtimeHandoffCorrelation()
        _ = correlation.registerCommand(sequence: 2, command: "PREVIOUS", monoMs: 10)

        let accepted = correlation.acceptTrack(
            trackId: "track-b",
            generation: 5,
            monoMs: 20_000
        )

        XCTAssertEqual(accepted.triggerType, .unknown)
        XCTAssertNotEqual(accepted.handoffId, "command-2")
    }

    func testCurrentWordOrderingDecisionClassifiesRejectReasons() {
        var fence = CurrentWordOrderingFence()
        XCTAssertEqual(
            fence.decision(generation: 2, sequence: 2, positionMs: 2_000),
            .accept
        )
        XCTAssertEqual(
            fence.decision(generation: 2, sequence: 2, positionMs: 2_000),
            .duplicate
        )
        XCTAssertEqual(
            fence.decision(generation: 1, sequence: 3, positionMs: 2_100),
            .generationMismatch
        )
        XCTAssertEqual(
            fence.decision(generation: 2, sequence: 1, positionMs: 2_100),
            .sequenceOld
        )
        XCTAssertEqual(
            fence.decision(generation: 2, sequence: 3, positionMs: 1_900),
            .positionStale
        )
    }

    func testRealtimePercentilesAndUntrustedClockPolicy() {
        let values: [Int64] = [10, 20, 30, 40, 50]
        let p50 = try? XCTUnwrap(
            RealtimeTraceStatistics.percentile(values, percentile: 50)
        )
        let p95 = try? XCTUnwrap(
            RealtimeTraceStatistics.percentile(values, percentile: 95)
        )
        XCTAssertEqual(p50, 30)
        XCTAssertEqual(p95 ?? 0, 48, accuracy: 0.001)
        XCTAssertNil(RealtimeTraceStatistics.percentile([], percentile: 50))
        XCTAssertNil(
            RealtimeLatencyPolicy.crossDeviceDuration(
                startMonoMs: 10,
                endMonoMs: 30,
                clockTrusted: false
            )
        )
        XCTAssertEqual(
            RealtimeLatencyPolicy.crossDeviceDuration(
                startMonoMs: 10,
                endMonoMs: 30,
                clockTrusted: true
            ),
            20
        )
        XCTAssertNil(
            RealtimeLatencyPolicy.crossDeviceDuration(
                startMonoMs: 30,
                endMonoMs: 10,
                clockTrusted: true
            )
        )
    }

    @MainActor
    private func assertViewRenders(
        _ view: AnyView,
        named name: String,
        width: CGFloat = 390,
        height: CGFloat
    ) {
        let size = CGSize(width: width, height: height)
        let host = UIHostingController(
            rootView: view
                .environment(\.locale, PreferencesStore.shared.appLanguage.locale)
                .frame(width: width, height: height)
        )
        let windowScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first
        let previousKeyWindow = windowScene?.windows.first(where: \.isKeyWindow)
        let window = windowScene.map(UIWindow.init(windowScene:)) ?? UIWindow(frame: CGRect(origin: .zero, size: size))
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.loadViewIfNeeded()
        host.view.frame = CGRect(origin: .zero, size: size)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        host.view.layoutIfNeeded()

        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { context in
            host.view.layer.render(in: context.cgContext)
        }
        XCTAssertEqual(image.size.width, width, accuracy: 0.1, name)
        XCTAssertEqual(image.size.height, height, accuracy: 0.1, name)
        if name.hasPrefix("full-lyrics-") || name.hasPrefix("playback-stats-") {
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        window.isHidden = true
        window.rootViewController = nil
        previousKeyWindow?.makeKeyAndVisible()
    }

    private func makePlaybackStatsFixture() -> [String: PlaybackStatsSnapshot] {
        let track = PlaybackTopTrack(
            trackKey: "track-1",
            title: "测试歌曲",
            artist: "测试歌手",
            album: "测试专辑",
            artworkId: nil,
            listenedMs: 180_000,
            playCount: 3,
            completedCount: 2,
            skippedCount: 1
        )
        let artist = PlaybackTopArtist(
            artist: "测试歌手",
            listenedMs: 360_000,
            playCount: 6,
            trackCount: 2
        )
        let dailyTrend = [
            DailyListenStat(dateKey: "2026-08-12", listenedMs: 120_000, playCount: 2),
            DailyListenStat(dateKey: "2026-08-13", listenedMs: 240_000, playCount: 4)
        ]
        func snapshot(_ range: String, multiplier: Int64) -> PlaybackStatsSnapshot {
            PlaybackStatsSnapshot(
                range: range,
                rangeStart: 1_723_430_400_000,
                rangeEnd: 1_723_516_800_000,
                totalListenMs: 360_000 * multiplier,
                playCount: Int(6 * multiplier),
                uniqueTrackCount: 2,
                completedCount: Int(4 * multiplier),
                skippedCount: Int(multiplier),
                completionRate: 0.67,
                skipRate: 0.17,
                topTracks: [track],
                topArtists: [artist],
                dailyTrend: dailyTrend
            )
        }
        return [
            "TODAY": snapshot("TODAY", multiplier: 1),
            "WEEK": snapshot("WEEK", multiplier: 3),
            "MONTH": snapshot("MONTH", multiplier: 8)
        ]
    }

    private func makeConnectionSnapshot(
        displayState: String = "connected",
        healthState: String = "healthy",
        autoReconnectState: String = "idle",
        ready: Bool = true,
        notifyAgeMs: Int64 = 100
    ) -> ConnectionDiagnosticSnapshot {
        ConnectionDiagnosticSnapshot(
            connectionStatus: displayState == "connected" ? "已连接" : "未连接",
            displayState: displayState,
            healthState: healthState,
            autoReconnectState: autoReconnectState,
            autoReconnectAttempt: 1,
            mtuBytes: ready ? 185 : 0,
            lastNotifyAgeMs: notifyAgeMs,
            peripheralState: displayState,
            characteristicReady: ready,
            probeInFlight: healthState == "suspect",
            lastHardReconnectReason: "coverage",
            reconnectWorkItemExists: displayState == "reconnecting"
        )
    }

    private func makeAlbumArtSnapshot(
        quality: ArtworkDisplayQuality,
        transferState: String,
        failure: String = "-"
    ) -> AlbumArtSnapshot {
        AlbumArtSnapshot(
            id: "artwork-id",
            image: nil,
            displayQuality: quality,
            displayPixelWidth: quality == .placeholder ? 0 : 600,
            displayPixelHeight: quality == .placeholder ? 0 : 600,
            enhancementStatus: ArtworkEnhancementDebugStatus(
                displayQuality: quality,
                lastMessage: "coverage"
            ),
            caches: [
                .missing(quality: "preview"),
                .missing(quality: "hq"),
                .missing(quality: "enhanced")
            ],
            hqUnavailableReason: "-",
            hqUnavailableBestBytes: 0,
            hqUnavailableBestChunks: 0,
            hqUnavailableMinCandidateScale: 0,
            transfer: AlbumArtTransferDiagnosticSnapshot(
                state: transferState,
                quality: quality.label,
                receivedChunks: transferState == "receiving" ? 2 : 0,
                totalChunks: transferState == "receiving" ? 4 : 0,
                lastFailureReason: failure,
                previewRetryCount: 0,
                hqRetryCount: 0
            ),
            predictive: PredictiveAlbumArtSnapshot(
                lastAlbumArtId: "artwork-id",
                pendingHq: false,
                pendingHqId: "",
                lastSkipReason: "-",
                offerCount: 1,
                hqPrefetchScheduled: 0,
                hqPrefetchSent: 0,
                hqPrefetchSkippedCacheHit: 0,
                hqPrefetchSkippedInFlight: 0,
                hqPrefetchSkippedNotConnected: 0,
                hqPrefetchCancelledTrackChanged: 0,
                hqArrivedBeforeDisplayCount: 0,
                avgOfferToHqRequestMs: 0,
                avgOfferToHqReadyMs: 0,
                lastOfferToHqRequestMs: 0,
                lastOfferToHqReadyMs: 0
            )
        )
    }

    private func makeNowPlayingSnapshot(
        lyric: LyricDiagnostic?,
        connection: ConnectionDiagnosticSnapshot,
        artworkQuality: String,
        transferState: String,
        transferFailure: String = "-",
        hqUnavailableReason: String,
        selfHealing: SelfHealingSnapshot
    ) -> NowPlayingDiagnosticSnapshot {
        NowPlayingDiagnosticSnapshot(
            generatedAt: Date(timeIntervalSince1970: 1_723_500_000),
            title: "Song",
            artist: "Artist",
            album: "Album",
            trackId: "track",
            albumArtId: "artwork-id",
            albumArtDisplayQuality: artworkQuality,
            displayArtworkPixelWidth: artworkQuality == "placeholder" ? 0 : 600,
            displayArtworkPixelHeight: artworkQuality == "placeholder" ? 0 : 600,
            artworkEnhancementStatus: ArtworkEnhancementDebugStatus(
                enabled: false,
                displayQuality: artworkQuality == "hq" ? .hq :
                    (artworkQuality == "preview" ? .preview : .placeholder),
                lastMessage: "coverage"
            ),
            artworkCaches: [
                ArtworkCacheDiagnostic(
                    quality: "preview",
                    exists: artworkQuality != "placeholder",
                    bytes: 1_024,
                    pixelWidth: 300,
                    pixelHeight: 300,
                    isPlaceholder: false,
                    modifiedAt: Date(timeIntervalSince1970: 1_723_500_000),
                    path: "/tmp/preview"
                ),
                artworkQuality == "hq"
                    ? ArtworkCacheDiagnostic(
                        quality: "hq",
                        exists: true,
                        bytes: 8_192,
                        pixelWidth: 800,
                        pixelHeight: 800,
                        isPlaceholder: false,
                        modifiedAt: Date(timeIntervalSince1970: 1_723_500_000),
                        path: "/tmp/hq"
                    )
                    : .missing(quality: "hq"),
                .missing(quality: "enhanced")
            ],
            hqUnavailableReason: hqUnavailableReason,
            hqUnavailableBestBytes: 10_000,
            hqUnavailableBestChunks: 4,
            hqUnavailableMinCandidateScale: 2,
            albumArtTransfer: AlbumArtTransferDiagnosticSnapshot(
                state: transferState,
                quality: artworkQuality,
                receivedChunks: 1,
                totalChunks: 3,
                lastFailureReason: transferFailure,
                previewRetryCount: 1,
                hqRetryCount: 1
            ),
            predictiveAlbumArt: PredictiveAlbumArtDiagnosticSnapshot(
                lastAlbumArtId: "artwork-id",
                pendingHq: artworkQuality == "preview",
                pendingHqId: artworkQuality == "preview" ? "artwork-id" : "",
                lastSkipReason: "-",
                offerCount: 2,
                hqPrefetchScheduled: 1,
                hqPrefetchSent: 1,
                hqPrefetchSkippedCacheHit: 0,
                hqPrefetchSkippedInFlight: 0,
                hqPrefetchSkippedNotConnected: 0,
                hqPrefetchCancelledTrackChanged: 0,
                hqArrivedBeforeDisplayCount: 0,
                avgOfferToHqRequestMs: 120,
                avgOfferToHqReadyMs: 700,
                lastOfferToHqRequestMs: 110,
                lastOfferToHqReadyMs: 650
            ),
            isPlaying: true,
            positionMs: 65_000,
            durationMs: 240_000,
            currentLyric: (lyric?.lines ?? 0) > 0 ? "line" : "",
            lyricDiagnostic: lyric,
            fullLyricsLineCount: lyric?.lines ?? 0,
            isFullLyricsCurrent: (lyric?.lines ?? 0) > 0,
            isFullLyricsReceiving: transferState == "receiving",
            currentWord: CurrentWordDiagnosticSnapshot(
                lineIndex: 1,
                wordIndex: 2,
                pushCount: 10,
                dropCount: 1,
                averageUpdateIntervalMs: 120,
                lastLatencyMs: 30,
                automaticSyncEnabled: true,
                automaticCompensationMs: 20,
                manualFineTuneMs: 0,
                legacyFallbackMs: 0,
                clockBestRoundTripMs: 25,
                clockOffsetJitterMs: 3,
                clockSampleCount: 5,
                clockSyncConfident: true
            ),
            connection: connection,
            selfHealing: selfHealing
        )
    }

    private func makeFullLyricsCacheEntry(
        trackId: String,
        savedAt: Date
    ) -> FullLyricsCacheEntry {
        FullLyricsCacheEntry(
            version: FullLyricsCacheEntry.version,
            trackId: trackId,
            title: "Song",
            artist: "Artist",
            album: "Album",
            lines: [
                .init(
                    index: 0,
                    timeMs: 0,
                    durationMs: 1_000,
                    text: "line",
                    translation: "translation",
                    romanization: "romanization",
                    words: [
                        .init(id: 0, startMs: 0, durationMs: 1_000, text: "line")
                    ]
                )
            ],
            savedAt: savedAt
        )
    }

    private func makeFullLyricsCacheEntry(
        lines: [FullLyricsCacheEntry.Line]
    ) -> FullLyricsCacheEntry {
        FullLyricsCacheEntry(
            version: FullLyricsCacheEntry.version,
            trackId: "cost-test",
            title: "Song",
            artist: "Artist",
            album: "Album",
            lines: lines,
            savedAt: Date(timeIntervalSince1970: 1_723_500_000)
        )
    }

    private func loadLyricsCache(
        _ store: FullLyricsCacheStore,
        trackId: String,
        title: String,
        artist: String,
        now: Date
    ) async -> FullLyricsCacheEntry? {
        await withCheckedContinuation { continuation in
            store.load(
                trackId: trackId,
                title: title,
                artist: artist,
                now: now
            ) { entry in
                continuation.resume(returning: entry)
            }
        }
    }

    private func makePlaybackHistorySession(
        id: Int64,
        title: String
    ) -> PlaybackHistorySession {
        PlaybackHistorySession(
            sessionId: id,
            trackKey: "track-\(id)",
            title: title,
            artist: "Artist",
            album: "Album",
            artworkId: nil,
            startedAt: 1_723_500_000_000 + id,
            endedAt: 1_723_500_060_000 + id,
            listenedMs: 60_000,
            durationMs: 180_000,
            completed: false,
            skipped: false,
            countedPlay: true
        )
    }

    private func mergePlaybackHistory(
        _ store: PlaybackHistoryStore,
        sessions: [PlaybackHistorySession]
    ) async -> [PlaybackHistorySession] {
        await withCheckedContinuation { continuation in
            store.mergeSessions(sessions, onFailure: {
                XCTFail("History write failed")
                continuation.resume(returning: [])
            }) { result in
                continuation.resume(returning: result)
            }
        }
    }

    private func loadPlaybackHistorySessions(
        _ store: PlaybackHistoryStore
    ) async -> [PlaybackHistorySession] {
        await withCheckedContinuation { continuation in
            store.loadSessions { continuation.resume(returning: $0) }
        }
    }

    private func loadPlaybackSyncState(
        _ store: PlaybackHistoryStore
    ) async -> PlaybackHistorySyncState {
        await withCheckedContinuation { continuation in
            store.loadSyncState { continuation.resume(returning: $0) }
        }
    }

    private func loadPlaybackStats(
        _ store: PlaybackHistoryStore
    ) async -> [String: PlaybackStatsSnapshot] {
        await withCheckedContinuation { continuation in
            store.loadStats { continuation.resume(returning: $0) }
        }
    }

    private func clearPlaybackHistory(_ store: PlaybackHistoryStore) async {
        await withCheckedContinuation { continuation in
            store.clear { continuation.resume() }
        }
    }

    private func loadLastNowPlaying(
        _ store: LastNowPlayingSnapshotStore,
        now: Date
    ) async -> LastNowPlayingSnapshot? {
        await withCheckedContinuation { continuation in
            store.load(now: now) { continuation.resume(returning: $0) }
        }
    }

    private func readRecentAppLogs(_ store: AppLogStore) async -> String {
        await withCheckedContinuation { continuation in
            store.readRecentText { continuation.resume(returning: $0) }
        }
    }

    private func clearAppLogs(_ store: AppLogStore) async {
        await withCheckedContinuation { continuation in
            store.clear { continuation.resume() }
        }
    }

    private func clearTimelineLogs(_ store: AppLogStore) async {
        await withCheckedContinuation { continuation in
            store.clearTimeline { continuation.resume() }
        }
    }

    private func packet(
        magic: UInt8,
        kind: UInt8,
        index: Int,
        total: Int,
        payload: Data
    ) -> Data {
        var data = Data([
            magic,
            kind,
            UInt8((index >> 8) & 0xff),
            UInt8(index & 0xff),
            UInt8((total >> 8) & 0xff),
            UInt8(total & 0xff)
        ])
        data.append(payload)
        return data
    }

    private func dataFromHex(_ text: String) -> Data {
        var result = Data()
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            result.append(UInt8(text[index..<next], radix: 16) ?? 0)
            index = next
        }
        return result
    }
}

private final class AlbumArtReceiverTestDelegate: AlbumArtReceiverDelegate {
    var trackID = ""
    var commands: [(command: String, extra: [String: Any])] = []
    var onCommand: ((String, [String: Any]) -> Void)?
    var onLog: ((String) -> Void)?

    var albumArtCurrentTrackID: String { trackID }
    var albumArtCurrentTitle: String { "Test Track" }
    var albumArtConnectionStatus: String { "已连接" }
    var albumArtConnectionDisplayState: String { "connected" }
    var albumArtConnectionHealthState: String { "healthy" }
    var albumArtCharacteristicReady: Bool { true }
    var albumArtIsBusyForHqRequest: Bool { false }

    func albumArtLog(_ message: String) {
        onLog?(message)
    }

    func albumArtConsoleLog(_ message: String) {}

    func albumArtSendCommand(cmd: String, extra: [String: Any]) {
        commands.append((cmd, extra))
        onCommand?(cmd, extra)
    }

    func albumArtEffectiveHqDelay(
        _ delay: TimeInterval
    ) -> (delay: TimeInterval, deferred: Bool) {
        (delay, false)
    }

    func albumArtPublishLiveArtwork(image: UIImage, key: String, reason: String) {}
    func albumArtClearLiveArtwork(reason: String, shouldUpdate: Bool) {}
    func albumArtUpdateLiveActivity(force: Bool, reason: String) {}
}

final class SecondaryProgressTests: XCTestCase {
    private let track = "fixture-track"
    private let remote = String(repeating: "1a", count: 12)

    @MainActor private func primary(_ manager: BLETestManager, count: Int, base: String = "line") {
        manager.receiveStatusForTesting(["type":"fullLyricsStart","trackId":track,"count":count])
        for i in 0..<count {
            manager.receiveStatusForTesting(["type":"fullLyricsChunk","trackId":track,"index":i,
                "timeMs":i * 1000,"durationMs":1000,"text":"\(base)\(i)"])
        }
        manager.receiveStatusForTesting(["type":"fullLyricsEnd","trackId":track])
    }

    @MainActor private func window(_ manager: BLETestManager, text: String, generation: Int = 7) {
        for kind in ["Start","Chunk","End"] {
            manager.receiveStatusForTesting(["type":"lyricWindow" + kind,"trackId":track,
                "transferId":"w","generation":generation,"index":0,"count":1,"timeMs":0,
                "durationMs":1000,"text":text])
        }
    }

    @MainActor private func secondary(_ manager: BLETestManager, kind: String,
                                      id: String = "sec", mode: String = "translation",
                                      line: Int = 0, part: Int = 0, parts: Int = 1,
                                      items: Int = 1, text: String = "updated", reason: String = "") {
        manager.receiveStatusForTesting(["type":"lyricSecondary" + kind, "trackId":track,"mode":mode,
            "transferId":id,"itemCount":items,"lineIndex":line,"partCount":parts,"partIndex":part,
            "text":text,"reason":reason])
    }

    private func cache(confirmed: Bool = true, fingerprint: String? = nil) -> FullLyricsCacheEntry {
        let lines = [FullLyricsCacheEntry.Line(index: 0, timeMs: 0, durationMs: 1000, text: "line0",
            translation: "cached", romanization: nil, words: [])]
        let local = FullLyricsCacheEntry.localContentFingerprint(title: "Fixture", artist: "Artist", lines: lines)
        return FullLyricsCacheEntry(version: FullLyricsCacheEntry.version, trackId: track, title: "Fixture",
            artist: "Artist", album: "-", lines: lines, savedAt: Date(), fingerprint: remote,
            localContentFingerprint: fingerprint ?? local, schemaVersion: 1, expectedLineCount: 1,
            expectedTranslationLineCount: 1, expectedRomanizationLineCount: 0,
            confirmedSecondaryFingerprint: confirmed ? remote : nil)
    }

    private func metadata(_ type: String = "fullLyricsCacheMetadata", fp: String? = nil,
                          translations: Int = 1, generation: Int = 7) -> [String:Any] {
        ["type": type, "id":track, "g":generation, "fp":fp ?? remote, "sv":1,"n":1,"tc":translations,"rc":0]
    }

    @MainActor func testOnlyNegotiatedExactCurrentCacheMaySuppressSecondaryRequests() async throws {
        for source in ["confirmed", "legacy-projection", "corrupt", "unnegotiated"] {
            let manager = BLETestManager(automaticallyStartBluetooth:false)
            manager.configureLyricsForTesting(entry:cache(confirmed:source != "legacy-projection",
                fingerprint:source == "corrupt" ? "changed" : nil), negotiated:source != "unnegotiated")
            defer { manager.disconnectResponseTests() }
            let sent = expectation(description:"primary \(source)")
            var primaryCalls = 0
            var languages = [String]()
            manager.commandSenderForTesting = { cmd, payload in
                if cmd == "GET_FULL_LYRICS" {
                    primaryCalls += 1
                    let eligible = source == "confirmed" || source == "legacy-projection"
                    XCTAssertEqual(payload["fp"] as? String, eligible ? self.remote : nil)
                    sent.fulfill()
                } else if cmd == "GET_LYRIC_SECONDARY" {
                    languages.append(payload["mode"] as! String)
                }
                return true
            }
            manager.requestFullLyricsOptionalFieldsIfNeeded(displayMode:.originalTranslationRomanization)
            manager.sendGetFullLyrics()
            await fulfillment(of:[sent],timeout:2)
            window(manager,text:"in-flight window")
            manager.receiveStatusForTesting(metadata("fullLyricsNotModified",generation:6))
            XCTAssertTrue(languages.isEmpty)
            XCTAssertEqual(manager.fullLyrics.first?.text,"in-flight window")
            manager.receiveStatusForTesting(metadata("fullLyricsNotModified"))
            if source == "confirmed" || source == "legacy-projection" {
                XCTAssertEqual(manager.fullLyrics.first?.text,"line0")
                XCTAssertEqual(manager.fullLyrics.first?.translation,"cached")
                XCTAssertEqual(manager.romanizationLyricsState,.unavailable)
                manager.requestFullLyricsOptionalFieldsIfNeeded(displayMode:.original)
                manager.requestFullLyricsOptionalFieldsIfNeeded(displayMode:.originalTranslationRomanization)
                XCTAssertEqual(languages,source == "confirmed" ? [] : ["translation"])
                if source == "confirmed" { XCTAssertEqual(manager.translationLyricsState,.ready) }
            } else {
                // No validation request was made. Even a matching unsolicited
                // notification cannot authorize reuse of this document.
                XCTAssertEqual(manager.fullLyrics.first?.text,"in-flight window")
                primary(manager,count:1)
                XCTAssertEqual(languages,["translation"])
            }
            XCTAssertEqual(primaryCalls,1)
        }
    }

    @MainActor func testInFlightLyricsPreparationDoesNotRepublishAfterDisconnect() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FullLyricsCacheStore(directoryURL: directory)
        let manager = BLETestManager(automaticallyStartBluetooth: false, lyricsCacheStore: store)
        manager.configureLyricsForTesting()
        let release = DispatchSemaphore(value: 0)
        let gate = expectation(description: "preparation blocked")
        let entry = cache()
        store.save(preparing: {
            XCTAssertFalse(Thread.isMainThread)
            gate.fulfill()
            _ = release.wait(timeout: .now() + 5)
            return FullLyricsCacheStore.Record(checking: entry)
        })
        await fulfillment(of: [gate], timeout: 2)
        primary(manager, count: 120)
        XCTAssertEqual(manager.fullLyrics.count, 120)
        XCTAssertNil(manager.cachedLyricsForTesting)
        manager.disconnectResponseTests()
        release.signal()
        await manager.awaitLyricsCachePreparationForTesting()
        XCTAssertNil(manager.cachedLyricsForTesting)
        let saved: FullLyricsCacheEntry? = await withCheckedContinuation { continuation in
            store.load(trackId: track, title: "Fixture", artist: "Artist") { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(saved?.lines.count, 120)
        await withCheckedContinuation { done in
            store.onDiskQueueForTesting { done.resume() }
        }
    }

    @MainActor func testFreshMetadataCannotCertifyProvisionalContentWithMatchingCounts() async throws {
        let manager = BLETestManager(automaticallyStartBluetooth:false)
        manager.configureLyricsForTesting(entry:cache())
        defer { manager.disconnectResponseTests() }
        let sent = expectation(description:"primary")
        var requested = [String]()
        manager.commandSenderForTesting = { command, payload in
            if command == "GET_FULL_LYRICS" { sent.fulfill() }
            if command == "GET_LYRIC_SECONDARY" { requested.append(payload["mode"] as! String) }
            return true
        }
        manager.requestFullLyricsOptionalFieldsIfNeeded(displayMode:.originalTranslationRomanization)
        manager.sendGetFullLyrics()
        await fulfillment(of:[sent],timeout:2)
        let newFingerprint = String(repeating:"9a", count:12)
        manager.receiveStatusForTesting(metadata(fp:newFingerprint))
        primary(manager,count:1)
        XCTAssertEqual(manager.fullLyrics.first?.translation,"cached")
        XCTAssertEqual(manager.romanizationLyricsState,.unavailable)
        await manager.awaitLyricsCachePreparationForTesting()
        XCTAssertNotNil(manager.cachedLyricsForTesting)
        XCTAssertNil(manager.cachedLyricsForTesting?.validationDescriptor)
        XCTAssertEqual(requested,["translation"])
        for kind in ["Start","Part","End"] { secondary(manager,kind:kind) }
        XCTAssertEqual(manager.fullLyrics.first?.translation,"updated")
        await manager.awaitLyricsCachePreparationForTesting()
        let entry = try XCTUnwrap(manager.cachedLyricsForTesting)
        XCTAssertEqual(entry.validationDescriptor?.fingerprint,newFingerprint)
        XCTAssertEqual(entry.confirmedSecondaryFingerprint,newFingerprint)
        let persisted = try JSONDecoder().decode(FullLyricsCacheEntry.self, from:JSONEncoder().encode(entry))
        XCTAssertTrue(persisted.canReuseValidatedSecondary)
        XCTAssertEqual(persisted.validationDescriptor,entry.validationDescriptor)
        XCTAssertEqual(requested,["translation"])
    }

    @MainActor func testOnlyExplicitZeroSuppressesAndRemovesOldText() async {
        for invalid in [false,true] {
            let manager = BLETestManager(automaticallyStartBluetooth:false)
            manager.configureLyricsForTesting(entry:cache())
            defer { manager.disconnectResponseTests() }
            let sent = expectation(description:"primary")
            var requested = 0
            manager.commandSenderForTesting = { cmd,_ in
                if cmd == "GET_FULL_LYRICS" { sent.fulfill() }
                if cmd == "GET_LYRIC_SECONDARY" { requested += 1 }
                return true
            }
            manager.requestFullLyricsOptionalFieldsIfNeeded(displayMode:.originalTranslation)
            manager.sendGetFullLyrics()
            await fulfillment(of:[sent],timeout:2)
            var descriptor = metadata(translations:0)
            if invalid { descriptor.removeValue(forKey:"tc") }
            manager.receiveStatusForTesting(descriptor)
            primary(manager,count:1)
            XCTAssertEqual(requested,invalid ? 1 : 0)
            if invalid {
                secondary(manager,kind:"Unavailable",reason:"not available")
            }
            XCTAssertEqual(manager.translationLyricsState,.unavailable)
            XCTAssertNil(manager.fullLyrics.first?.translation)
            await manager.awaitLyricsCachePreparationForTesting()
            XCTAssertNotNil(manager.cachedLyricsForTesting)
            XCTAssertNil(manager.cachedLyricsForTesting?.lines.first?.translation)
        }
    }

    func testMalformedCountsCannotMasqueradeAsVerifiedZero() {
        for value in [NSNull(),false,"invalid",-1,0.5,2] as [Any] {
            var response = metadata()
            response["rc"] = value
            XCTAssertNil(FullLyricsCacheValidationDescriptor(object:response,trackId:track,
                currentTrackId:track,generation:7,currentGeneration:7))
        }
    }

    @MainActor func testDisconnectBeforeDelayedFullRequestCancelsOldIdentityAndLateValidation() async throws {
        let manager = BLETestManager(automaticallyStartBluetooth:false)
        manager.configureLyricsForTesting(entry:cache())
        var commands = [String]()
        manager.commandSenderForTesting = { cmd,_ in commands.append(cmd); return true }
        manager.requestFullLyricsOptionalFieldsIfNeeded(displayMode:.originalTranslation)
        manager.sendGetFullLyrics()
        manager.disconnectResponseTests()
        manager.configureLyricsForTesting(entry:cache())
        defer { manager.disconnectResponseTests() }
        manager.receiveStatusForTesting(metadata("fullLyricsNotModified"))
        try await Task.sleep(nanoseconds:100_000_000)
        XCTAssertTrue(commands.isEmpty)
        XCTAssertNotEqual(manager.translationLyricsState,.ready)
        primary(manager,count:1,base:"changed")
        XCTAssertEqual(commands,["GET_LYRIC_SECONDARY"])
        XCTAssertNil(manager.fullLyrics.first?.translation)
    }

    @MainActor func testEarlyDemandWaitsForFinalAndLateWindowCannotReplaceOrDowngradeIt() {
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureLyricsForTesting()
        defer { manager.disconnectResponseTests() }
        var requests = [String]()
        manager.commandSenderForTesting = { name, payload in
            if name == "GET_LYRIC_SECONDARY" { requests.append(payload["mode"] as! String) }
            return true
        }
        manager.requestFullLyricsOptionalFieldsIfNeeded(displayMode: .originalTranslationRomanization)
        window(manager, text: "provisional")
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(manager.translationLyricsState, .waitingForDocument)
        manager.requestFullLyricsOptionalFieldsIfNeeded(displayMode: .originalRomanization)
        primary(manager, count: 5)
        XCTAssertEqual(requests, ["romanization"])
        window(manager, text: "cannot overwrite", generation: 6)
        window(manager, text: "cannot overwrite")
        XCTAssertEqual(manager.fullLyrics.count, 5)
        XCTAssertEqual(manager.fullLyrics.first?.text, "line0")
        XCTAssertEqual(manager.mediaLoadingState.lyric, .ready(lineCount: 5))
        manager.requestFullLyricsOptionalFieldsIfNeeded(displayMode: .originalTranslationRomanization)
        XCTAssertEqual(manager.translationLyricsState, .queued)
        manager.requestFullLyricsOptionalFieldsIfNeeded(displayMode: .original)
        secondary(manager, kind:"Unavailable", mode:"romanization", reason:"busy")
        XCTAssertEqual(manager.translationLyricsState, .idle)
        XCTAssertEqual(manager.romanizationLyricsState, .idle)
        XCTAssertEqual(requests, ["romanization"])
    }

    @MainActor func test360PartsRequireOneIdleTimerAndAtMostTenGeometryFreeUpdates() {
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureLyricsForTesting()
        defer { manager.disconnectResponseTests() }
        manager.commandSenderForTesting = { _,_ in true }
        manager.requestFullLyricsOptionalFieldsIfNeeded(displayMode: .originalTranslation)
        primary(manager, count: 120)
        secondary(manager, kind:"Start", items:120)
        let document = manager.lyricsStore.documentRevision
        let layout = manager.lyricsStore.layoutRevision
        for line in 0..<120 {
            for part in [2,2,1,0] {
                secondary(manager, kind:"Part", line:line, part:part, parts:3, text:"\(line).\(part) ")
            }
        }
        XCTAssertEqual(manager.secondaryProgressForTesting,361)
        XCTAssertEqual(manager.secondaryIdleSchedulesForTesting,1)
        XCTAssertEqual(manager.lyricsStore.documentRevision - document,10)
        XCTAssertEqual(manager.lyricsStore.layoutRevision,layout)
        XCTAssertEqual(manager.translationLyricsState,.receiving(completed:120,total:120))
        XCTAssertTrue(manager.fullLyrics.allSatisfy { $0.translation == nil })
        secondary(manager, kind:"End")
        XCTAssertEqual(manager.translationLyricsState,.ready)
        XCTAssertEqual(manager.lyricsStore.layoutRevision,layout + 1)
        for i in 0..<120 {
            XCTAssertEqual(manager.fullLyrics[i].translation, "\(i).0 \(i).1 \(i).2")
        }
    }

    @MainActor func testBusyRetryIsBoundedAndFailureTapBelongsToOneLanguageAndAttempt() async throws {
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureLyricsForTesting()
        defer { manager.disconnectResponseTests() }
        var requests = [String]()
        manager.commandSenderForTesting = { name, payload in
            if name == "GET_LYRIC_SECONDARY" { requests.append(payload["mode"] as! String) }
            return true
        }
        primary(manager,count:1)
        manager.requestFullLyricsOptionalFieldsIfNeeded(displayMode:.originalTranslationRomanization)
        secondary(manager,kind:"Unavailable",reason:"busy")
        XCTAssertEqual(manager.translationLyricsState,.retrying)
        secondary(manager,kind:"Unavailable",mode:"romanization",reason:"not available")
        XCTAssertEqual(manager.romanizationLyricsState,.unavailable)
        try await Task.sleep(nanoseconds: 520_000_000)
        XCTAssertEqual(requests, ["translation","romanization","translation"])
        secondary(manager,kind:"Unavailable",reason:"lyrics loading")
        guard case .failed(_, let attempt) = manager.translationLyricsState else { return XCTFail("not failed") }
        manager.requestFullLyricsOptionalFieldsIfNeeded(displayMode:.originalTranslationRomanization)
        manager.retryLyricSecondary(.romanization,attempt:attempt)
        XCTAssertEqual(requests.count, 3)
        manager.retryLyricSecondary(.translation,attempt:attempt)
        manager.retryLyricSecondary(.translation,attempt:attempt)
        secondary(manager,kind:"Unavailable",reason:"part exceeds MTU")
        manager.retryLyricSecondary(.translation,attempt:attempt)
        XCTAssertEqual(requests.count,4)
        XCTAssertEqual(requests.last,"translation")
    }

    @MainActor func testHidingOrDisconnectingRevokesDeferredRetry() async throws {
        for hide in [true,false] {
            let manager = BLETestManager(automaticallyStartBluetooth:false)
            manager.configureLyricsForTesting()
            defer { manager.disconnectResponseTests() }
            var commands = 0
            manager.commandSenderForTesting = { _,_ in commands += 1; return false }
            manager.requestTranslationForTesting()
            XCTAssertEqual(manager.translationLyricsState,.retrying)
            if hide { manager.requestFullLyricsOptionalFieldsIfNeeded(displayMode:.original) }
            else { manager.disconnectResponseTests() }
            try await Task.sleep(nanoseconds:500_000_000)
            XCTAssertEqual(commands,1)
            XCTAssertEqual(manager.translationLyricsState,.idle)
        }
    }


    func testStartIdleAndAbsoluteBoundaries() {
        for delta in [-1, 0, 1] as [Int64] {
            var start = SecondaryProgressDeadline(started: 0)
            XCTAssertEqual(start.progress(at: 3000 + delta), delta < 0)
            var idle = SecondaryProgressDeadline(started: 0)
            XCTAssertTrue(idle.progress(at: 500))
            XCTAssertEqual(idle.progress(at: 3500 + delta), delta < 0)
            var absolute = SecondaryProgressDeadline(started: 0)
            for n in 1...9 { XCTAssertTrue(absolute.progress(at: Int64(n * 1000))) }
            XCTAssertEqual(absolute.progress(at: 10000 + delta), delta < 0)
        }
    }

    @MainActor func testBothSecondaryModesReassembleReverseOrderOnce() {
        for mode in ["translation", "romanization"] {
            let manager = BLETestManager(automaticallyStartBluetooth: false)
            manager.configureResponseTests()
            defer { manager.disconnectResponseTests() }
            manager.commandSenderForTesting = { _, _ in true }
            manager.requestTranslationForTesting(romanization: mode == "romanization")
            let pieces = ["在海边看星空在海边看", "星空在海边看星空在海", "边看星空"]
            func frame(_ kind: String, _ index: Int = 0, id: String = "01234567") {
                manager.receiveStatusForTesting(["type": "lyricSecondary" + kind,
                    "trackId": "fixture-track", "mode": mode, "transferId": id,
                    "lineIndex": 0, "partCount": 3, "partIndex": index,
                    "text": pieces[index], "itemCount": 1])
            }
            frame("Start")
            frame("Part", 2, id: "wrong")
            frame("Start")
            for n in [2, 2, 1, 0] { frame("Part", n) }
            frame("End")
            frame("End")
            XCTAssertEqual(manager.secondaryProgressForTesting, 4)
            let line = manager.fullLyrics.first
            XCTAssertEqual(mode == "translation" ? line?.translation : line?.romanization, pieces.joined())
        }
    }

    @MainActor func testTotalDeadlineRejectsLateStartAndConflictingRetryDoesNotLoop() async throws {
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureResponseTests()
        defer { manager.disconnectResponseTests() }
        var requests = 0
        let retried = expectation(description: "absolute deadline triggered retry")
        manager.commandSenderForTesting = { command, _ in
            if command == "GET_LYRIC_SECONDARY" {
                requests += 1
                if requests == 2 { retried.fulfill() }
            }
            return true
        }
        func send(_ type: String, _ id: String, part: Int = 0, text: String = "first") {
            manager.receiveStatusForTesting(["type": "lyricSecondary" + type,
                "trackId": "fixture-track", "mode": "translation", "transferId": id,
                "lineIndex": 0, "partCount": 20, "partIndex": part,
                "text": text, "itemCount": 1])
        }
        manager.requestTranslationForTesting()
        send("Start", "old")
        for part in 0..<9 {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            XCTAssertEqual(requests, 1)
            send("Part", "old", part: part)
        }
        await fulfillment(of: [retried], timeout: 2.6)
        let revision = manager.secondaryProgressForTesting
        send("Start", "old")
        XCTAssertEqual(manager.secondaryProgressForTesting, revision)
        send("Start", "new")
        send("Part", "new")
        XCTAssertEqual(manager.secondaryProgressForTesting, revision + 2)
        send("Part", "new", text: "conflict")
        send("End", "new")
        try await Task.sleep(nanoseconds: 650_000_000)
        XCTAssertEqual(requests, 2)
        XCTAssertNil(manager.fullLyrics.first?.translation)
    }

    @MainActor func testDuplicateStartAndPartDoNotExtendIdle() {
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureResponseTests()
        defer { manager.disconnectResponseTests() }
        manager.commandSenderForTesting = { _, _ in true }
        manager.requestTranslationForTesting()
        func frame(_ type: String, _ index: Int = 0) {
            manager.receiveStatusForTesting(["type": "lyricSecondary" + type,
                "trackId": "fixture-track", "mode": "translation", "transferId": "first",
                "lineIndex": 0, "partCount": 2, "partIndex": index,
                "text": index == 0 ? "测试" : "翻译", "itemCount": 1])
        }
        frame("Start")
        frame("Part")
        let revision = manager.secondaryProgressForTesting
        XCTAssertGreaterThanOrEqual(revision, 2)
        frame("Start")
        frame("Part")
        XCTAssertEqual(manager.secondaryProgressForTesting, revision)
        frame("Part", 1)
        frame("End")
        XCTAssertEqual(manager.fullLyrics.first?.translation, "测试翻译")
        frame("Start")
        XCTAssertEqual(manager.secondaryProgressForTesting, revision + 1)
    }
}

final class HistoryPreviewTests: XCTestCase {
    @MainActor func testSony185PreviewFixture() async throws {
        let frames = #"""
{"type":"historyPayloadStart","requestId":"history-head-ABCD1234","responseType":"playHistoryPage","size":315,"chunks":5}
{"type":"historyPayloadChunk","requestId":"history-head-ABCD1234","index":0,"data":"eyJ0eXBlIjoicGxheUhpc3RvcnlQYWdlIiwicmVxdWVzdElkIjoiaGlzdG9yeS1oZWFkLUFCQ0QxMjM0IiwiaXRlbXMiOlt7"}
{"type":"historyPayloadChunk","requestId":"history-head-ABCD1234","index":1,"data":"InNlc3Npb25JZCI6MjAwMCwidHJhY2tLZXkiOiJmaXh0dXJlIiwidGl0bGUiOiLlpI\/ml6Xwn461IFwvIOa1i+ivlSIs"}
{"type":"historyPayloadChunk","requestId":"history-head-ABCD1234","index":2,"data":"ImFydGlzdCI6IkEiLCJhbGJ1bSI6IkIiLCJhcnR3b3JrSWQiOm51bGwsInN0YXJ0ZWRBdCI6MTIzLCJlbmRlZEF0IjpudWxs"}
{"type":"historyPayloadChunk","requestId":"history-head-ABCD1234","index":3,"data":"LCJsaXN0ZW5lZE1zIjoxMDAwLCJkdXJhdGlvbk1zIjoxOTAwMDAsImNvdW50ZWRQbGF5Ijp0cnVlfV0sImhhc01vcmUiOnRy"}
{"type":"historyPayloadChunk","requestId":"history-head-ABCD1234","index":4,"data":"dWUsIm5leHRCZWZvcmVTZXNzaW9uSWQiOjIwMDB9"}
{"type":"historyPayloadEnd","requestId":"history-head-ABCD1234","responseType":"playHistoryPage"}
"""#.split(separator: "\n")
        for scenario in ["valid", "missing", "conflict", "wrongType"] {
            await withCheckedContinuation { done in PlaybackHistoryStore.shared.clear { done.resume() } }
            let manager = BLETestManager(automaticallyStartBluetooth: false)
            manager.configureResponseTests()
            defer { manager.disconnectResponseTests() }
            manager.historyHeadIDForTesting = "history-head-ABCD1234"
            let since = expectation(description: "exactly one fallback")
            manager.commandSenderForTesting = { cmd, args in
                if cmd == "GET_PLAY_HISTORY_SINCE" {
                    XCTAssertEqual(args["afterSessionId"] as? Int64, 0)
                    since.fulfill()
                }
                return true
            }
            manager.syncPlaybackHistory(previewFirst: true)
            for (index, frame) in frames.enumerated() {
                var packet = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any])
                if index == 1 && scenario == "missing" { continue }
                if index == frames.count - 1 && scenario == "wrongType" { packet["responseType"] = "playStats" }
                manager.receiveStatusForTesting(packet)
                if index == 1 {
                    if scenario == "conflict" { packet["data"] = "AA==" }
                    manager.receiveStatusForTesting(packet)
                }
            }
            await fulfillment(of: [since], timeout: 3)
            if scenario == "valid" {
                let row = try XCTUnwrap(manager.playbackHistorySessions.first)
                XCTAssertEqual(row.title, "夏日🎵 / 测试")
                XCTAssertNil(row.endedAt)
                XCTAssertNil(row.artworkId)
            } else { XCTAssertTrue(manager.playbackHistorySessions.isEmpty) }
        }
    }

    @MainActor
    func testHistoryVisibility() async throws {
        let store = PlaybackHistoryStore.shared
        await withCheckedContinuation { done in store.clear { done.resume() } }
        let manager = BLETestManager(automaticallyStartBluetooth: false)
        manager.configureResponseTests()
        defer { manager.disconnectResponseTests() }
        let finished = expectation(description:"statistics started")
        let total = 2000
        var pages = 0
        var firstPage: Int?
        var firstWeek: Int?
        var publishes = 0
        let now = Date()
        let cal = Calendar.current
        let start = cal.date(byAdding:.day,value:-6,to:cal.startOfDay(for:now))!
        let week = Int64(start.timeIntervalSince1970*1000)
        let startMs = ProcessInfo.processInfo.systemUptime
        let sub = manager.$playbackHistorySessions.sink { rows in
            guard !rows.isEmpty else {return}
            publishes += 1
            let visible = rows.filter { $0.startedAt >= week }
            if firstPage == nil { firstPage = pages }
            if !visible.isEmpty && firstWeek == nil { firstWeek = pages }
            print("PROBE pages=\(pages) count=\(rows.count) matchingWeek=\(visible.count) newest=\(rows.first?.sessionId ?? -1)")
        }
        manager.commandSenderForTesting = { cmd, args in
            if cmd == "GET_PLAY_STATS" { finished.fulfill() }
            if cmd == "GET_PLAY_HISTORY_PAGE", let id = args["requestId"] as? String {
                XCTAssertNil(args["beforeSessionId"])
                let rows: [[String: Any]] = (1981...2000).reversed().map {
                    ["sessionId": $0, "startedAt": week + 100, "title": "预览"]
                }
                DispatchQueue.main.async { [weak manager] in
                    manager?.receiveStatusForTesting(["type": "playHistoryPage", "requestId": id,
                        "items": rows, "hasMore": true, "nextBeforeSessionId": 1981])
                }
                return true
            }
            guard cmd == "GET_PLAY_HISTORY_SINCE",
                  let cursor = args["afterSessionId"] as? Int64,
                  let id = args["requestId"] as? String else {return true}
            let offset = Int(cursor)
            guard offset == pages * 20, offset < total else { XCTFail("unexpected cursor"); return false }
            pages += 1
            let end = min(offset+20,total)
            let rows: [[String:Any]] = (offset..<end).map { k in
                // Twenty plays per day. Final 140 records are in this seven-day range.
                let date = cal.date(byAdding:.day,value:k/20-99,to:cal.startOfDay(for:now))!
                let stamp = Int64(date.timeIntervalSince1970*1000)+Int64(k%20)*240000
                return ["sessionId":k+1,"trackKey":"test-\(k)","title":"测试歌曲","artist":"测试歌手","album":"专辑","startedAt":stamp,"endedAt":stamp+210000,"listenedMs":210000,"durationMs":216000,"countedPlay":true]
            }
            DispatchQueue.main.async { [weak manager] in
                manager?.receiveStatusForTesting(["type":"playHistorySince","requestId":id,
                    "items":rows,"hasMore":end<total,"lastSessionId":end])
            }
            return true
        }
        manager.syncPlaybackHistory(previewFirst: true)
        await fulfillment(of:[finished],timeout:20)
        sub.cancel()
        print("PROBE history pages=\(pages) published=\(publishes) firstBatch=\(firstPage ?? -1) firstWeek=\(firstWeek ?? -1) timeNoRadioMs=\(Int((ProcessInfo.processInfo.systemUptime-startMs)*1000))")
        XCTAssertEqual(firstPage,0)
        XCTAssertEqual(firstWeek,0)
        XCTAssertEqual(pages, 100)
        XCTAssertEqual(manager.playbackHistorySessions.filter { $0.startedAt >= week }.count, 140)
        XCTAssertEqual(manager.playbackHistorySessions.first?.sessionId,2000)
    }
}

final class ArtworkValidationLoaderTests: XCTestCase {
    // Lookups, decoding and writes send callbacks to main from the serial I/O queue.
    // A callback can enqueue another I/O operation, so drain each stage separately.
    @MainActor private func drainArtworkIO() async {
        let drained = expectation(description: "artwork I/O callbacks delivered")
        ArtworkImageCache.shared.performIO {
            DispatchQueue.main.async { drained.fulfill() }
        }
        await fulfillment(of: [drained], timeout: 10)
    }

    @MainActor func testWriteDeleteAndUnrelatedEvictionDuringPendingLookup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let delegate = AlbumArtReceiverTestDelegate()
        let receiver = AlbumArtReceiver(delegate: delegate, cacheDirectory: root)
        let id = "lookup-\(UUID().uuidString)"
        delegate.trackID = id
        defer {
            receiver.clearCurrentIdentity(reason: "fixture")
            try? FileManager.default.removeItem(at: root)
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 610, height: 610), format: format).image {
            UIColor.blue.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 305, height: 610))
            UIColor.orange.setFill()
            $0.fill(CGRect(x: 305, y: 0, width: 305, height: 610))
        }
        func stallIO() async -> DispatchSemaphore {
            let started = expectation(description: "IO held")
            let release = DispatchSemaphore(value: 0)
            ArtworkImageCache.shared.performIO {
                started.fulfill()
                _ = release.wait(timeout: .now() + 6)
            }
            await fulfillment(of: [started], timeout: 3)
            return release
        }
        let write = await stallIO()
        receiver.handleIdentity(id: id)
        receiver.handleOffer(id: id)
        receiver.replaceFixtureArtwork(id: id, image: image)
        for _ in 0..<100 { receiver.handleOffer(id: id) }
        receiver.replaceFixtureArtwork(id: "unrelated", image: nil)
        XCTAssertEqual(receiver.validationReads, 2)
        write.signal()
        await drainArtworkIO()
        XCTAssertEqual(receiver.artworkDisplayQuality, .hq)
        XCTAssertEqual(receiver.albumArtImage?.pixelWidth, 610)
        XCTAssertEqual(delegate.commands.filter { $0.command == "ALBUM_ART_REQUEST" }.count, 1)
        XCTAssertFalse(delegate.commands.contains { $0.command == "ALBUM_ART_SKIP" })
        receiver.clearCurrentIdentity(reason: "fixture")
        delegate.commands.removeAll()
        let deletion = await stallIO()
        receiver.handleIdentity(id: id)
        receiver.handleOffer(id: id)
        receiver.replaceFixtureArtwork(id: id, image: nil)
        receiver.handleOffer(id: id)
        deletion.signal()
        await drainArtworkIO()
        XCTAssertNil(receiver.albumArtImage)
        XCTAssertEqual(receiver.artworkDisplayQuality, .placeholder)
        XCTAssertFalse(delegate.commands.contains { $0.command == "ALBUM_ART_SKIP" })
        XCTAssertEqual(delegate.commands.filter { $0.command == "ALBUM_ART_REQUEST" }.count, 1)
    }

    @MainActor func testCancelledLookupAndStalledPreviewMetadataCannotReplaceCurrentArtwork() async throws {
        let delegate = AlbumArtReceiverTestDelegate()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let receiver = AlbumArtReceiver(delegate: delegate, cacheDirectory: root)
        let old = UUID().uuidString
        let id = UUID().uuidString
        defer {
            receiver.clearCurrentIdentity(reason: "test cleanup")
            try? FileManager.default.removeItem(at: root)
        }
        let release = DispatchSemaphore(value: 0)
        let entered = expectation(description: "disk is stalled")
        ArtworkImageCache.shared.performIO {
            entered.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
        }
        await fulfillment(of: [entered], timeout: 3)
        delegate.trackID = old
        receiver.handleIdentity(id: old)
        receiver.handleOffer(id: old)
        XCTAssertEqual(receiver.validationReads, 1)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        delegate.trackID = id
        receiver.handleIdentity(id: id)
        receiver.handleOffer(id: id)
        XCTAssertEqual(receiver.validationReads, 2)
        XCTAssertTrue(delegate.commands.isEmpty)
        release.signal()
        await drainArtworkIO()
        let requests = delegate.commands.filter { $0.command == "ALBUM_ART_REQUEST" }
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.extra["id"] as? String, id)
        XCTAssertEqual(requests.first?.extra["quality"] as? String, "preview")
        XCTAssertFalse(delegate.commands.contains { $0.extra["id"] as? String == old })

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 420, height: 420), format: format)
            .image { renderer in
                UIColor.green.setFill()
                renderer.fill(CGRect(x: 0, y: 0, width: 210, height: 420))
                UIColor.blue.setFill()
                renderer.fill(CGRect(x: 210, y: 0, width: 210, height: 420))
            }
        let data = try XCTUnwrap(image.jpegData(compressionQuality: 0.85))
        func send(_ quality: String) {
            receiver.handleLegacyStart(id: id, quality: quality, size: data.count, chunks: 1)
            receiver.handleLegacyChunk(id: id, quality: quality, index: 0, base64: data.base64EncodedString())
            receiver.handleLegacyEnd(id: id, quality: quality)
        }
        var events: [String] = []
        delegate.onLog = { events.append($0) }
        send("preview")
        await drainArtworkIO() // Decode and enqueue the disk write.
        XCTAssertEqual(receiver.artworkDisplayQuality, .preview, events.joined(separator: "\n"))
        await drainArtworkIO() // Observe the write result before submitting HQ.
        XCTAssertEqual(events.filter { $0.contains("saved id=\(id) quality=preview") }.count, 1,
                       events.joined(separator: "\n"))
        events.removeAll()
        send("hq")
        await drainArtworkIO()
        XCTAssertEqual(events.filter { $0.contains("no visual upgrade") }.count, 1,
                       events.joined(separator: "\n"))
        XCTAssertEqual(receiver.artworkDisplayQuality, .preview)
    }


    @MainActor
    func testRoundTrip() async throws {
        let delegate = AlbumArtReceiverTestDelegate()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let receiver = AlbumArtReceiver(delegate: delegate, cacheDirectory: root)
        receiver.reuseRecentChecks = true
        var now: TimeInterval = 10
        receiver.validationClock = { now }
        let id = "audit-" + UUID().uuidString
        delegate.trackID = id
        receiver.handleIdentity(id:id)
        defer { receiver.clearCurrentIdentity(reason:"audit") }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size:CGSize(width: 780, height: 780),format:format).image { c in
            UIColor.systemPurple.setFill()
            c.fill(CGRect(x:0,y:0,width:390,height:780))
            UIColor.systemOrange.setFill()
            c.fill(CGRect(x:390,y:0,width:390,height:780))
        }
        let data = try XCTUnwrap(image.jpegData(compressionQuality:0.8))
        let saved = expectation(description: "saved")
        delegate.onLog = { line in
            if line.contains("[AlbumArtCache] saved id=\(id) quality=hq") {
                print("PROBE saved",line)
                saved.fulfill()
            }
        }
        receiver.handleLegacyStart(id:id,quality:"hq",size:data.count,chunks:1)
        receiver.handleLegacyChunk(id:id,quality:"hq",index:0,base64:data.base64EncodedString())
        receiver.handleLegacyEnd(id:id,quality:"hq")
        await fulfillment(of:[saved],timeout:5)
        for n in 1...8 {
            if n == 5 || n == 6 { now += 30 }
            if n <= 5 {
                delegate.trackID = "fixture-b"
                receiver.handleIdentity(id:delegate.trackID)
                delegate.trackID = id
            } else if n == 7 {
                receiver.resetForReconnect(reason: "new session")
            } else if n == 8 {
                // A smaller replacement under the same ID invalidates a recent HQ success.
                let replacement = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 300),
                    format: format).image { _ in image.draw(in: CGRect(x: 0, y: 0, width: 300, height: 300)) }
                let replaced = expectation(description: "same ID replacement")
                delegate.onLog = { if $0.contains("[AlbumArtCache] saved id=\(id) quality=hq") { replaced.fulfill() } }
                receiver.replaceFixtureArtwork(id: id, image: replacement)
                await fulfillment(of: [replaced], timeout: 4)
            }
            delegate.commands.removeAll()
            let command = expectation(description:"request or skip")
            var emitted = false
            delegate.onCommand = { cmd, extra in
                guard !emitted, extra["id"] as? String == id else { return }
                emitted = true
                print("PROBE round=\(n) command=\(cmd) quality=\(extra["quality"] ?? "-") force=\(extra["forceRefresh"] ?? false)")
                command.fulfill()
            }
            let reads = receiver.validationReads
            receiver.handleIdentity(id:id)
            receiver.handleOffer(id:id)
            XCTAssertEqual(receiver.validationReads, reads + 1)
            await fulfillment(of:[command],timeout:4)
            XCTAssertEqual(receiver.artworkDisplayQuality, .hq)
            if (2...4).contains(n) {
                XCTAssertTrue(delegate.commands.contains { $0.command == "ALBUM_ART_SKIP" })
                XCTAssertFalse(delegate.commands.contains { $0.command == "ALBUM_ART_REQUEST" })
                continue
            }
            XCTAssertTrue(delegate.commands.contains { $0.command == "ALBUM_ART_REQUEST" && ($0.extra["forceRefresh"] as? Bool) == true })
            if n == 8 {
                delegate.commands.removeAll()
                XCTAssertTrue(receiver.forceRefreshCurrentAlbumArt())
                XCTAssertTrue(delegate.commands.contains { $0.command == "ALBUM_ART_REQUEST" &&
                    ($0.extra["forceRefresh"] as? Bool) == true })
                break
            }
            let preview = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 390, height: 390),
                format: format).image { _ in image.draw(in: CGRect(x: 0, y: 0, width: 390, height: 390)) }
                .jpegData(compressionQuality: 0.8))
            let previewSaved = expectation(description: "preview")
            delegate.onLog = { if $0.contains("[AlbumArtCache] saved id=\(id) quality=preview") { previewSaved.fulfill() } }
            receiver.handleLegacyStart(id:id,quality:"preview",size:preview.count,chunks:1)
            receiver.handleLegacyChunk(id:id,quality:"preview",index:0,base64:preview.base64EncodedString())
            receiver.handleLegacyEnd(id:id,quality:"preview")
            await fulfillment(of:[previewSaved],timeout:5)
            delegate.onCommand = nil
            let again = expectation(description:"saved again")
            delegate.onLog = { if $0.contains("[AlbumArtCache] saved id=\(id) quality=hq") { again.fulfill() } }
            receiver.handleLegacyStart(id:id,quality:"hq",size:data.count,chunks:1)
            receiver.handleLegacyChunk(id:id,quality:"hq",index:0,base64:data.base64EncodedString())
            receiver.handleLegacyEnd(id:id,quality:"hq")
            await fulfillment(of:[again],timeout:5)
        }
    }
}


final class OriginalArtworkStoreTests: XCTestCase {
    func testLookupRatioIsSampledWithoutRescanning() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = OriginalArtworkStore(directory: dir)
        let key = String(repeating: "a", count: 64)
        for index in 1...128 {
            let rate = store.record(key, hit: index <= 32)
            if index == 64 { XCTAssertEqual(rate, 0.5) }
            else if index == 128 { XCTAssertEqual(rate, 0.25) }
            else { XCTAssertNil(rate) }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    func testExactLimitsAndReplacementDuringCollection() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let id = String(repeating: "d", count: 64)
        let file = dir.appendingPathComponent(id + ".jpg")
        try Data([1, 2, 3]).write(to: file)
        let exact = OriginalArtworkStore(directory: dir, maxIDs: 1, maxBytes: 3)
        XCTAssertFalse(try exact.audit(allowDeletion: true, recoverable: { _ in true }, protected: { _ in false }).over)
        let over = OriginalArtworkStore(directory: dir, maxIDs: 1, maxBytes: 2)
        var replaced = false
        let result = try over.audit(allowDeletion: true, recoverable: { _ in true }, protected: { _ in
            if !replaced {
                replaced = true
                try? Data([4, 5, 6, 7]).write(to: file, options: .atomic)
            }
            return false
        })
        XCTAssertEqual(result.removed, 0)
        XCTAssertTrue(result.over)
        XCTAssertEqual(result.bytes, 4)
        XCTAssertEqual(try Data(contentsOf: file), Data([4, 5, 6, 7]))
    }

    func testProtectionLimitsAndPartialFailure() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let ids = ["a","b","c"].map { String(repeating: $0, count: 64) }
        func put(_ name: String) throws {
            let url = dir.appendingPathComponent(name)
            try Data([1, 2, 3]).write(to: url)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: url.path)
        }
        for id in ids { try put(id + "_hq.jpg"); try put(id + "_hq.json") }
        try put("unknown")
        try put(ids[0] + "_enhanced.jpg")
        try fm.createSymbolicLink(at: dir.appendingPathComponent(ids[1] + "_preview.jpg"),
                                  withDestinationURL: dir.appendingPathComponent("unknown"))
        let store = OriginalArtworkStore(directory: dir, maxIDs: 2, maxBytes: 12)
        let report = try store.audit()
        XCTAssertTrue(report.over)
        XCTAssertEqual(report.bytes, 18)
        XCTAssertEqual(report.removed, 0)
        XCTAssertEqual(try store.audit(allowDeletion: true).removed, 0)
        let partial = try store.audit(allowDeletion: true, batch: 1, recoverable: { _ in true },
            protected: { $0 == ids[0] }, remove: { url in
                if url.pathExtension == "json" { throw CocoaError(.fileWriteUnknown) }
                try fm.removeItem(at: url)
            })
        XCTAssertEqual(partial.failures, 1)
        XCTAssertEqual(try OriginalArtworkStore(directory: dir).audit().bytes, partial.bytes)
        let result = try store.audit(allowDeletion: true, recoverable: { _ in true }, protected: { $0 == ids[0] })
        XCTAssertFalse(result.over)
        XCTAssertEqual(result.count, 1)
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent(ids[0] + "_hq.jpg").path))
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent(ids[1] + "_preview.jpg").path))
    }
}

// Frozen pre-optimization implementation for paired CPU and exact-output tests.
private enum BaselineKaraokeResolver {
    static func resolve(
        text: String,
        words: [LyricWord],
        positionMs: Int64?,
        fallbackProgress: Double,
        lookAheadMs: Int64 = 0
    ) -> KaraokeHighlightResult {
        let characters = Array(text)
        let count = characters.count
        guard count > 0 else {
            return KaraokeHighlightResult(
                highlightedText: "",
                remainingText: "",
                highlightedCharacterCount: 0,
                highlightedCharacterProgress: 0,
                totalCharacterCount: 0
            )
        }
        let highlightProgress: Double
        if let positionMs, !words.isEmpty {
            highlightProgress = wordHighlightProgress(
                textCharacters: characters,
                words: words,
                positionMs: positionMs + max(lookAheadMs, 0)
            )
        } else {
            let boundedProgress = min(max(fallbackProgress, 0), 1)
            highlightProgress = Double(count) * boundedProgress
        }
        let boundedHighlightProgress = min(max(highlightProgress, 0), Double(count))
        let highlightCount = Int(boundedHighlightProgress.rounded(.down))
        return KaraokeHighlightResult(
            highlightedText: String(characters.prefix(highlightCount)),
            remainingText: String(characters.dropFirst(highlightCount)),
            highlightedCharacterCount: highlightCount,
            highlightedCharacterProgress: boundedHighlightProgress,
            totalCharacterCount: count
        )
    }

    private static func wordHighlightProgress(
        textCharacters: [Character],
        words: [LyricWord],
        positionMs: Int64
    ) -> Double {
        var searchStart = 0
        var completedEnd = 0
        for word in words {
            let wordCharacters = Array(word.text)
            guard !wordCharacters.isEmpty else { continue }
            let wordStart = find(
                wordCharacters,
                in: textCharacters,
                startingAt: searchStart
            ) ?? min(searchStart, textCharacters.count)
            let wordEnd = min(wordStart + wordCharacters.count, textCharacters.count)
            guard positionMs >= word.startMs else {
                return Double(min(completedEnd, textCharacters.count))
            }
            let durationMs = max(word.durationMs, 1)
            let elapsedMs = positionMs - word.startMs
            if elapsedMs < durationMs {
                let fraction = min(max(Double(elapsedMs) / Double(durationMs), 0), 1)
                let partialProgress = Double(wordStart) +
                    Double(max(wordEnd - wordStart, 0)) * fraction
                return min(
                    max(partialProgress, Double(completedEnd)),
                    Double(textCharacters.count)
                )
            }
            completedEnd = max(completedEnd, wordEnd)
            searchStart = wordEnd
        }
        return Double(textCharacters.count)
    }

    private static func find(
        _ needle: [Character],
        in haystack: [Character],
        startingAt start: Int
    ) -> Int? {
        guard !needle.isEmpty,
              start < haystack.count,
              needle.count <= haystack.count else { return nil }
        let lastStart = haystack.count - needle.count
        guard start <= lastStart else { return nil }
        for index in start...lastStart {
            if haystack[index..<(index + needle.count)].elementsEqual(needle) {
                return index
            }
        }
        return nil
    }
}
