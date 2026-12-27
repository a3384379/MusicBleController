import SwiftUI

enum PlayerDesignTokens {
    static let canvas = Color(red: 6 / 255, green: 9 / 255, blue: 14 / 255)
    static let surface1 = Color(red: 15 / 255, green: 21 / 255, blue: 31 / 255)
    static let surface2 = Color(red: 24 / 255, green: 34 / 255, blue: 48 / 255)
    static let primaryText = Color(red: 245 / 255, green: 247 / 255, blue: 251 / 255)
    static let secondaryText = Color(red: 167 / 255, green: 176 / 255, blue: 189 / 255)
    static let quietText = Color(red: 105 / 255, green: 116 / 255, blue: 132 / 255)
    static let healthy = Color(red: 100 / 255, green: 217 / 255, blue: 140 / 255)
    static let warning = Color(red: 242 / 255, green: 181 / 255, blue: 109 / 255)
    static let disconnected = Color(red: 236 / 255, green: 119 / 255, blue: 116 / 255)
    static let stableAccent = Color(red: 120 / 255, green: 219 / 255, blue: 195 / 255)

    static let smallRadius: CGFloat = 12
    static let cardRadius: CGFloat = 18
    static let heroRadius: CGFloat = 28
    static let minimumHitTarget: CGFloat = 44
}

enum PlayerLayoutMode: Equatable {
    case regular
    case compact
    case accessibility

    static func resolve(availableHeight: CGFloat, dynamicTypeSize: DynamicTypeSize) -> Self {
        resolve(
            availableSize: CGSize(width: 393, height: availableHeight),
            safeAreaInsets: EdgeInsets(),
            dynamicTypeSize: dynamicTypeSize
        )
    }

    static func resolve(
        availableSize: CGSize,
        safeAreaInsets: EdgeInsets,
        dynamicTypeSize: DynamicTypeSize
    ) -> Self {
        if dynamicTypeSize.isAccessibilitySize { return .accessibility }
        let usableHeight = availableSize.height - safeAreaInsets.top - safeAreaInsets.bottom
        let isLandscape = availableSize.width > availableSize.height
        if isLandscape || usableHeight < 735 || availableSize.width < 360 {
            return .compact
        }
        return .regular
    }

    var isCompact: Bool { self != .regular }
}

struct PlayerLayoutMetrics: Equatable {
    let mode: PlayerLayoutMode
    let artworkSize: CGFloat
    let horizontalPadding: CGFloat
    let sectionSpacing: CGFloat
    let lyricHeight: CGFloat

    static func resolve(
        availableSize: CGSize,
        safeAreaInsets: EdgeInsets,
        dynamicTypeSize: DynamicTypeSize,
        artworkPreference: ArtworkDisplaySizeOption
    ) -> Self {
        let mode = PlayerLayoutMode.resolve(
            availableSize: availableSize,
            safeAreaInsets: safeAreaInsets,
            dynamicTypeSize: dynamicTypeSize
        )
        let usableHeight = max(
            availableSize.height - safeAreaInsets.top - safeAreaInsets.bottom,
            1
        )
        let horizontalPadding: CGFloat = availableSize.width >= 430 ? 28 : 20
        let artworkSize: CGFloat
        if mode.isCompact {
            let preferred: CGFloat = switch artworkPreference {
            case .small: 126
            case .medium: 136
            case .large: 144
            }
            artworkSize = min(
                preferred,
                max(112, min(availableSize.width * 0.38, usableHeight * 0.23))
            )
        } else {
            let widthLimit = max(184, availableSize.width - horizontalPadding * 2 - 72)
            let heightLimit = max(184, usableHeight * 0.325)
            artworkSize = min(artworkPreference.pointSize, widthLimit, heightLimit)
        }
        return PlayerLayoutMetrics(
            mode: mode,
            artworkSize: artworkSize,
            horizontalPadding: horizontalPadding,
            sectionSpacing: mode.isCompact ? 10 : 14,
            lyricHeight: mode.isCompact ? 112 : 150
        )
    }
}

enum ConnectionStatusKind: Equatable {
    case connected
    case connecting
    case reconnecting
    case disconnected
    case actionRequired
}

struct ConnectionStatusPresentation: Equatable {
    let kind: ConnectionStatusKind
    let title: String
    let detail: String
    let opensDeviceDetail: Bool

    static func resolve(_ state: BLEConnectionPresentationState) -> Self {
        switch state {
        case .connected:
            return ConnectionStatusPresentation(
                kind: .connected,
                title: "已连接",
                detail: "Sony 已可控制",
                opensDeviceDetail: true
            )
        case .scanning, .connecting:
            return ConnectionStatusPresentation(
                kind: .connecting,
                title: "正在连接",
                detail: "正在同步播放状态、歌词和封面",
                opensDeviceDetail: false
            )
        case .reconnecting:
            return ConnectionStatusPresentation(
                kind: .reconnecting,
                title: "正在重连",
                detail: "保留上次播放内容，恢复后自动同步",
                opensDeviceDetail: true
            )
        case .unavailable(.poweredOff), .unavailable(.unauthorized),
                .unavailable(.unsupported), .failed:
            return ConnectionStatusPresentation(
                kind: .actionRequired,
                title: "需要处理",
                detail: "检查蓝牙、权限和 Sony 端服务",
                opensDeviceDetail: false
            )
        case .unavailable, .disconnected:
            return ConnectionStatusPresentation(
                kind: .disconnected,
                title: "已断开",
                detail: "上次播放内容不是实时状态",
                opensDeviceDetail: false
            )
        }
    }

    var color: Color {
        switch kind {
        case .connected: PlayerDesignTokens.healthy
        case .connecting, .reconnecting: PlayerDesignTokens.warning
        case .disconnected, .actionRequired: PlayerDesignTokens.disconnected
        }
    }

    var isBusy: Bool {
        kind == .connecting || kind == .reconnecting
    }
}

struct ReconnectBannerPresentation: Equatable {
    let title: String
    let detail: String
    let showsRetry: Bool

    static func resolve(
        connection: BLEConnectionPresentationState,
        hasSnapshot: Bool
    ) -> Self? {
        guard hasSnapshot, !connection.isConnected else { return nil }
        let status = ConnectionStatusPresentation.resolve(connection)
        return ReconnectBannerPresentation(
            title: status.kind == .reconnecting ? "正在恢复 Sony 连接" : status.title,
            detail: status.detail,
            showsRetry: !status.isBusy
        )
    }
}

enum NowPlayingSnapshotPolicy {
    static func hasDisplayableSnapshot(
        title: String,
        artist: String,
        hasArtwork: Bool,
        isRestoredSnapshot: Bool
    ) -> Bool {
        let normalized = [title, artist].map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return isRestoredSnapshot || hasArtwork || normalized.contains {
            !$0.isEmpty && $0 != "-" && $0 != "等待同步"
        }
    }
}

struct FullLyricsFollowState: Equatable {
    enum Mode: Equatable {
        case following
        case browsing
    }

    private(set) var mode: Mode = .following
    var showsReturnToCurrent: Bool { mode == .browsing }

    mutating func userDidBrowse() {
        mode = .browsing
    }

    mutating func returnToCurrent() {
        mode = .following
    }

    mutating func trackDidChange() {
        mode = .following
    }
}

struct FullLyricsScrollState: Equatable {
    private(set) var phase: ScrollPhase = .idle
    private var suppressCurrentTouch = false
    private var suppressSeekUntil: TimeInterval = 0

    mutating func phaseDidChange(
        to newPhase: ScrollPhase,
        at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        let wasUserScrolling = phase == .interacting || phase == .decelerating
        switch newPhase {
        case .tracking:
            // A touch that stops inertia is a scroll interaction, not a lyric selection.
            suppressCurrentTouch = suppressCurrentTouch || wasUserScrolling || uptime < suppressSeekUntil
        case .interacting, .decelerating:
            suppressCurrentTouch = true
        case .idle:
            if wasUserScrolling || suppressCurrentTouch {
                // The row action can arrive just after the scroll view reports idle.
                suppressSeekUntil = uptime + 0.2
            }
            suppressCurrentTouch = false
        case .animating:
            break
        @unknown default:
            suppressCurrentTouch = true
        }
        phase = newPhase
    }

    func canSeek(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        (phase == .idle || phase == .tracking)
            && !suppressCurrentTouch
            && uptime >= suppressSeekUntil
    }
}

// Geometry is cached without publishing every scroll offset. The view only publishes a new line ID.
final class FullLyricsBrowseGeometry {
    private var identity: String?
    private var rowFrames: [Int: CGRect] = [:]
    private var viewport = CGRect.zero
    private var snapshots: [FullLyricsLayoutKey: Snapshot] = [:]
    private var snapshotOrder: [FullLyricsLayoutKey] = []

    private struct Snapshot {
        var frames: [Int: CGRect]
        var viewport: CGRect
        var viewportGlobalMinY: CGFloat
    }

    func prepare(for identity: String) {
        guard self.identity != identity else { return }
        self.identity = identity
        rowFrames.removeAll()
        snapshots.removeAll()
        snapshotOrder.removeAll()
    }

    func updateRows(_ frames: [Int: CGRect], for identity: String, layoutKey: FullLyricsLayoutKey = .default,
                    viewportGlobalMinY: CGFloat = 0) {
        guard self.identity == identity else { return }
        rowFrames = frames
        if snapshots[layoutKey] == nil {
            snapshotOrder.append(layoutKey)
            if snapshotOrder.count > 3 {
                snapshots.removeValue(forKey: snapshotOrder.removeFirst())
            }
        }
        let previousViewport = snapshots[layoutKey]?.viewport ?? viewport
        snapshots[layoutKey] = Snapshot(frames: frames, viewport: previousViewport,
                                        viewportGlobalMinY: viewportGlobalMinY)
    }

    func followOffset(for target: FullLyricsFollowTarget) -> CGFloat? {
        guard identity == target.identity, let id = target.lineID,
              let snapshot = snapshots[target.layout],
              snapshot.viewport.height.isFinite, snapshot.viewport.height > 0,
              let row = snapshot.frames[id], row.height > 0, row.midY.isFinite,
              row.minY < snapshot.viewport.maxY, row.maxY > snapshot.viewport.minY else { return nil }
        // Lazy stacks may retain measurements of prefetched rows outside
        // the current viewport. Never use those estimates as absolute targets.
        if row.height >= snapshot.viewport.height { return max(0, row.minY) }
        return max(0, row.midY - snapshot.viewport.height / 2)
    }

    func readingAnchor(for identity: String, layoutKey: FullLyricsLayoutKey = .default) -> FullLyricsReadingAnchor? {
        guard self.identity == identity, let snapshot = snapshots[layoutKey], snapshot.viewport.height > 0 else { return nil }
        let completeRows = snapshot.frames.filter { _, frame in
            frame.height > 0 && frame.minY.isFinite && frame.maxY.isFinite &&
                frame.minY >= snapshot.viewport.minY && frame.maxY <= snapshot.viewport.maxY
        }
        // A clipped preceding row may grow when secondary lyrics arrive. Keeping
        // its top would move the first complete row the reader is actually viewing.
        let firstComplete = completeRows.min(by: { $0.value.minY < $1.value.minY })
        let intersecting = snapshot.frames.filter { _, frame in
            frame.height > 0 && frame.minY.isFinite && frame.maxY.isFinite &&
                frame.maxY > snapshot.viewport.minY && frame.minY < snapshot.viewport.maxY
        }
        let closest = intersecting.min { lhs, rhs in
            func distance(_ frame: CGRect) -> CGFloat {
                max(frame.minY - snapshot.viewport.midY, snapshot.viewport.midY - frame.maxY, 0)
            }
            let left = distance(lhs.value)
            let right = distance(rhs.value)
            return left == right ? lhs.key < rhs.key : left < right
        }
        guard let pair = firstComplete ?? closest, pair.value.minY.isFinite else { return nil }
        return FullLyricsReadingAnchor(id: pair.key, screenY: pair.value.minY - snapshot.viewport.minY + snapshot.viewportGlobalMinY)
    }

    func updateViewport(_ viewport: CGRect, layoutKey: FullLyricsLayoutKey = .default,
                        viewportGlobalMinY: CGFloat = 0) {
        self.viewport = viewport
        if snapshots[layoutKey] == nil {
            snapshotOrder.append(layoutKey)
            if snapshotOrder.count > 3 {
                snapshots.removeValue(forKey: snapshotOrder.removeFirst())
            }
        }
        snapshots[layoutKey] = Snapshot(frames: snapshots[layoutKey]?.frames ?? [:], viewport: viewport,
                                        viewportGlobalMinY: viewportGlobalMinY)
    }

    func anchorContentY(for anchor: FullLyricsReadingAnchor, identity: String,
                        layoutKey: FullLyricsLayoutKey, lineOrder: [Int: Int]) -> CGFloat? {
        guard self.identity == identity, let snapshot = snapshots[layoutKey], snapshot.viewport.height > 0,
              let frame = snapshot.frames[anchor.id], frame.height > 0,
              frame.maxY > snapshot.viewport.minY, frame.minY < snapshot.viewport.maxY,
              FullLyricsGeometryCoherence.isOrdered(snapshot.frames, lineOrder: lineOrder) else { return nil }
        return FullLyricsAnchorPosition.resolve(rowMinY: frame.minY,
                                                viewportGlobalMinY: snapshot.viewportGlobalMinY,
                                                screenY: anchor.screenY)
    }

    var nearestLineIndex: Int? {
        guard viewport.height > 0, viewport.midY.isFinite else { return nil }
        var nearest: Int?
        var nearestDistance = CGFloat.greatestFiniteMagnitude
        for (index, frame) in rowFrames {
            guard frame.height > 0, frame.minY.isFinite, frame.maxY.isFinite,
                  frame.maxY > viewport.minY, frame.minY < viewport.maxY else { continue }
            // A tall translated row containing the center wins over a nearby short row.
            let distance = max(frame.minY - viewport.midY, viewport.midY - frame.maxY, 0)
            if distance < nearestDistance || (distance == nearestDistance && index < (nearest ?? .max)) {
                nearest = index
                nearestDistance = distance
            }
        }
        return nearest
    }
}

enum FullLyricsGeometryCoherence {
    static func isOrdered(_ frames: [Int: CGRect], lineOrder: [Int: Int]) -> Bool {
        let ordered = frames.compactMap { id, frame -> (Int, CGRect)? in
            guard let order = lineOrder[id], frame.minY.isFinite, frame.maxY.isFinite, frame.height > 0 else { return nil }
            return (order, frame)
        }.sorted { $0.0 < $1.0 }
        guard !ordered.isEmpty else { return false }
        return zip(ordered, ordered.dropFirst()).allSatisfy { left, right in
            left.1.maxY <= right.1.minY + 1
        }
    }
}

struct FullLyricsReadingAnchor: Equatable {
    let id: Int
    let screenY: CGFloat
}

enum FullLyricsAnchorPosition {
    static func resolve(rowMinY: CGFloat, viewportGlobalMinY: CGFloat, screenY: CGFloat) -> CGFloat? {
        let result = rowMinY + viewportGlobalMinY - screenY
        return result.isFinite ? result : nil
    }
}

struct FullLyricsRestoreFence {
    private(set) var generation: UInt64 = 0

    mutating func invalidate() { generation &+= 1 }
    func accepts(_ candidate: UInt64) -> Bool { generation == candidate }
}

struct FullLyricsLayoutKey: Hashable {
    let documentRevision: UInt64
    let mode: LyricDisplayMode
    let dynamicTypeSize: DynamicTypeSize
    static let `default` = FullLyricsLayoutKey(documentRevision: 0, mode: .original, dynamicTypeSize: .large)
}

// A five-line window can move under the same array position. Use both
// its stable ID and its position, and animate only contiguous playback.
struct FullLyricsFollowTarget: Equatable {
    let identity: String
    let layout: FullLyricsLayoutKey
    let index: Int
    let lineID: Int?

    func shouldAnimate(from old: Self, reduceMotion: Bool) -> Bool {
        !reduceMotion && identity == old.identity && layout == old.layout &&
            lineID != nil && old.lineID != nil && lineID != old.lineID &&
            index >= 0 && old.index >= 0 && abs(index - old.index) == 1
    }
}

enum FullLyricsBrowseTime {
    static func text(timeMs: Int64) -> String? {
        guard timeMs >= 0 else { return nil }
        let seconds = timeMs / 1_000
        let hours = seconds / 3_600
        let minutes = (seconds / 60) % 60
        let remainder = seconds % 60
        let minuteText = minutes < 10 ? "0\(minutes)" : "\(minutes)"
        let secondText = remainder < 10 ? "0\(remainder)" : "\(remainder)"
        return hours > 0 ? "\(hours):\(minuteText):\(secondText)" : "\(minuteText):\(secondText)"
    }
}

struct FullLyricsStoreHost: View {
    let manager: BLETestManager
    let onDismiss: () -> Void
    let onShowDiagnostic: () -> Void
    @ObservedObject private var preferences = PreferencesStore.shared

    var body: some View {
        let metadata = manager.playbackStore.metadata
        let timeline = manager.playbackStore.timeline
        let document = manager.lyricsStore.document
        let lines = document.isCurrent ? document.lines : []
        let rawPosition = timeline.isSeeking ? timeline.seekPositionMs : timeline.displayPositionMs
        let position = manager.karaokePositionMs(rawPositionMs: rawPosition)

        FullLyricsView(
            title: display(metadata.title, fallback: "等待同步"),
            artist: display(metadata.artist, fallback: "等待同步"),
            albumArtImage: manager.artworkStore.state.image,
            lyrics: lines,
            lyricsIdentity: document.trackId,
            lyricsRevision: manager.lyricsStore.layoutRevision,
            currentIndex: LyricTimelineHelper.currentIndex(lines: lines, positionMs: position) ?? -1,
            positionMs: position,
            translationState: document.translationState,
            romanizationState: document.romanizationState,
            isPlaying: timeline.isPlaying,
            isConnected: manager.connectionStore.presentation.isConnected,
            onDismiss: onDismiss,
            onPrevious: manager.sendPrevious,
            onPlayPause: manager.sendPlayPause,
            onNext: manager.sendNext,
            onSeekToLine: manager.seekToLyricLine,
            showDiagnosticButton: preferences.appExperienceMode == .debug,
            onShowDiagnostic: onShowDiagnostic,
            onRetrySecondary: manager.retryLyricSecondary
        )
        .onAppear {
            manager.requestFullLyricsOptionalFieldsIfNeeded(displayMode: preferences.lyricDisplayMode)
        }
        .onDisappear {
            manager.requestFullLyricsOptionalFieldsIfNeeded(displayMode: .original)
        }
        .onChange(of: manager.lyricsStore.documentRevision, initial: true) { _, _ in
            if document.isCurrent {
                manager.consumeSecondaryDisplay(trackID: document.trackId, display: preferences.lyricDisplayMode)
            }
        }
        .onChange(of: preferences.lyricDisplayMode) { _, mode in
            manager.requestFullLyricsOptionalFieldsIfNeeded(displayMode: mode)
            if document.isCurrent { manager.consumeSecondaryDisplay(trackID: document.trackId, display: mode) }
        }
    }

    private func display(_ value: String, fallback: String) -> String {
        value == "-" || value.isEmpty ? fallback : value
    }
}

struct ConnectionStatusBanner: View {
    let presentation: ReconnectBannerPresentation
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: presentation.showsRetry ? "antenna.radiowaves.left.and.right.slash" : "arrow.triangle.2.circlepath")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(PlayerDesignTokens.warning)
                    .frame(width: 36, height: 36)
                    .background(PlayerDesignTokens.warning.opacity(0.12), in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(AppLocalization.string(presentation.title))
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(PlayerDesignTokens.primaryText)
                    Text(AppLocalization.string(presentation.detail))
                        .font(.caption)
                        .foregroundStyle(PlayerDesignTokens.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if !presentation.showsRetry {
                    ProgressView()
                        .tint(PlayerDesignTokens.warning)
                        .accessibilityLabel("正在重连")
                }
            }
            if presentation.showsRetry {
                Button(action: onRetry) {
                    Text(AppLocalization.string("立即重试连接"))
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity, minHeight: PlayerDesignTokens.minimumHitTarget)
                        .foregroundStyle(PlayerDesignTokens.warning)
                        .background(
                            PlayerDesignTokens.warning.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: PlayerDesignTokens.smallRadius)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: PlayerDesignTokens.cardRadius))
        .overlay {
            RoundedRectangle(cornerRadius: PlayerDesignTokens.cardRadius)
                .strokeBorder(.white.opacity(0.09), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
    }
}

struct DeviceDetailView: View {
    @ObservedObject var manager: BLETestManager
    let onShowAdvancedDiagnostics: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var confirmsForget = false

    var body: some View {
        NavigationStack {
            ZStack {
                PlayerDesignTokens.canvas.ignoresSafeArea()
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 18) {
                        deviceHeader
                        metrics
                        actionCard
                        Button(role: .destructive) {
                            confirmsForget = true
                        } label: {
                            Label("忘记此设备", systemImage: "trash")
                                .font(.subheadline.weight(.bold))
                                .frame(maxWidth: .infinity, minHeight: 48)
                                .foregroundStyle(PlayerDesignTokens.disconnected)
                                .background(
                                    PlayerDesignTokens.disconnected.opacity(0.10),
                                    in: RoundedRectangle(cornerRadius: PlayerDesignTokens.smallRadius)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(20)
                }
            }
            .navigationTitle("设备详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .confirmationDialog(
            "忘记此设备？",
            isPresented: $confirmsForget,
            titleVisibility: .visible
        ) {
            Button("忘记设备", role: .destructive) {
                manager.forgetLastSonyDevice()
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只会移除本机记住的 Sony 设备；不会清理歌词、封面或播放历史。")
        }
    }

    private var deviceHeader: some View {
        HStack(spacing: 14) {
            Image(systemName: "hifispeaker.2.fill")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(status.color)
                .frame(width: 54, height: 54)
                .background(status.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 17))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(deviceName)
                    .font(.title3.bold())
                    .foregroundStyle(PlayerDesignTokens.primaryText)
                    .lineLimit(2)
                Text("\(status.title) · \(status.detail)")
                    .font(.caption)
                    .foregroundStyle(PlayerDesignTokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(PlayerDesignTokens.surface1, in: RoundedRectangle(cornerRadius: PlayerDesignTokens.cardRadius))
    }

    private var metrics: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
            if manager.currentMtuBytesForPreferences > 0 {
                metric("MTU", "\(manager.currentMtuBytesForPreferences)")
            }
            if manager.lyricClockBestRoundTripMs > 0 {
                metric("时钟同步 RTT", "\(manager.lyricClockBestRoundTripMs) ms")
            }
            if manager.connectionHealthLastNotifyAgeMs >= 0 {
                metric("最近同步", ageText(manager.connectionHealthLastNotifyAgeMs))
            }
            metric("链路状态", healthText)
            if manager.serverSessionId != "-" {
                metric("协议", "V3")
            }
        }
    }

    private var actionCard: some View {
        VStack(spacing: 0) {
            detailAction("重新同步当前播放", systemImage: "arrow.clockwise") {
                manager.resyncCurrentPlaybackFromDevice()
            }
            Divider().overlay(.white.opacity(0.08))
            detailAction("重新连接", systemImage: "antenna.radiowaves.left.and.right") {
                manager.forceReconnect()
            }
            Divider().overlay(.white.opacity(0.08))
            detailAction("打开高级诊断", systemImage: "waveform.path.ecg.rectangle") {
                dismiss()
                onShowAdvancedDiagnostics()
            }
        }
        .background(PlayerDesignTokens.surface1, in: RoundedRectangle(cornerRadius: PlayerDesignTokens.cardRadius))
        .clipShape(RoundedRectangle(cornerRadius: PlayerDesignTokens.cardRadius))
    }

    private func detailAction(
        _ title: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(PlayerDesignTokens.primaryText)
                .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                .padding(.horizontal, 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.caption)
                .foregroundStyle(PlayerDesignTokens.quietText)
            Text(value)
                .font(.subheadline.weight(.bold).monospacedDigit())
                .foregroundStyle(PlayerDesignTokens.primaryText)
                .lineLimit(2)
                .minimumScaleFactor(0.78)
        }
        .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
        .padding(12)
        .background(PlayerDesignTokens.surface2, in: RoundedRectangle(cornerRadius: PlayerDesignTokens.smallRadius))
    }

    private var status: ConnectionStatusPresentation {
        ConnectionStatusPresentation.resolve(manager.connectionStore.presentation)
    }

    private var deviceName: String {
        let name = manager.connectedDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name == "-" ? "Sony PlayerAgent" : name
    }

    private var healthText: String {
        switch manager.connectionHealthState.lowercased() {
        case "healthy": "健康"
        case "suspect": "需要观察"
        case "stale": "需要处理"
        default: status.title
        }
    }

    private func ageText(_ milliseconds: Int64) -> String {
        if milliseconds < 1_000 { return "刚刚" }
        return "\(milliseconds / 1_000) 秒前"
    }
}
