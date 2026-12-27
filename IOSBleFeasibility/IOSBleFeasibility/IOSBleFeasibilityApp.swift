import SwiftUI

@main
struct IOSBleFeasibilityApp: App {
    @ObservedObject private var preferences = PreferencesStore.shared

    init() {
        MetricDiagnosticsSubscriber.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            appContent
                .environment(\.locale, preferences.appLanguage.locale)
        }
    }

    @ViewBuilder
    private var appContent: some View {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--lyrics-reading-ui-test") {
            LyricsReadingUITestHost()
        } else if ProcessInfo.processInfo.arguments.contains("--history-reading-ui-test") {
            HistoryReadingUITestHost()
        } else {
            ContentView()
        }
        #else
        ContentView()
        #endif
    }
}

#if DEBUG && targetEnvironment(simulator)
// Exercise real history rendering, sync and disk checkpoints with a simulated transport.
private final class HistoryFixture: ObservableObject {
    let manager = BLETestManager(automaticallyStartBluetooth: false)
    @Published var commits = 0
    var holdFirstSync = true

    init() {
        manager.configureResponseTests()
        manager.responseTimeoutForTesting = 60
        manager.commandSenderForTesting = { [weak self] command, args in
            guard let id = args["requestId"] as? String else { return false }
            DispatchQueue.main.async { [weak self] in self?.reply(command, id, args) }
            return true
        }
    }

    private func reply(_ command: String, _ id: String, _ args: [String: Any]) {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        func row(_ n: Int) -> [String: Any] {
            ["sessionId": n, "title": "Fixture #\(n).", "startedAt": now, "endedAt": now]
        }
        switch command {
        case "GET_PLAY_HISTORY_PAGE":
            let isHead = args["beforeSessionId"] == nil
            let items = isHead ? (11...30).reversed().map(row) : (1...10).reversed().map(row)
            manager.receiveStatusForTesting(["type": "playHistoryPage", "requestId": id,
                "items": items, "hasMore": isHead, "nextBeforeSessionId": isHead ? 11 : 1])
        case "GET_PLAY_HISTORY_SINCE":
            guard !holdFirstSync else { return }
            let first = (args["afterSessionId"] as? Int64) == 0
            manager.receiveStatusForTesting(["type": "playHistorySince", "requestId": id,
                "items": first ? (11...30).map(row) : [row(31)],
                "hasMore": false, "lastSessionId": first ? 30 : 31])
        case "GET_PLAY_STATS":
            guard let range = args["range"] as? String else { return }
            manager.receiveStatusForTesting(["type": "playStats", "requestId": id, "range": range])
            if range == "MONTH" { commits += 1 }
        default: break
        }
    }
}

private struct HistoryReadingUITestHost: View {
    @StateObject private var fixture = HistoryFixture()
    @State private var revision = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Drop") { fixture.manager.disconnectResponseTests() }
                Button("Sync") {
                    fixture.holdFirstSync = false
                    fixture.manager.configureResponseTests()
                    fixture.manager.syncPlaybackHistory(previewFirst: true)
                }
                Button("Open") {
                    fixture.manager.disconnectResponseTests()
                    revision += 1
                }
                Button("Clear") { fixture.manager.clearLocalPlaybackHistory() }
                Text("Done \(fixture.commits)")
            }
            .font(.caption).buttonStyle(.bordered).frame(minHeight: 44)
            PlaybackHistoryView(bleManager: fixture.manager).id(revision)
        }
    }
}

// Deterministic data for the UI runner. No BLE manager or persisted test preferences.
private struct LyricsReadingUITestHost: View {
    @State private var expanded = false
    @State private var track = 0
    @State private var currentLine = 22
    @State private var seeks = 0
    @State private var revision: UInt64 = 0
    @State private var secondaryAttempt = UUID()
    @State private var secondaryLines = 0

    private var translationState: LyricSecondaryLoadState {
        guard arguments.contains("--secondary-status"), !expanded else { return .ready }
        if secondaryLines == 0 { return .failed(reason: "fixture", attempt: secondaryAttempt) }
        return .receiving(completed: secondaryLines, total: 120)
    }

    private var arguments: [String] { ProcessInfo.processInfo.arguments }
    private var lines: [LyricLine] {
        let indices: [Int]
        if arguments.contains("--secondary-status") { indices = Array(0..<120) }
        else if arguments.contains("--sliding-window") { indices = Array((currentLine - 2)...(currentLine + 2)) }
        else { indices = expanded ? Array(0..<80) : Array(20..<25) }
        return indices.map { index in
            let text = arguments.contains("--long-lines")
                ? String(repeating: "长句 mixed lyrics with complete words 阅读 ", count: 7)
                : "Lyric line \(index) · 歌词第 \(index) 行"
            return LyricLine(
                index: index, timeMs: Int64(index) * 1_000, durationMs: 1_000,
                text: text, translation: expanded ? "Translation \(index) · 完整翻译" : nil,
                romanization: expanded ? "romanization \(index)" : nil, words: []
            )
        }
    }

    var body: some View {
        Group {
            if arguments.contains("--statistics") {
                PlaybackStatsView(stats: [:])
                    .background(PlayerDesignTokens.canvas)
                    .preferredColorScheme(.dark)
            } else {
                VStack(spacing: 0) {
                    HStack {
                        Button("Advance") {
                            if arguments.contains("--secondary-status") { secondaryLines += 12 }
                            else if arguments.contains("--sliding-window") { currentLine += 1; revision &+= 1 }
                            else if arguments.contains("--adjacent-playback") { currentLine += 1 }
                            else { currentLine += 10 }
                        }
                            .accessibilityValue(String(currentLine))
                            .accessibilityIdentifier("fixture.advance")
                        Button("Fill") { expanded = true; revision &+= 1 }
                            .accessibilityValue(expanded ? "ready" : "window")
                            .accessibilityIdentifier("fixture.fill")
                        Button("Track") { track += 1; currentLine = 3; expanded = true; revision &+= 1 }
                            .accessibilityIdentifier("fixture.track")
                        Text("\(seeks)").accessibilityIdentifier("fixture.seeks")
                    }
                    .font(.caption).buttonStyle(.bordered).controlSize(.large).frame(minHeight: 44)
                    .zIndex(1)
                    FullLyricsView(
                        title: "Reading fixture \(track)", artist: "UI test",
                        albumArtImage: nil, lyrics: lines, lyricsIdentity: "fixture-\(track)", lyricsRevision: revision,
                        currentIndex: lines.firstIndex(where: { $0.index == currentLine }) ?? -1,
                        positionMs: Int64(currentLine) * 1_000,
                        translationState: translationState, romanizationState: .ready,
                        isPlaying: false, isConnected: true,
                        onDismiss: {}, onPrevious: {}, onPlayPause: {}, onNext: {},
                        onSeekToLine: { time in seeks += 1; currentLine = Int(time / 1_000) },
                        showDiagnosticButton: false, onShowDiagnostic: {},
                        onRetrySecondary: { mode, attempt in
                            if mode == .translation, attempt == secondaryAttempt { secondaryLines = 12 }
                        }
                    )
                    .frame(maxWidth: arguments.contains("--narrow-lyrics") ? 306 : .infinity)
                }
            }
        }
        .environment(\.dynamicTypeSize, arguments.contains("--large-type") ? .accessibility3 : .large)
    }
}
#endif
