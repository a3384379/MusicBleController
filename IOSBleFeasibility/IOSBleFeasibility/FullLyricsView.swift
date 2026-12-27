import SwiftUI
import UIKit

struct FullLyricsView: View {
    let title: String
    let artist: String
    let albumArtImage: UIImage?
    let lyrics: [LyricLine]
    let lyricsIdentity: String
    var lyricsRevision: UInt64 = 0
    let currentIndex: Int
    let positionMs: Int64
    let translationState: LyricSecondaryLoadState
    let romanizationState: LyricSecondaryLoadState
    let isPlaying: Bool
    let isConnected: Bool
    let onDismiss: () -> Void
    let onPrevious: () -> Void
    let onPlayPause: () -> Void
    let onNext: () -> Void
    let onSeekToLine: (Int64) -> Void
    var showDiagnosticButton = true
    let onShowDiagnostic: () -> Void
    var onRetrySecondary: (LyricSecondaryMode, UUID) -> Void = { _, _ in }

    @State private var followState = FullLyricsFollowState()
    @State private var scrollState = FullLyricsScrollState()
    @State private var browseGeometry = FullLyricsBrowseGeometry()
    @State private var browsePreviewIndex: Int?
    @State private var deferredFollow = false
    @State private var pendingFollow: FullLyricsFollowTarget?
    @State private var pendingReadingAnchor: PendingReadingAnchor?
    @State private var readingRestoreFence = FullLyricsRestoreFence()
    @State private var scrollPosition = ScrollPosition(idType: Int.self)
    @ObservedObject private var preferences = PreferencesStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .title3) private var lyricSize: CGFloat = 21
    @ScaledMetric(relativeTo: .subheadline) private var secondarySize: CGFloat = 15
    @ScaledMetric(relativeTo: .caption) private var footerHeight: CGFloat = 44

    private var isBrowsingLyrics: Bool { followState.showsReturnToCurrent }
    private var currentLineID: Int? {
        lyrics.indices.contains(currentIndex) ? lyrics[currentIndex].id : nil
    }
    private var layoutKey: FullLyricsLayoutKey {
        FullLyricsLayoutKey(documentRevision: lyricsRevision, mode: displayMode, dynamicTypeSize: dynamicTypeSize)
    }

    private var followTarget: FullLyricsFollowTarget {
        FullLyricsFollowTarget(identity: lyricsIdentity, layout: layoutKey,
                               index: currentIndex, lineID: currentLineID)
    }

    var body: some View {
        ZStack {
            PlayerLyricsBackgroundView(image: albumArtImage)
                .ignoresSafeArea()

            GeometryReader { geometry in
                let compact = geometry.size.height < 520 || dynamicTypeSize.isAccessibilitySize
                if compact {
                    ScrollView {
                        content(compact: true, lyricsHeight: max(footerHeight + 158, geometry.size.height * 0.5))
                    }
                    .accessibilityIdentifier("fullLyrics.page")
                } else {
                    content(compact: false, lyricsHeight: nil)
                }
            }
        }
        // The artwork treatment and controls are intentionally dark in either system appearance.
        .environment(\.colorScheme, .dark)
    }

    private func content(compact: Bool, lyricsHeight: CGFloat?) -> some View {
        VStack(spacing: compact ? 8 : 18) {
            header
            FullLyricsModeControl(preferences: preferences)
            secondaryHint
            lyricsList.frame(height: lyricsHeight)
            controls
        }
        .padding(.horizontal, compact ? 16 : 26)
        .padding(.top, compact ? 8 : 18)
        .padding(.bottom, compact ? 8 : 30)
    }

    private var displayMode: LyricDisplayMode {
        preferences.lyricDisplayMode
    }

    @ViewBuilder
    private var secondaryHint: some View {
        if !lyrics.isEmpty {
            let waiting = (displayMode.showsTranslation && translationState == .waitingForDocument)
                || (displayMode.showsRomanization && romanizationState == .waitingForDocument)
            if waiting && isConnected {
                Text("等待完整歌词")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.82))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                if displayMode.showsTranslation {
                    secondaryStatus(translationState, mode: .translation)
                }
                if displayMode.showsRomanization {
                    secondaryStatus(romanizationState, mode: .romanization)
                }
            }
        }
    }

    @ViewBuilder
    private func secondaryStatus(_ state: LyricSecondaryLoadState, mode: LyricSecondaryMode) -> some View {
        if state != .idle && state != .ready {
            let title = mode == .translation ? AppLocalization.string("翻译") : AppLocalization.string("罗马音")
            HStack(spacing: 12) {
                Group {
                    if !isConnected && state != .unavailable {
                        Text("连接后获取\(title)")
                    } else {
                        switch state {
                        case .loading: Text("正在获取\(title)")
                        case .queued: Text("\(title)排队中")
                        case .retrying: Text("正在重试\(title)")
                        case .receiving(let completed, let total):
                            if completed == total {
                                Text("正在校验\(title)")
                            } else {
                                let count = "\(completed)/\(total)"
                                VStack(alignment: .leading, spacing: 5) {
                                    Text("\(title) · \(count) 行").monospacedDigit()
                                    ProgressView(value: Double(completed), total: Double(max(1, total)))
                                        .tint(.mint)
                                        .accessibilityHidden(true)
                                }
                            }
                        case .unavailable: Text("暂无\(title)")
                        case .failed: Text("\(title)加载失败")
                        case .idle, .waitingForDocument, .ready: EmptyView()
                        }
                    }
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.82))
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("fullLyrics.secondary.\(mode.rawValue)")
                if isConnected, case .failed(_, let attempt) = state {
                    Button { onRetrySecondary(mode, attempt) } label: {
                        Text("重试\(title)").font(.subheadline.weight(.semibold))
                            .frame(minWidth: 48, minHeight: 48)
                            .contentShape(Rectangle())
                    }
                    .foregroundStyle(.mint)
                    .buttonStyle(FullLyricsPressStyle())
                    .accessibilityIdentifier("fullLyrics.retry.\(mode.rawValue)")
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(artist)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
            }
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(.white.opacity(0.10), in: Circle())
                    .overlay {
                        Circle().stroke(.white.opacity(0.10), lineWidth: 1)
                    }
                    .padding(5)
                    .contentShape(Rectangle())
            }
            .buttonStyle(FullLyricsPressStyle())
            .accessibilityLabel("关闭歌词")
            .accessibilityIdentifier("fullLyrics.close")
        }
    }

    private var lyricsList: some View {
        Group {
            VStack(spacing: 8) {
                GeometryReader { viewport in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 24) {
                            Color.clear
                                .frame(height: max(viewport.size.height * 0.38, 120))
                            if lyrics.isEmpty {
                                emptyLyricsView
                            } else {
                                ForEach(lyrics) { line in
                                    lyricRow(line: line)
                                        .id(line.id)
                                }
                            }
                            Color.clear
                                .frame(height: max(viewport.size.height * 0.42, 140))
                        }
                        .scrollTargetLayout()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .coordinateSpace(name: "fullLyricsContent")
                        // Reusing a window row in the expanded document can
                        // publish its previous Y with the new revision.
                        .id(FullLyricsStackKey(identity: lyricsIdentity, layout: layoutKey))
                    }
                    .contentShape(Rectangle())
                    .scrollPosition($scrollPosition)
                    .accessibilityIdentifier("fullLyrics.list")
                    .onPreferenceChange(FullLyricsRowLayoutKey.self) { layout in
                        guard layout.identity == lyricsIdentity else { return }
                        browseGeometry.prepare(for: lyricsIdentity)
                        browseGeometry.updateRows(layout.frames, for: lyricsIdentity, layoutKey: layout.key,
                                                  viewportGlobalMinY: viewport.frame(in: .global).minY)
                        centerFollowTargetIfReady()
                        restoreReadingAnchorIfReady()
                        refreshBrowsePreview()
                    }
                    .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { _, geometry in
                        browseGeometry.prepare(for: lyricsIdentity)
                        browseGeometry.updateViewport(geometry.visibleRect, layoutKey: layoutKey,
                                                      viewportGlobalMinY: viewport.frame(in: .global).minY)
                        centerFollowTargetIfReady()
                        restoreReadingAnchorIfReady()
                        refreshBrowsePreview()
                    }
                    .onScrollPhaseChange { _, phase in
                        scrollState.phaseDidChange(to: phase)
                        if phase == .tracking || phase == .interacting || phase == .decelerating {
                            cancelPendingReadingAnchor()
                        }
                        if phase == .interacting || phase == .decelerating {
                            deferredFollow = false
                            pendingFollow = nil
                            followState.userDidBrowse()
                            refreshBrowsePreview()
                        }
                        if phase == .idle {
                            restoreReadingAnchorIfReady()
                            if deferredFollow && !isBrowsingLyrics { scrollToCurrent() }
                            centerFollowTargetIfReady()
                        }
                    }
                }

                FullLyricsBrowseFooter(
                    isBrowsing: isBrowsingLyrics && !lyrics.isEmpty
                ) {
                    restoreFollowMode()
                }
            }
            .onChange(of: followTarget, initial: true) { old, new in
                if old.identity != new.identity { resetBrowseState() }
                guard !isBrowsingLyrics else { return }
                scrollToCurrent(animate: new.shouldAnimate(from: old, reduceMotion: reduceMotion))
            }
            .onChange(of: layoutKey) { oldKey, newKey in
                cancelPendingReadingAnchor()
                guard isBrowsingLyrics, scrollState.phase == .idle,
                      let anchor = browseGeometry.readingAnchor(for: lyricsIdentity, layoutKey: oldKey),
                      lyrics.contains(where: { $0.id == anchor.id }) else { return }
                var lineOrder: [Int: Int] = [:]
                for (position, line) in lyrics.enumerated() { lineOrder[line.id] = position }
                let pending = PendingReadingAnchor(anchor: anchor, identity: lyricsIdentity,
                                                   key: newKey, interactionGeneration: readingRestoreFence.generation,
                                                   lineOrder: lineOrder)
                pendingReadingAnchor = pending
                // A lazy stack may have discarded the old row after insertion. Materialize
                // it first, then correct its actual position when the new layout arrives.
                var transaction = Transaction()
                transaction.animation = nil
                withTransaction(transaction) {
                    scrollPosition.scrollTo(id: anchor.id, anchor: .top)
                }
            }
        }
    }

    private var emptyLyricsView: some View {
        VStack(spacing: 12) {
            Text("暂无歌词")
                .font(.system(size: 30, weight: .bold, design: .rounded))
                .foregroundStyle(.white.opacity(0.62))
            if showDiagnosticButton {
                Button(action: onShowDiagnostic) {
                    Text("查看原因")
                        .font(.callout.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 44)
                        .background(.white.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
            } else {
                Text("可在 Sony QQ音乐打开歌词/桌面歌词后稍等")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white.opacity(0.58))
                    .multilineTextAlignment(.center)
            }
        }
            .frame(maxWidth: .infinity, alignment: .center)
    }

    private func lyricRow(line: LyricLine) -> some View {
        let isCurrent = line.id == currentLineID
        let isBrowsePreview = isBrowsingLyrics && line.id == browsePreviewIndex
        return Button {
            guard isConnected, scrollState.canSeek() else { return }
            seekToLine(line)
        } label: {
            FullLyricsBrowseRow(timeMs: isBrowsePreview ? line.timeMs : nil) {
                lyricText(
                    line: line,
                    isCurrent: isCurrent,
                    isBrowsePreview: isBrowsePreview
                )
            }
            .animation(
                reduceMotion || isBrowsingLyrics ? nil : .easeInOut(duration: 0.18),
                value: currentLineID
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isConnected)
        .background {
            GeometryReader { geometry in
                Color.clear.preference(
                    key: FullLyricsRowLayoutKey.self,
                    value: FullLyricsRowLayout(
                        identity: lyricsIdentity,
                        key: layoutKey,
                        frames: [line.id: geometry.frame(in: .named("fullLyricsContent"))]
                    )
                )
            }
        }
        .accessibilityIdentifier("fullLyrics.line.\(line.id)")
        .accessibilityLabel(accessibleLyric(line))
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .accessibilityValue(isBrowsePreview ? FullLyricsBrowseTime.text(timeMs: line.timeMs) ?? "" : "")
        .accessibilityHint(isConnected ? "跳转到这句" : "Sony 未连接")
    }

    private func accessibleLyric(_ line: LyricLine) -> String {
        var parts = [line.text]
        if displayMode.showsTranslation, let text = sanitizedSecondaryText(line.translation) {
            parts.append(text)
        }
        if displayMode.showsRomanization, let text = sanitizedSecondaryText(line.romanization) {
            parts.append(text)
        }
        return parts.joined(separator: ". ")
    }

    private func lyricColor(isCurrent: Bool, isBrowsePreview: Bool) -> Color {
        if isCurrent {
            return PlayerDesignTokens.stableAccent
        }
        return .white.opacity(isBrowsePreview ? 0.95 : 0.76)
    }

    @ViewBuilder
    private func lyricText(
        line: LyricLine,
        isCurrent: Bool,
        isBrowsePreview: Bool
    ) -> some View {
        if isCurrent {
            lyricStack(
                line: line,
                isCurrent: true
            ) {
                KaraokeLyricText(
                    text: line.text,
                    progress: lineProgress(index: currentIndex),
                    words: line.words,
                    positionMs: positionMs,
                    isPlaying: isPlaying,
                    highlightColor: PlayerDesignTokens.stableAccent,
                    normalColor: Color.white.opacity(0.76),
                    font: .system(size: lyricSize, weight: .medium, design: .rounded),
                    alignment: .leading
                )
                .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            lyricStack(
                line: line,
                isCurrent: false
            ) {
                Text(line.text)
                    .font(
                        .system(
                            size: lyricSize,
                            weight: .medium,
                            design: .rounded
                        )
                    )
                    .foregroundStyle(lyricColor(isCurrent: isCurrent, isBrowsePreview: isBrowsePreview))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func lyricStack<Original: View>(
        line: LyricLine,
        isCurrent: Bool,
        @ViewBuilder original: () -> Original
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            original()
            if displayMode.showsTranslation,
               let translation = sanitizedSecondaryText(line.translation) {
                auxiliaryLyricText(
                    translation,
                    isCurrent: isCurrent
                )
            }
            if displayMode.showsRomanization,
               let romanization = sanitizedSecondaryText(line.romanization) {
                auxiliaryLyricText(
                    romanization,
                    isCurrent: isCurrent
                )
            }
        }
    }

    private func auxiliaryLyricText(
        _ text: String,
        isCurrent: Bool
    ) -> some View {
        Text(text)
            .font(
                .system(
                    size: secondarySize,
                    weight: .medium,
                    design: .rounded
                )
            )
            .foregroundStyle(
                isCurrent
                    ? Color.white.opacity(0.84)
                    : Color.white.opacity(0.76)
            )
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func lineProgress(index: Int) -> Double {
        LyricTimelineHelper.lineProgress(
            lines: lyrics,
            index: index,
            positionMs: positionMs
        )
    }

    private var controls: some View {
        HStack(spacing: 32) {
            controlButton("上一首", systemImage: "backward.fill", size: 52, action: onPrevious)
            Button(action: onPlayPause) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: 72, height: 72)
                    .background(.white, in: Circle())
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 7)
            }
            .buttonStyle(FullLyricsPressStyle(pressedScale: 0.92))
            .accessibilityLabel(isPlaying ? "暂停" : "播放")
            .accessibilityIdentifier("fullLyrics.playPause")
            controlButton("下一首", systemImage: "forward.fill", size: 52, action: onNext)
        }
        .padding(.top, 4)
        .disabled(!isConnected)
        .opacity(isConnected ? 1 : 0.42)
    }

    private func controlButton(
        _ title: String,
        systemImage: String,
        size: CGFloat,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(.white.opacity(0.10), in: Circle())
                .overlay {
                    Circle().stroke(.white.opacity(0.10), lineWidth: 1)
                }
        }
        .buttonStyle(FullLyricsPressStyle(pressedScale: 0.92))
        .accessibilityLabel(AppLocalization.string(title))
        .accessibilityIdentifier("fullLyrics.control.\(systemImage)")
    }

    private func scrollToCurrent(animate: Bool = false) {
        // A touch may turn into a drag. Leave the viewport alone until we know.
        deferredFollow = scrollState.phase == .tracking
        pendingFollow = nil
        guard !deferredFollow, let id = currentLineID else { return }
        let target = followTarget
        if let offset = browseGeometry.followOffset(for: target) {
            centerFollowTarget(at: offset, animate: animate)
        } else {
            // Materialize a lazy row first. SwiftUI may only bring its bottom
            // edge into view. Correct that estimate once its height is known.
            pendingFollow = target
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                scrollPosition.scrollTo(id: id, anchor: .center)
            }
        }
    }

    private func centerFollowTargetIfReady() {
        guard let target = pendingFollow, target == followTarget, !isBrowsingLyrics,
              scrollState.phase == .idle, let offset = browseGeometry.followOffset(for: target) else { return }
        pendingFollow = nil
        centerFollowTarget(at: offset, animate: false)
    }

    private func centerFollowTarget(at offset: CGFloat, animate: Bool) {
        var transaction = Transaction(animation: animate ? .easeInOut(duration: 0.28) : nil)
        transaction.disablesAnimations = !animate
        withTransaction(transaction) {
            scrollPosition.scrollTo(y: offset)
        }
    }

    private func restoreFollowMode() {
        cancelPendingReadingAnchor()
        followState.returnToCurrent()
        browsePreviewIndex = nil
        scrollToCurrent()
    }

    private func resetBrowseState() {
        followState.trackDidChange()
        browsePreviewIndex = nil
        browseGeometry.prepare(for: lyricsIdentity)
        deferredFollow = false
        pendingFollow = nil
        cancelPendingReadingAnchor()
    }

    private func cancelPendingReadingAnchor() {
        readingRestoreFence.invalidate()
        pendingReadingAnchor = nil
    }

    private func restoreReadingAnchorIfReady() {
        guard let pending = pendingReadingAnchor, pending.identity == lyricsIdentity,
              layoutKey == pending.key,
              let targetY = browseGeometry.anchorContentY(for: pending.anchor, identity: pending.identity,
                                                         layoutKey: pending.key, lineOrder: pending.lineOrder),
              isBrowsingLyrics, scrollState.phase == .idle,
              readingRestoreFence.accepts(pending.interactionGeneration) else { return }
        pendingReadingAnchor = nil
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            scrollPosition.scrollTo(y: targetY)
        }
    }

    private func seekToLine(_ line: LyricLine) {
        cancelPendingReadingAnchor()
        onSeekToLine(line.timeMs)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        followState.returnToCurrent()
        browsePreviewIndex = nil
    }

    private func refreshBrowsePreview() {
        guard isBrowsingLyrics else { return }
        let index = browseGeometry.nearestLineIndex
        if browsePreviewIndex != index {
            browsePreviewIndex = index
        }
    }
}

// Localized titles can have very different intrinsic widths. Give the
// longest title its full width, or use the menu when the strip cannot fit.
private struct FullLyricsModeControl: View {
    @ObservedObject var preferences: PreferencesStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if dynamicTypeSize >= .xxxLarge {
            menu
        } else {
            ViewThatFits(in: .horizontal) {
                FullLyricsModeLayout {
                    ForEach(LyricDisplayMode.allCases) { mode in
                        choice(mode)
                    }
                }
                .padding(3)
                .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("歌词显示")
                .accessibilityIdentifier("fullLyrics.displayMode")
                menu
            }
        }
    }

    private func choice(_ mode: LyricDisplayMode) -> some View {
        let selected = preferences.lyricDisplayMode == mode
        return Button {
            if !selected { preferences.lyricDisplayMode = mode }
        } label: {
            Text(mode.title)
                .font(.subheadline.weight(.medium))
                .fixedSize()
                .padding(.horizontal, 5)
                .frame(minWidth: 46, minHeight: 46)
                .frame(maxWidth: .infinity)
                .foregroundStyle(.white)
                .background(.white.opacity(selected ? 0.22 : 0), in: RoundedRectangle(cornerRadius: 11))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("fullLyrics.mode.\(mode.rawValue)")
    }

    private var menu: some View {
        Menu {
            Picker("歌词显示", selection: $preferences.lyricDisplayMode) {
                ForEach(LyricDisplayMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack {
                Text(preferences.lyricDisplayMode.title)
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.up.chevron.down")
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("歌词显示")
        .accessibilityValue(preferences.lyricDisplayMode.title)
        .accessibilityIdentifier("fullLyrics.displayMode")
    }
}

// A flexible HStack can give each fixed-size title an equal slot that is
// narrower than the label. Reserve each button's ideal width before sharing
// spare space, so text never extends outside its highlight and tap region.
private struct FullLyricsModeLayout: Layout {
    private let gap: CGFloat = 2

    func makeCache(subviews: Subviews) -> [CGSize] {
        subviews.map { $0.sizeThatFits(.unspecified) }
    }

    private func minimumWidth(_ sizes: [CGSize]) -> CGFloat {
        sizes.reduce(0) { $0 + $1.width } + CGFloat(max(0, sizes.count - 1)) * gap
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) -> CGSize {
        let width = proposal.width ?? 0
        return CGSize(
            width: max(minimumWidth(cache), width.isFinite ? width : 0),
            height: cache.map(\.height).max() ?? 0
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) {
        guard !cache.isEmpty else { return }
        let extra = max(0, bounds.width - minimumWidth(cache)) / CGFloat(cache.count)
        var x = bounds.minX
        for (button, size) in zip(subviews, cache) {
            let width = size.width + extra
            button.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading,
                         proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width + gap
        }
    }
}

private struct FullLyricsStackKey: Hashable {
    let identity: String
    let layout: FullLyricsLayoutKey
}

private struct FullLyricsRowLayout: Equatable {
    var identity: String?
    var key: FullLyricsLayoutKey = .default
    var frames: [Int: CGRect] = [:]
}

private struct PendingReadingAnchor: Equatable {
    let anchor: FullLyricsReadingAnchor
    let identity: String
    let key: FullLyricsLayoutKey
    let interactionGeneration: UInt64
    let lineOrder: [Int: Int]
}

private struct FullLyricsRowLayoutKey: PreferenceKey {
    static var defaultValue = FullLyricsRowLayout()

    static func reduce(value: inout FullLyricsRowLayout, nextValue: () -> FullLyricsRowLayout) {
        let next = nextValue()
        guard next.identity != nil else { return }
        if value.identity != next.identity || value.key != next.key {
            value = next
        } else {
            value.frames.merge(next.frames) { _, new in new }
        }
    }
}

struct FullLyricsBrowseRow<Lyric: View>: View {
    let timeMs: Int64?
    @ViewBuilder let lyric: Lyric
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var time: String? { timeMs.flatMap(FullLyricsBrowseTime.text) }

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    // Reserve the same header in every row so showing a time does not move text.
                    ZStack(alignment: .trailing) {
                        Text(verbatim: "0:00:00").hidden().accessibilityHidden(true)
                        if let time {
                            Text(verbatim: time)
                                .accessibilityLabel(Text("定位时间"))
                                .accessibilityValue(time)
                        }
                    }
                    .font(.caption2.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.84))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    lyric.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                standardRow
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .overlay(alignment: .leading) {
            if time != nil {
                RoundedRectangle(cornerRadius: 1)
                    .fill(.white.opacity(0.52))
                    .frame(width: 2)
                    .padding(.vertical, 4)
                    .offset(x: -10)
                    .allowsHitTesting(false)
            }
        }
    }

    private var standardRow: some View {
        HStack(spacing: 12) {
            lyric.frame(maxWidth: .infinity, alignment: .leading)
            ZStack {
                if let time {
                    Text(time)
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.74))
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .accessibilityLabel(Text("定位时间"))
                        .accessibilityValue(time)
                }
            }
            // Reserve the same column for every row so the preview cannot rewrap lyrics.
            .frame(width: 54, alignment: .trailing)
        }
    }
}

struct FullLyricsBrowseFooter: View {
    let isBrowsing: Bool
    let onReturnToCurrent: () -> Void
    @ScaledMetric(relativeTo: .caption) private var reservedHeight: CGFloat = 44

    var body: some View {
        // Keep the viewport stable when returning to playback-follow mode.
        ZStack {
            if isBrowsing {
                returnButton
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: reservedHeight)
        .zIndex(1)
    }

    private var returnButton: some View {
        Button(action: onReturnToCurrent) {
            Label("回到当前歌词", systemImage: "location.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .background(.white.opacity(0.12), in: Capsule())
                .overlay {
                    Capsule().stroke(.white.opacity(0.10), lineWidth: 1)
                }
        }
        .buttonStyle(FullLyricsPressStyle())
        .accessibilityIdentifier("fullLyrics.returnToCurrent")
    }
}

private struct PlayerLyricsBackgroundView: View {
    let image: UIImage?

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .saturation(1.15)
                        .brightness(-0.08)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                        .blur(radius: 34)
                        .overlay(Color.black.opacity(0.75))
                } else {
                    LinearGradient(
                        colors: [
                            Color(red: 0.04, green: 0.09, blue: 0.16),
                            Color(red: 0.12, green: 0.18, blue: 0.28),
                            Color(red: 0.02, green: 0.03, blue: 0.06)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }

                LinearGradient(
                    colors: [
                        Color.black.opacity(0.22),
                        Color.black.opacity(0.08),
                        Color.black.opacity(0.82)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }
}

private struct FullLyricsPressStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.96

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressedScale : 1)
            .animation(.spring(response: 0.18, dampingFraction: 0.72), value: configuration.isPressed)
    }
}
