import Combine
import Foundation
import Observation
import UIKit

final class BLEInboundPipeline: @unchecked Sendable {
    private let queue = DispatchQueue(
        label: "com.musicblecontroller.ble-inbound-pipeline",
        qos: .userInitiated
    )

    func submit(_ operation: @escaping @Sendable () -> Void) {
        queue.async(execute: operation)
    }
}

final class BLEStatusObjectBox: @unchecked Sendable {
    let value: [String: Any]
    init(_ value: [String: Any]) { self.value = value }
}

final class ObservableStateSlice<Value: Equatable>: ObservableObject {
    @Published private(set) var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func update(_ newValue: Value) {
        guard value != newValue else { return }
        value = newValue
    }
}

struct BLEConnectionViewState: Equatable {
    var status = "未连接"
    var displayState = "disconnected"
    var healthState = "disconnected"
    var deviceName = "-"
    var characteristicReady = false
    var autoReconnectState = "idle"
}

struct BLEPlaybackViewState: Equatable {
    var title = "-"
    var artist = "-"
    var album = "-"
    var isPlaying = false
    var positionMs: Int64 = 0
    var displayPositionMs: Int64 = 0
    var durationMs: Int64 = 0
    var seekPositionMs: Int64 = 0
    var isSeeking = false
    var volumeCurrent = 0
    var volumeMax = 0
    var volumeSeekValue = 0
    var isVolumeSeeking = false
}

struct BLELyricsViewState: Equatable {
    var lyric = ""
    var fullLyrics: [LyricLine] = []
    var fullLyricsTrackId = ""
    var isCurrent = false
    var isReceiving = false
    var currentWordLineIndex = -1
    var currentWordIndex = -1
    var loadingStage: LyricLoadingStage = .idle
    var translationState: LyricSecondaryLoadState = .idle
    var romanizationState: LyricSecondaryLoadState = .idle
}

struct BLEArtworkViewState: Equatable {
    var image: UIImage?
    var displayQuality: ArtworkDisplayQuality = .placeholder
    var enhancementStatus = ArtworkEnhancementDebugStatus()
    var isRestoredSnapshot = false
    var loadingStage: ArtworkLoadingStage = .idle

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.image === rhs.image &&
            lhs.displayQuality == rhs.displayQuality &&
            lhs.enhancementStatus == rhs.enhancementStatus &&
            lhs.isRestoredSnapshot == rhs.isRestoredSnapshot &&
            lhs.loadingStage == rhs.loadingStage
    }
}

struct BLEDiagnosticsViewState: Equatable {
    var logCount = 0
    var connectionAttemptId = "-"
    var lastHardReconnectReason = "-"
    var remoteLogInProgress = false
    var mediaDumpInProgress = false
    var lyricDiagnosticLoading = false
}

enum BLEBluetoothAvailability: String, Equatable {
    case unknown
    case available
    case poweredOff
    case unauthorized
    case unsupported
    case resetting
}

enum BLEConnectionFailure: String, Equatable {
    case deviceNotFound
    case timeout
    case serviceUnavailable
    case incompatibleProtocol
    case connectionLost
    case unknown
}

enum BLEConnectionPresentationState: Equatable {
    case unavailable(BLEBluetoothAvailability)
    case disconnected(lastDeviceName: String?)
    case scanning
    case connecting(deviceName: String?)
    case reconnecting(deviceName: String?, attempt: Int)
    case connected(deviceName: String, health: String)
    case failed(BLEConnectionFailure)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

struct BLEPlaybackMetadataState: Equatable {
    var title = "-"
    var artist = "-"
    var album = "-"
}

struct BLEPlaybackTimelineState: Equatable {
    var isPlaying = false
    var positionMs: Int64 = 0
    var displayPositionMs: Int64 = 0
    var durationMs: Int64 = 0
    var seekPositionMs: Int64 = 0
    var isSeeking = false
}

struct BLEVolumeViewState: Equatable {
    var current = 0
    var maximum = 0
    var seekValue = 0
    var isSeeking = false
}

/// Volume uses the existing single-flight command queue. Only an actual
/// write and a matching Sony report can suppress the final slider command.
struct VolumeInteraction {
    struct Request: Equatable {
        let value: Int
        let final: Bool
        let createdMs: Int64
    }
    enum Dispatch: Equatable {
        case none
        case wait(Int64)
        case send(Request)
    }

    private static let throttleMs: Int64 = 120
    private static let requestLifetimeMs: Int64 = 1_000
    static let releaseHoldMs: Int64 = 650

    private(set) var view = BLEVolumeViewState()
    private(set) var pending: Request?
    private(set) var inFlight: UInt64?
    private(set) var holdUntilMs: Int64?
    private var remote = 0
    private var changed = false
    private var lastStartMs: Int64?
    private var written: Int?
    private var writeSucceeded = false
    private var echoed = false

    private func confirmed(_ value: Int) -> Bool {
        writeSucceeded && echoed && written == value
    }

    mutating func receive(current: Int, maximum: Int, nowMs: Int64) {
        let limit = max(0, maximum)
        remote = min(max(0, current), limit)
        if limit != view.maximum {
            // New output route or range. Cancel a drag in the old scale,
            // keeping any transport write in flight until its own callback.
            view = BLEVolumeViewState(current: remote, maximum: limit, seekValue: remote)
            changed = false
            pending = nil
            holdUntilMs = nil
            written = nil
            return
        }
        echoed = written == remote
        guard !view.isSeeking else { return }
        if let deadline = holdUntilMs, nowMs < deadline, remote != view.seekValue {
            return // remember the newest report but don't snap back mid-release
        }
        if let request = pending, request.final, confirmed(request.value) { pending = nil }
        holdUntilMs = nil
        view.current = remote
        view.seekValue = remote
    }

    mutating func begin() {
        guard view.maximum > 0, !view.isSeeking else { return }
        view.seekValue = view.current
        view.isSeeking = true
        changed = false
    }

    @discardableResult
    mutating func drag(_ value: Double, nowMs: Int64) -> Bool {
        guard value.isFinite, view.maximum > 0 else { return false }
        begin()
        let rounded = max(0, value.rounded())
        let target = rounded >= Double(view.maximum) ? view.maximum : Int(rounded)
        guard target != view.seekValue else { return false }
        changed = true
        holdUntilMs = nil
        view.seekValue = target
        pending = Request(value: target, final: false, createdMs: nowMs)
        return true
    }

    mutating func cancel() {
        guard view.isSeeking else { return }
        view.isSeeking = false
        if changed {
            // Drop only the unsent preview. An accepted write must finish
            // normally and a later Sony report remains authoritative.
            pending = nil
            changed = false
        }
        if holdUntilMs == nil {
            view.current = remote
            view.seekValue = remote
        }
    }

    mutating func finish(nowMs: Int64) {
        guard view.isSeeking else { return }
        view.isSeeking = false
        guard changed else {
            if holdUntilMs == nil {
                view.current = remote
                view.seekValue = remote
            }
            return
        }
        changed = false
        view.current = view.seekValue
        pending = nil
        if confirmed(view.seekValue) { return }
        holdUntilMs = nowMs + Self.releaseHoldMs
        pending = Request(value: view.seekValue, final: true, createdMs: nowMs)
    }

    mutating func expireHold(nowMs: Int64) {
        guard let until = holdUntilMs, nowMs >= until else { return }
        holdUntilMs = nil
        guard !view.isSeeking else { return }
        view.current = remote
        view.seekValue = remote
    }

    mutating func next(nowMs: Int64, busy: Bool) -> Dispatch {
        guard let request = pending else { return .none }
        guard nowMs - request.createdMs <= Self.requestLifetimeMs,
              !request.final || !confirmed(request.value) else {
            pending = nil
            return .none
        }
        guard !busy, inFlight == nil else { return .none }
        // If that exact preview has just succeeded, allow its corresponding
        // report to arrive. A failed write or a new final target never waits.
        if let start = lastStartMs, !request.final || (written == request.value && writeSucceeded) {
            let remaining = Self.throttleMs - (nowMs - start)
            if remaining > 0 { return .wait(remaining) }
        }
        pending = nil
        return .send(request)
    }

    mutating func started(seq: UInt64, value: Int, nowMs: Int64) {
        inFlight = seq
        written = value
        lastStartMs = nowMs
        writeSucceeded = false
        echoed = false
    }

    mutating func completed(seq: UInt64, success: Bool) {
        guard inFlight == seq else { return }
        inFlight = nil
        writeSucceeded = success
    }
}

struct BLELiveLyricState: Equatable {
    var text = ""
    var currentWordLineIndex = -1
    var currentWordIndex = -1
    var loadingStage: LyricLoadingStage = .idle
}

struct BLEFullLyricsViewState: Equatable {
    var lines: [LyricLine] = []
    var trackId = ""
    var isCurrent = false
    var isReceiving = false
    var translationState: LyricSecondaryLoadState = .idle
    var romanizationState: LyricSecondaryLoadState = .idle
}

@Observable
final class ConnectionStore {
    private(set) var state = BLEConnectionViewState()
    private(set) var presentation: BLEConnectionPresentationState = .disconnected(lastDeviceName: nil)

    func update(
        state newState: BLEConnectionViewState,
        presentation newPresentation: BLEConnectionPresentationState
    ) {
        if state != newState { state = newState }
        if presentation != newPresentation { presentation = newPresentation }
    }
}

@Observable
final class PlaybackStore {
    private(set) var metadata = BLEPlaybackMetadataState()
    private(set) var timeline = BLEPlaybackTimelineState()
    private(set) var volume = BLEVolumeViewState()

    func updateMetadata(_ value: BLEPlaybackMetadataState) {
        if metadata != value { metadata = value }
    }

    func updateTimeline(_ value: BLEPlaybackTimelineState) {
        if timeline != value { timeline = value }
    }

    func updateVolume(_ value: BLEVolumeViewState) {
        if volume != value { volume = value }
    }
}

@Observable
final class LyricsStore {
    private(set) var live = BLELiveLyricState()
    private(set) var document = BLEFullLyricsViewState()
    private(set) var documentRevision: UInt64 = 0
    private(set) var layoutRevision: UInt64 = 0
    private(set) var floatingPlaybackControlState: LyricsPlaybackControlState = .idle

    func updateFloatingPlaybackControlState(_ value: LyricsPlaybackControlState) {
        if floatingPlaybackControlState != value { floatingPlaybackControlState = value }
    }

    func updateLive(_ value: BLELiveLyricState) {
        if live != value { live = value }
    }

    func updateDocument(_ value: BLEFullLyricsViewState) {
        guard document != value else { return }
        // Progress, queueing and retry updates do not change line geometry.
        // Preserve the reader's anchor and cached heights across these ticks.
        if document.trackId != value.trackId || document.isCurrent != value.isCurrent ||
            document.lines != value.lines {
            layoutRevision &+= 1
        }
        document = value
        documentRevision &+= 1
    }
}

@Observable
final class ArtworkStore {
    private(set) var state = BLEArtworkViewState()

    func update(_ value: BLEArtworkViewState) {
        if state != value { state = value }
    }
}

@Observable
final class DiagnosticsStore {
    private(set) var state = BLEDiagnosticsViewState()

    func update(_ value: BLEDiagnosticsViewState) {
        if state != value { state = value }
    }
}

struct BLEProtocolV3Features: OptionSet, Equatable, Sendable {
    let rawValue: Int

    static let statusMetaV1 = Self(rawValue: 1 << 0)
    static let structuredErrorV1 = Self(rawValue: 1 << 1)
    static let mediaLoadStateV1 = Self(rawValue: 1 << 2)
    static let mediaCacheValidationV1 = Self(rawValue: 1 << 3)
    static let all: Self = [
        .statusMetaV1,
        .structuredErrorV1,
        .mediaLoadStateV1,
        .mediaCacheValidationV1
    ]
}

struct BLEProtocolV2Features: OptionSet, Equatable, Sendable {
    let rawValue: Int

    static let albumArtBinary = Self(rawValue: 1 << 0)
    static let fullLyricsZlib = Self(rawValue: 1 << 1)
    static let lyricWindow = Self(rawValue: 1 << 2)
    static let ping = Self(rawValue: 1 << 3)
    static let clockSyncV1 = Self(rawValue: 1 << 4)
    static let transferRetry = Self(rawValue: 1 << 5)
}

struct BLECapabilitiesAck: Equatable, Sendable {
    var protocolVersion = 1
    var v2Features: BLEProtocolV2Features = []
    var v3Features: BLEProtocolV3Features = []
    var sessionId: String?
}

struct BLEStatusMetadata: Equatable, Sendable {
    let sessionId: String
    let eventSequence: UInt64
}

enum BLEEventSequenceObservation: Equatable, Sendable {
    case first
    case inOrder
    case duplicate
    case gap(missing: UInt64)
    case outOfOrder
    case newSession
}

struct BLEEventSequenceDiagnostics: Sendable {
    private(set) var sessionId: String?
    private(set) var highestSequence: UInt64 = 0

    mutating func reset(sessionId: String? = nil) {
        self.sessionId = sessionId
        highestSequence = 0
    }

    mutating func observe(_ metadata: BLEStatusMetadata) -> BLEEventSequenceObservation {
        guard sessionId == metadata.sessionId else {
            let hadSession = sessionId != nil
            sessionId = metadata.sessionId
            highestSequence = metadata.eventSequence
            return hadSession ? .newSession : .first
        }
        if metadata.eventSequence == highestSequence { return .duplicate }
        if metadata.eventSequence < highestSequence { return .outOfOrder }
        let previous = highestSequence
        highestSequence = metadata.eventSequence
        if previous > 0, metadata.eventSequence > previous + 1 {
            return .gap(missing: metadata.eventSequence - previous - 1)
        }
        return previous == 0 ? .first : .inOrder
    }
}

enum TrackIdentityGenerationDecision: Equatable, Sendable {
    case accept
    case acceptSessionReset
    case rejectStale
    case rejectConflict
}

enum TrackIdentityGenerationPolicy {
    static func decision(
        currentTrackId: String,
        currentGeneration: Int64,
        currentSessionId: String,
        incomingTrackId: String,
        incomingGeneration: Int64,
        incomingSessionId: String
    ) -> TrackIdentityGenerationDecision {
        guard currentGeneration > 0, incomingGeneration > 0 else {
            return .accept
        }
        let currentSession = normalizedSessionId(currentSessionId)
        let incomingSession = normalizedSessionId(incomingSessionId)
        if !currentSession.isEmpty,
           !incomingSession.isEmpty,
           currentSession != incomingSession {
            return .acceptSessionReset
        }
        if incomingGeneration < currentGeneration {
            return .rejectStale
        }
        if incomingGeneration == currentGeneration,
           !currentTrackId.isEmpty,
           !incomingTrackId.isEmpty,
           currentTrackId != incomingTrackId {
            return .rejectConflict
        }
        return .accept
    }

    private static func normalizedSessionId(_ value: String) -> String {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized == "-" ? "" : normalized
    }
}

struct LiveActivityArtworkRevisionFence: Sendable {
    private(set) var current: UInt64 = 0

    mutating func begin() -> UInt64 {
        current &+= 1
        return current
    }

    mutating func invalidate() {
        current &+= 1
    }

    func accepts(_ revision: UInt64) -> Bool {
        revision == current
    }
}

enum BLECommandErrorDomain: String, Equatable, Sendable {
    case `protocol`
    case lyrics
    case artwork
    case history
    case connection
    case unknown
}

struct BLECommandErrorPayload: Equatable, Sendable {
    let sequence: UInt64?
    let command: String
    let domain: BLECommandErrorDomain
    let code: String
    let retryable: Bool
    let retryAfterMs: Int64?
    let trackId: String?
    let generation: Int64?
    let metadata: BLEStatusMetadata?
}

enum BLEMediaResource: String, Equatable, Sendable {
    case lyrics
    case artwork
}

enum BLEMediaLoadStage: String, Equatable, Sendable {
    case waiting
    case preparing
    case transferring
    case ready
    case unavailable
    case failed
}

struct BLEMediaLoadPayload: Equatable, Sendable {
    let resource: BLEMediaResource
    let stage: BLEMediaLoadStage
    let reason: String
    let retryable: Bool
    let retryAfterMs: Int64?
    let trackId: String
    let generation: Int64?
    let metadata: BLEStatusMetadata?

    var deduplicationKey: String {
        "\(trackId)|\(generation ?? -1)|\(resource.rawValue)|\(stage.rawValue)|\(reason)"
    }
}

enum BLEProtocolV3Parser {
    static let maximumJSONNotifyBytes = 64 * 1_024

    static func jsonObject(from data: Data) -> [String: Any]? {
        guard !data.isEmpty, data.count <= maximumJSONNotifyBytes else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func capabilitiesAck(from object: [String: Any]) -> BLECapabilitiesAck {
        let protocolVersion = int(object["protocolVersion"], default: 1)
        if protocolVersion >= 3, object["f2"] != nil {
            return BLECapabilitiesAck(
                protocolVersion: protocolVersion,
                v2Features: BLEProtocolV2Features(rawValue: int(object["f2"])),
                v3Features: BLEProtocolV3Features(rawValue: int(object["f3"])),
                sessionId: nonEmptyString(object["sid"])
            )
        }

        var v2: BLEProtocolV2Features = []
        if bool(object["albumArtBinary"]) { v2.insert(.albumArtBinary) }
        if bool(object["fullLyricsZlib"]) { v2.insert(.fullLyricsZlib) }
        if bool(object["lyricWindow"]) { v2.insert(.lyricWindow) }
        if bool(object["ping"]) { v2.insert(.ping) }
        if bool(object["clockSyncV1"]) { v2.insert(.clockSyncV1) }
        if bool(object["transferRetry"]) { v2.insert(.transferRetry) }
        return BLECapabilitiesAck(protocolVersion: protocolVersion, v2Features: v2)
    }

    static func statusMetadata(from object: [String: Any]) -> BLEStatusMetadata? {
        guard let sessionId = nonEmptyString(object["sid"]),
              let sequence = uint64(object["es"]) else {
            return nil
        }
        return BLEStatusMetadata(sessionId: sessionId, eventSequence: sequence)
    }

    static func commandError(from object: [String: Any]) -> BLECommandErrorPayload? {
        guard let command = nonEmptyString(object["cmd"]),
              let code = nonEmptyString(object["code"]) else {
            return nil
        }
        return BLECommandErrorPayload(
            sequence: uint64(object["seq"]),
            command: command,
            domain: BLECommandErrorDomain(
                rawValue: nonEmptyString(object["domain"]) ?? ""
            ) ?? .unknown,
            code: code,
            retryable: bool(object["retryable"]),
            retryAfterMs: int64(object["retryAfterMs"]),
            trackId: nonEmptyString(object["trackId"]),
            generation: int64(object["generation"]),
            metadata: statusMetadata(from: object)
        )
    }

    static func mediaLoadState(from object: [String: Any]) -> BLEMediaLoadPayload? {
        guard let resourceRaw = nonEmptyString(object["resource"]),
              let resource = BLEMediaResource(rawValue: resourceRaw),
              let stageRaw = nonEmptyString(object["stage"]),
              let stage = BLEMediaLoadStage(rawValue: stageRaw),
              let trackId = nonEmptyString(object["trackId"]) else {
            return nil
        }
        return BLEMediaLoadPayload(
            resource: resource,
            stage: stage,
            reason: nonEmptyString(object["reason"]) ?? "unknown",
            retryable: bool(object["retryable"]),
            retryAfterMs: int64(object["retryAfterMs"]),
            trackId: trackId,
            generation: int64(object["generation"]),
            metadata: statusMetadata(from: object)
        )
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        let text: String?
        if let value = value as? String {
            text = value
        } else if let value = value as? NSNumber {
            text = value.stringValue
        } else {
            text = nil
        }
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func bool(_ value: Any?) -> Bool {
        if let value = value as? Bool { return value }
        if let value = value as? NSNumber { return value.boolValue }
        if let value = value as? String { return value == "true" || value == "1" }
        return false
    }

    private static func int(_ value: Any?, default defaultValue: Int = 0) -> Int {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String, let result = Int(value) { return result }
        return defaultValue
    }

    private static func int64(_ value: Any?) -> Int64? {
        if let value = value as? Int64 { return value }
        if let value = value as? Int { return Int64(value) }
        if let value = value as? NSNumber { return value.int64Value }
        if let value = value as? String { return Int64(value) }
        return nil
    }

    private static func uint64(_ value: Any?) -> UInt64? {
        if let value = value as? UInt64 { return value }
        if let value = value as? Int, value >= 0 { return UInt64(value) }
        if let value = value as? NSNumber { return value.uint64Value }
        if let value = value as? String { return UInt64(value) }
        return nil
    }
}

enum PlaybackClockPolicy {
    static func shouldRun(
        isPlaying: Bool,
        durationMs: Int64,
        appLifecycleState: String
    ) -> Bool {
        isPlaying && durationMs > 0 && appLifecycleState == "active"
    }

    static func refreshInterval(
        for mode: PlaybackPerformanceMode,
        isLowPowerModeEnabled: Bool
    ) -> TimeInterval {
        switch mode {
        case .smooth:
            return 0.1
        case .automatic:
            return isLowPowerModeEnabled ? 0.5 : 0.25
        case .powerSaving:
            return 0.5
        }
    }
}

typealias PlaybackProgressTimerScheduler = (TimeInterval, @escaping () -> Void) -> AnyCancellable

enum PlaybackProgressTimer {
    static func schedule(every interval: TimeInterval, action: @escaping () -> Void) -> AnyCancellable {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in action() }
        RunLoop.main.add(timer, forMode: .common)
        return AnyCancellable { timer.invalidate() }
    }
}

/// System state shared by progress sampling and its lyric/spectrum consumers.
/// It is deliberately separate from persisted user preferences.
final class PlaybackPowerState: ObservableObject {
    static let shared = PlaybackPowerState()

    @Published private(set) var isLowPowerModeEnabled: Bool

    private let notificationCenter: NotificationCenter
    private let readLowPowerMode: () -> Bool
    private var observers: [NSObjectProtocol] = []

    init(
        notificationCenter: NotificationCenter = .default,
        isLowPowerModeEnabled: @escaping () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled }
    ) {
        self.notificationCenter = notificationCenter
        self.readLowPowerMode = isLowPowerModeEnabled
        self.isLowPowerModeEnabled = isLowPowerModeEnabled()
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange,
                     UIApplication.didBecomeActiveNotification] {
            observers.append(notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refresh()
            })
        }
    }

    func refresh() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.refresh() }
            return
        }
        let enabled = readLowPowerMode()
        guard isLowPowerModeEnabled != enabled else { return }
        isLowPowerModeEnabled = enabled
    }

    deinit {
        observers.forEach(notificationCenter.removeObserver)
    }
}

struct MonotonicClockSyncSnapshot: Equatable {
    let localMinusServerMs: Double
    let bestRoundTripMs: Int64
    let offsetJitterMs: Int64
    let sampleCount: Int
    let isConfident: Bool
}

struct MonotonicClockSynchronizer {
    private struct Sample {
        let localMinusServerMs: Double
        let roundTripMs: Int64
        let receivedAtLocalMs: Int64
    }

    private var samples: [Sample] = []
    private(set) var snapshot: MonotonicClockSyncSnapshot?

    mutating func reset() {
        samples.removeAll(keepingCapacity: true)
        snapshot = nil
    }

    @discardableResult
    mutating func record(
        clientSendElapsedMs: Int64,
        serverReceiveElapsedMs: Int64,
        serverSendElapsedMs: Int64,
        clientReceiveElapsedMs: Int64
    ) -> MonotonicClockSyncSnapshot? {
        guard clientSendElapsedMs > 0,
              serverReceiveElapsedMs > 0,
              serverSendElapsedMs >= serverReceiveElapsedMs,
              clientReceiveElapsedMs >= clientSendElapsedMs else {
            return snapshot
        }
        let serverProcessingMs = serverSendElapsedMs - serverReceiveElapsedMs
        let roundTripMs = clientReceiveElapsedMs - clientSendElapsedMs - serverProcessingMs
        guard roundTripMs >= 0, roundTripMs <= Self.maximumAcceptedRoundTripMs else {
            return snapshot
        }
        let localMinusServerMs = (
            Double(clientSendElapsedMs - serverReceiveElapsedMs) +
                Double(clientReceiveElapsedMs - serverSendElapsedMs)
        ) / 2.0
        samples.removeAll {
            clientReceiveElapsedMs - $0.receivedAtLocalMs > Self.sampleLifetimeMs
        }
        samples.append(
            Sample(
                localMinusServerMs: localMinusServerMs,
                roundTripMs: roundTripMs,
                receivedAtLocalMs: clientReceiveElapsedMs
            )
        )
        if samples.count > Self.maximumSamples {
            samples.removeFirst(samples.count - Self.maximumSamples)
        }

        let best = Array(samples.sorted { $0.roundTripMs < $1.roundTripMs }.prefix(3))
        guard let minimumRoundTrip = best.map(\.roundTripMs).min() else {
            snapshot = nil
            return nil
        }
        let sortedOffsets = best.map(\.localMinusServerMs).sorted()
        let offset: Double
        if sortedOffsets.count == 2 {
            offset = (sortedOffsets[0] + sortedOffsets[1]) / 2.0
        } else {
            offset = sortedOffsets[sortedOffsets.count / 2]
        }
        let jitter = Int64(
            ((sortedOffsets.last ?? offset) - (sortedOffsets.first ?? offset)).rounded()
        )
        let value = MonotonicClockSyncSnapshot(
            localMinusServerMs: offset,
            bestRoundTripMs: minimumRoundTrip,
            offsetJitterMs: max(jitter, 0),
            sampleCount: samples.count,
            isConfident: samples.count >= 3 &&
                minimumRoundTrip <= Self.confidentRoundTripMs &&
                jitter <= Self.confidentOffsetJitterMs
        )
        snapshot = value
        return value
    }

    func transportAgeMs(
        serverSampleElapsedMs: Int64,
        localReceiveElapsedMs: Int64
    ) -> Int64? {
        guard serverSampleElapsedMs > 0,
              let snapshot,
              snapshot.isConfident else {
            return nil
        }
        let mappedLocalSample = Double(serverSampleElapsedMs) + snapshot.localMinusServerMs
        return Int64((Double(localReceiveElapsedMs) - mappedLocalSample).rounded())
    }

    private static let maximumAcceptedRoundTripMs: Int64 = 1_500
    private static let confidentRoundTripMs: Int64 = 300
    private static let confidentOffsetJitterMs: Int64 = 100
    private static let sampleLifetimeMs: Int64 = 5 * 60 * 1_000
    private static let maximumSamples = 12
}

enum RemotePlaybackAnchorResolution: Equatable {
    case unavailable
    case stale(transportAgeMs: Int64)
    case resolved(positionMs: Int64, transportAgeMs: Int64)
}

enum RemotePlaybackAnchorPolicy {
    static let staleTransportAgeMs: Int64 = 1_500

    static func resolve(
        remotePositionMs: Int64,
        serverSampleElapsedMs: Int64,
        localReceiveElapsedMs: Int64,
        playbackSpeed: Double,
        isPlaying: Bool,
        durationMs: Int64,
        synchronizer: MonotonicClockSynchronizer
    ) -> RemotePlaybackAnchorResolution {
        guard let measuredAge = synchronizer.transportAgeMs(
            serverSampleElapsedMs: serverSampleElapsedMs,
            localReceiveElapsedMs: localReceiveElapsedMs
        ) else {
            return .unavailable
        }
        return resolve(
            remotePositionMs: remotePositionMs,
            measuredTransportAgeMs: measuredAge,
            playbackSpeed: playbackSpeed,
            isPlaying: isPlaying,
            durationMs: durationMs
        )
    }

    static func resolve(
        remotePositionMs: Int64,
        measuredTransportAgeMs measuredAge: Int64,
        playbackSpeed: Double,
        isPlaying: Bool,
        durationMs: Int64
    ) -> RemotePlaybackAnchorResolution {
        guard measuredAge >= -75 else { return .unavailable }
        let transportAgeMs = max(measuredAge, 0)
        guard transportAgeMs <= staleTransportAgeMs else {
            return .stale(transportAgeMs: transportAgeMs)
        }
        let normalizedSpeed = playbackSpeed.isFinite && playbackSpeed > 0
            ? playbackSpeed
            : 1.0
        let advanceMs = isPlaying
            ? Int64((Double(transportAgeMs) * normalizedSpeed).rounded())
            : 0
        let projected = remotePositionMs + advanceMs
        let position = durationMs > 0
            ? min(max(projected, 0), durationMs)
            : max(projected, 0)
        return .resolved(positionMs: position, transportAgeMs: transportAgeMs)
    }

    static func smoothedPosition(
        currentPositionMs: Int64,
        targetPositionMs: Int64,
        force: Bool = false
    ) -> Int64 {
        guard !force else { return targetPositionMs }
        let delta = targetPositionMs - currentPositionMs
        switch abs(delta) {
        case 0..<80:
            return currentPositionMs
        case 80...400:
            return currentPositionMs + delta / 2
        default:
            return targetPositionMs
        }
    }
}

enum CurrentWordOrderingDecision: String, Equatable {
    case accept = "ACCEPT"
    case generationMismatch = "GENERATION_MISMATCH"
    case sequenceOld = "SEQUENCE_OLD"
    case positionStale = "POSITION_STALE"
    case duplicate = "DUPLICATE"
}

struct CurrentWordOrderingFence {
    private(set) var generation: Int64 = -1
    private(set) var sequence: Int64 = -1
    private(set) var positionMs: Int64 = -1

    mutating func shouldAccept(
        generation incomingGeneration: Int64,
        sequence incomingSequence: Int64,
        positionMs incomingPositionMs: Int64
    ) -> Bool {
        decision(
            generation: incomingGeneration,
            sequence: incomingSequence,
            positionMs: incomingPositionMs
        ) == .accept
    }

    mutating func decision(
        generation incomingGeneration: Int64,
        sequence incomingSequence: Int64,
        positionMs incomingPositionMs: Int64
    ) -> CurrentWordOrderingDecision {
        if incomingGeneration > 0, incomingSequence > 0 {
            if incomingGeneration < generation {
                return .generationMismatch
            }
            if incomingGeneration == generation, incomingSequence < sequence {
                return .sequenceOld
            }
            if incomingGeneration == generation, incomingSequence == sequence {
                return .duplicate
            }
        }
        if positionMs >= 0,
           incomingPositionMs < positionMs,
           positionMs - incomingPositionMs <= 1_500 {
            return .positionStale
        }
        if incomingGeneration > 0, incomingSequence > 0 {
            generation = incomingGeneration
            sequence = incomingSequence
        }
        positionMs = incomingPositionMs
        return .accept
    }

    mutating func reset() {
        generation = -1
        sequence = -1
        positionMs = -1
    }
}

enum RealtimeHandoffTriggerType: String, Equatable {
    case iosNext = "IOS_NEXT"
    case iosPrevious = "IOS_PREVIOUS"
    case sonyMediaSessionNext = "SONY_MEDIA_SESSION_NEXT"
    case naturalAutoplay = "NATURAL_AUTOPLAY"
    case sonyLocalControl = "SONY_LOCAL_CONTROL"
    case unknown = "UNKNOWN"
}

struct RealtimeHandoffContext: Equatable {
    let handoffId: String
    let triggerType: RealtimeHandoffTriggerType
    let commandSeq: Int64?
    let commandType: String?
    let createdMonoMs: Int64
    var trackId: String?
    var generation: Int64?
}

struct RealtimeHandoffCorrelation {
    private static let pendingTTLms: Int64 = 15_000
    private(set) var pending: RealtimeHandoffContext?
    private(set) var current: RealtimeHandoffContext?
    private var nextLocalId: UInt64 = 0

    mutating func registerCommand(
        sequence: Int64,
        command: String,
        monoMs: Int64
    ) -> RealtimeHandoffContext? {
        let trigger: RealtimeHandoffTriggerType
        switch command {
        case "NEXT": trigger = .iosNext
        case "PREVIOUS": trigger = .iosPrevious
        default: return nil
        }
        let context = RealtimeHandoffContext(
            handoffId: "command-\(sequence)",
            triggerType: trigger,
            commandSeq: sequence,
            commandType: command,
            createdMonoMs: monoMs,
            trackId: nil,
            generation: nil
        )
        pending = context
        return context
    }

    mutating func contextForInbound(monoMs: Int64) -> RealtimeHandoffContext? {
        expirePending(monoMs: monoMs)
        return pending ?? current
    }

    func context(for trackId: String) -> RealtimeHandoffContext? {
        guard current?.trackId == trackId else { return nil }
        return current
    }

    func commandContext(sequence: Int64) -> RealtimeHandoffContext? {
        if pending?.commandSeq == sequence { return pending }
        if current?.commandSeq == sequence { return current }
        return nil
    }

    mutating func acceptTrack(
        trackId: String,
        generation: Int64,
        monoMs: Int64
    ) -> RealtimeHandoffContext {
        expirePending(monoMs: monoMs)
        var accepted = pending ?? localContext(monoMs: monoMs)
        accepted.trackId = trackId
        accepted.generation = generation
        pending = nil
        current = accepted
        return accepted
    }

    mutating func reset() {
        pending = nil
        current = nil
    }

    private mutating func expirePending(monoMs: Int64) {
        guard let pending,
              monoMs - pending.createdMonoMs > Self.pendingTTLms else { return }
        self.pending = nil
    }

    private mutating func localContext(monoMs: Int64) -> RealtimeHandoffContext {
        nextLocalId &+= 1
        return RealtimeHandoffContext(
            handoffId: "ios-\(monoMs)-\(nextLocalId)",
            triggerType: .unknown,
            commandSeq: nil,
            commandType: nil,
            createdMonoMs: monoMs,
            trackId: nil,
            generation: nil
        )
    }
}

// MARK: - V4 realtime latency trace

struct RealtimeTraceEvent: Equatable {
    let sequence: UInt64
    let side: String
    let stage: String
    let monoMs: Int64
    let commandSeq: Int64?
    let commandType: String?
    let trackId: String?
    let generation: Int64?
    let transferId: String?
    let payloadType: String?
    let queueWaitMs: Int64?
    let processingMs: Int64?
    let chunkIndex: Int?
    let chunkCount: Int?
    let result: String?
    let reason: String?
    let handoffId: String?
    let triggerType: String?
    let positionAnchorMs: Int64?
    let lineIndex: Int?
    let wordTimingStatus: String?
    let cacheSource: String?
    let failureReason: String?

    var logLine: String {
        let fields: [(String, String)] = [
            ("side", side),
            ("stage", stage),
            ("monoMs", String(monoMs)),
            ("commandSeq", commandSeq.map(String.init) ?? "-"),
            ("commandType", commandType ?? "-"),
            ("trackId", trackId ?? "-"),
            ("generation", generation.map(String.init) ?? "-"),
            ("transferId", transferId ?? "-"),
            ("payloadType", payloadType ?? "-"),
            ("queueWaitMs", queueWaitMs.map(String.init) ?? "-"),
            ("processingMs", processingMs.map(String.init) ?? "-"),
            ("chunkIndex", chunkIndex.map(String.init) ?? "-"),
            ("chunkCount", chunkCount.map(String.init) ?? "-"),
            ("result", result ?? "-"),
            ("reason", reason ?? "-"),
            ("handoffId", handoffId ?? "-"),
            ("triggerType", triggerType ?? "-"),
            ("positionAnchorMs", positionAnchorMs.map(String.init) ?? "-"),
            ("lineIndex", lineIndex.map(String.init) ?? "-"),
            ("wordTimingStatus", wordTimingStatus ?? "-"),
            ("cacheSource", cacheSource ?? "-"),
            ("failureReason", failureReason ?? "-")
        ]
        return "[RealtimeTrace] " + fields
            .map { "\($0.0)=\(Self.safe($0.1))" }
            .joined(separator: " ")
    }

    private static func safe(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: "-_.:/")
        )
        return String(
            value.unicodeScalars.prefix(96).map { scalar in
                allowed.contains(scalar) ? Character(String(scalar)) : "_"
            }
        )
    }
}

final class RealtimeTraceBuffer {
    typealias MonotonicClock = () -> Int64

    let capacity: Int
    private let clock: MonotonicClock
    private let lock = NSLock()
    private var storage: [RealtimeTraceEvent?]
    private var nextIndex = 0
    private var storedCount = 0
    private var nextSequence: UInt64 = 0
    private var lastMonoMs: Int64 = 0

    init(
        capacity: Int = 2_048,
        clock: @escaping MonotonicClock = {
            Int64(ProcessInfo.processInfo.systemUptime * 1_000)
        }
    ) {
        self.capacity = max(capacity, 1)
        self.clock = clock
        storage = Array(repeating: nil, count: max(capacity, 1))
    }

    @discardableResult
    func append(
        side: String = "ios",
        stage: String,
        monoMs suppliedMonoMs: Int64? = nil,
        commandSeq: Int64? = nil,
        commandType: String? = nil,
        trackId: String? = nil,
        generation: Int64? = nil,
        transferId: String? = nil,
        payloadType: String? = nil,
        queueWaitMs: Int64? = nil,
        processingMs: Int64? = nil,
        chunkIndex: Int? = nil,
        chunkCount: Int? = nil,
        result: String? = nil,
        reason: String? = nil,
        handoffId: String? = nil,
        triggerType: String? = nil,
        positionAnchorMs: Int64? = nil,
        lineIndex: Int? = nil,
        wordTimingStatus: String? = nil,
        cacheSource: String? = nil,
        failureReason: String? = nil
    ) -> RealtimeTraceEvent {
        lock.lock()
        defer { lock.unlock() }
        let sampled = suppliedMonoMs ?? clock()
        let monoMs = max(sampled, lastMonoMs)
        lastMonoMs = monoMs
        nextSequence &+= 1
        let event = RealtimeTraceEvent(
            sequence: nextSequence,
            side: side,
            stage: stage,
            monoMs: monoMs,
            commandSeq: commandSeq,
            commandType: commandType,
            trackId: trackId,
            generation: generation,
            transferId: transferId,
            payloadType: payloadType,
            queueWaitMs: queueWaitMs,
            processingMs: processingMs,
            chunkIndex: chunkIndex,
            chunkCount: chunkCount,
            result: result,
            reason: reason,
            handoffId: handoffId,
            triggerType: triggerType,
            positionAnchorMs: positionAnchorMs,
            lineIndex: lineIndex,
            wordTimingStatus: wordTimingStatus,
            cacheSource: cacheSource,
            failureReason: failureReason
        )
        storage[nextIndex] = event
        nextIndex = (nextIndex + 1) % capacity
        storedCount = min(storedCount + 1, capacity)
        return event
    }

    func snapshot() -> [RealtimeTraceEvent] {
        lock.lock()
        defer { lock.unlock() }
        guard storedCount > 0 else { return [] }
        let start = storedCount == capacity ? nextIndex : 0
        return (0..<storedCount).compactMap { offset in
            storage[(start + offset) % capacity]
        }
    }

    func clear() {
        lock.lock()
        storage = Array(repeating: nil, count: capacity)
        nextIndex = 0
        storedCount = 0
        lastMonoMs = 0
        lock.unlock()
    }
}

final class RealtimeTraceStore {
    static let shared = RealtimeTraceStore()

    let buffer: RealtimeTraceBuffer
    var enabled: Bool
    private let logSink: (String) -> Void

    init(
        capacity: Int = 2_048,
        enabled: Bool = {
#if DEBUG
            true
#else
            false
#endif
        }(),
        clock: @escaping RealtimeTraceBuffer.MonotonicClock = {
            Int64(ProcessInfo.processInfo.systemUptime * 1_000)
        },
        logSink: @escaping (String) -> Void = { AppLogStore.shared.append($0) }
    ) {
        buffer = RealtimeTraceBuffer(capacity: capacity, clock: clock)
        self.enabled = enabled
        self.logSink = logSink
    }

    @discardableResult
    func record(
        stage: String,
        monoMs: Int64? = nil,
        commandSeq: Int64? = nil,
        commandType: String? = nil,
        trackId: String? = nil,
        generation: Int64? = nil,
        transferId: String? = nil,
        payloadType: String? = nil,
        queueWaitMs: Int64? = nil,
        processingMs: Int64? = nil,
        chunkIndex: Int? = nil,
        chunkCount: Int? = nil,
        result: String? = nil,
        reason: String? = nil,
        handoffId: String? = nil,
        triggerType: String? = nil,
        positionAnchorMs: Int64? = nil,
        lineIndex: Int? = nil,
        wordTimingStatus: String? = nil,
        cacheSource: String? = nil,
        failureReason: String? = nil
    ) -> RealtimeTraceEvent? {
        guard enabled else { return nil }
        let event = buffer.append(
            stage: stage,
            monoMs: monoMs,
            commandSeq: commandSeq,
            commandType: commandType,
            trackId: trackId,
            generation: generation,
            transferId: transferId,
            payloadType: payloadType,
            queueWaitMs: queueWaitMs,
            processingMs: processingMs,
            chunkIndex: chunkIndex,
            chunkCount: chunkCount,
            result: result,
            reason: reason,
            handoffId: handoffId,
            triggerType: triggerType,
            positionAnchorMs: positionAnchorMs,
            lineIndex: lineIndex,
            wordTimingStatus: wordTimingStatus,
            cacheSource: cacheSource,
            failureReason: failureReason
        )
        logSink(event.logLine)
        return event
    }

    func summary() -> RealtimeTraceSummary {
        RealtimeTraceSummary(events: buffer.snapshot())
    }
}

enum RealtimeTraceStatistics {
    static func percentile(_ values: [Int64], percentile: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let clamped = min(max(percentile, 0), 100)
        let rank = clamped / 100 * Double(sorted.count - 1)
        let lower = Int(rank.rounded(.down))
        let upper = Int(rank.rounded(.up))
        guard lower != upper else { return Double(sorted[lower]) }
        let fraction = rank - Double(lower)
        return Double(sorted[lower]) +
            (Double(sorted[upper] - sorted[lower]) * fraction)
    }
}

enum RealtimeLatencyPolicy {
    static func crossDeviceDuration(
        startMonoMs: Int64,
        endMonoMs: Int64,
        clockTrusted: Bool
    ) -> Int64? {
        guard clockTrusted, endMonoMs >= startMonoMs else { return nil }
        return endMonoMs - startMonoMs
    }
}

struct RealtimeTraceSummary: Equatable {
    let eventCount: Int
    let missingResultCount: Int
    let latestMonoMs: Int64?
    let stageCounts: [String: Int]

    init(events: [RealtimeTraceEvent]) {
        eventCount = events.count
        missingResultCount = events.filter { $0.result == nil }.count
        latestMonoMs = events.last?.monoMs
        stageCounts = Dictionary(grouping: events, by: \.stage)
            .mapValues(\.count)
    }
}
