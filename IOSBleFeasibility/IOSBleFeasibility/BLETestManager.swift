import CoreBluetooth
import Combine
import Foundation
import UIKit

@_silgen_name("uncompress")
private func zlibUncompress(
    _ destination: UnsafeMutablePointer<UInt8>?,
    _ destinationLength: UnsafeMutablePointer<UInt>,
    _ source: UnsafePointer<UInt8>?,
    _ sourceLength: UInt
) -> Int32

private let LIVE_ACTIVITY_PLAY_PAUSE_DEBOUNCE_MS: Int64 = 600
private let LIVE_ACTIVITY_TRACK_SKIP_DEBOUNCE_MS: Int64 = 800
private let LIVE_ACTIVITY_COMMAND_TTL_MS: Int64 = 1_500
private let LIVE_ACTIVITY_WRITE_STALL_MS: Int64 = 2_000
private let AUTO_RECONNECT_LAST_PERIPHERAL_KEY = "lastSonyPeripheralIdentifier"
private let CENTRAL_RESTORE_IDENTIFIER = "com.musicblecontroller.sony.central.v1"
private let DEBUG_SMOKE_LAUNCH_ARGUMENTS_FILE = "SmokeLaunchArguments.txt"
private let FAST_RETRIEVE_CONNECT_TIMEOUT_MS: Int64 = 1_800
private let DEFAULT_CONNECT_TIMEOUT_MS: Int64 = 8_000
private let CONNECTION_HEALTH_TICK_MS: Int64 = 3_000
private let CONNECTION_HEALTH_PLAYING_SUSPECT_MS: Int64 = 15_000
private let CONNECTION_HEALTH_PAUSED_SUSPECT_MS: Int64 = 30_000
private let CONNECTION_HEALTH_PROBE_TIMEOUT_MS: Int64 = 3_000
private let CONNECTION_HEALTH_HARD_RECONNECT_MIN_INTERVAL_MS: Int64 = 5_000
private let CONNECTION_SUBSCRIBE_NOTIFY_TIMEOUT_MS: Int64 = 5_000
private let CORE_BLUETOOTH_RESTORE_TIMEOUT_MS: Int64 = 5_000
private let CONNECTION_DISPLAY_CONNECTED_MIN_HOLD_MS: Int64 = 5_000
private let CONNECTION_DISPLAY_DISCONNECTED_CONFIRM_MS: Int64 = 1_000
private let CONNECTION_RECOVERY_PRESENTATION_GRACE_MS: Int64 = 8_000
private let COMMAND_WRITE_CALLBACK_TIMEOUT_MS: Int64 = 2_500
private let COMMAND_WRITE_RECENT_NOTIFY_GRACE_MS: Int64 = 3_000
private let COMMAND_WRITE_TIMEOUTS_BEFORE_RECONNECT = 2
private let FOREGROUND_LINK_VALIDATION_TIMEOUT_MS: Int64 = 5_000
private let FOREGROUND_INFLIGHT_SETTLE_TIMEOUT_MS: Int64 = 3_000
private let FULL_LYRICS_REQUEST_DEDUP_WINDOW_MS: Int64 = 1_500
private let FULL_LYRICS_REQUEST_START_TIMEOUT_MS: Int64 = 3_000
private let FULL_LYRICS_REQUEST_START_MAX_RETRIES = 2
private let LYRIC_SECONDARY_START_TIMEOUT_MS: Int64 = 3_000
private let LYRIC_SECONDARY_IDLE_TIMEOUT_MS: Int64 = 3_000
private let LYRIC_SECONDARY_TOTAL_TIMEOUT_MS: Int64 = 10_000
private let LYRIC_SECONDARY_MAX_RETRIES = 1
private let LYRIC_SECONDARY_FAILURE_COOLDOWN_MS: Int64 = 10_000
private let CLOCK_SYNC_BOOTSTRAP_SAMPLE_COUNT = 5
private let CLOCK_SYNC_REFRESH_SAMPLE_COUNT = 3
private let CLOCK_SYNC_SAMPLE_SPACING_MS: Int64 = 150
private let CLOCK_SYNC_REFRESH_INTERVAL_MS: Int64 = 120_000
private let CLOCK_SYNC_PROBE_TTL_MS: Int64 = 5_000

enum CommandWriteTimeoutAction: Equatable {
    case suspendUntilForeground
    case extendWithoutAdvancingQueue
    case reconnectPreservingPresentation
    case reconnect
}

enum CommandWriteTimeoutPolicy {
    static func action(
        appIsActive: Bool,
        transportReady: Bool,
        linkRecentlyActive: Bool,
        timeoutCountAfterIncrement: Int,
        reconnectThreshold: Int
    ) -> CommandWriteTimeoutAction {
        guard appIsActive else { return .suspendUntilForeground }
        guard transportReady else { return .reconnect }
        if timeoutCountAfterIncrement < reconnectThreshold {
            return .extendWithoutAdvancingQueue
        }
        return linkRecentlyActive ? .reconnectPreservingPresentation : .reconnect
    }
}

enum CommandWriteQueuePolicy {
    static func canRun(
        appIsActive: Bool,
        isControl: Bool,
        command: String,
        artworkID: String?,
        artworkQuality: String?,
        currentArtworkID: String
    ) -> Bool {
        if appIsActive || isControl { return true }
        return command == "ALBUM_ART_REQUEST" && artworkQuality == "preview" &&
            !currentArtworkID.isEmpty && artworkID == currentArtworkID
    }

    static func shouldDropPending(
        existingCommand: String,
        existingIsProtected: Bool,
        incomingCommand: String,
        incomingIsControl: Bool
    ) -> Bool {
        guard !existingIsProtected else { return false }
        guard existingCommand == "GET_PLAYBACK_STATE" else { return false }
        return incomingIsControl || incomingCommand == existingCommand
    }
}

enum CommandRefreshPolicy {
    static func fallbackDelay(for command: String) -> TimeInterval {
        switch command {
        case "NEXT", "PREVIOUS":
            // QQ Music exposes the new MediaSession identity around 0.8s p95.
            // An earlier GET_PLAYBACK_STATE usually returns the old track and
            // competes with the authoritative TrackInfo/artwork push.
            return 1.0
        default:
            return 0.5
        }
    }
}

enum ClockSyncProbeMediaPolicy {
    static func shouldDefer(
        isFullLyricsReceiving: Bool,
        artworkTransferState: String
    ) -> Bool {
        if isFullLyricsReceiving {
            return true
        }
        switch artworkTransferState.lowercased() {
        case "receiving", "decoding":
            return true
        default:
            return false
        }
    }
}

enum LyricSecondaryLoadState: Equatable {
    case idle
    case waitingForDocument
    case queued
    case loading
    case retrying
    case receiving(completed: Int, total: Int)
    case ready
    case unavailable
    case failed(reason: String, attempt: UUID = UUID())
}

enum LyricSecondaryRetryAction: Equatable {
    case retry
    case markUnavailable
    case markFailed
}

enum LyricSecondaryRetryPolicy {
    static func action(
        explicitlyUnavailable: Bool,
        retryCount: Int,
        maximumRetries: Int = LYRIC_SECONDARY_MAX_RETRIES
    ) -> LyricSecondaryRetryAction {
        if explicitlyUnavailable {
            return .markUnavailable
        }
        return retryCount < maximumRetries ? .retry : .markFailed
    }
}

enum SystemReconnectPolicy {
    static func shouldScheduleManualReconnect(
        autoReconnectEnabled: Bool,
        systemIsReconnecting: Bool
    ) -> Bool {
        autoReconnectEnabled && !systemIsReconnecting
    }
}

struct LyricWord: Identifiable, Equatable {
    let id: Int
    let startMs: Int64
    let durationMs: Int64
    let text: String
}

struct LyricLine: Identifiable, Equatable {
    let index: Int
    let timeMs: Int64
    let durationMs: Int64
    let text: String
    let translation: String?
    let romanization: String?
    let words: [LyricWord]

    var id: Int { index }
}

struct ResolvedLyric: Equatable {
    let trackId: String
    let lineIndex: Int
    let text: String
    let source: String
}

enum LyricSecondaryMode: String, CaseIterable {
    case translation
    case romanization

    func isVisible(in display: LyricDisplayMode) -> Bool {
        self == .translation ? display.showsTranslation : display.showsRomanization
    }
}

private enum AutoReconnectState: String {
    case idle
    case connected
    case reconnectScheduled
    case scanning
    case connecting
    case serviceDiscovering
    case subscribing
    case syncing
    case failed
}

private enum ConnectionHealthState: String {
    case healthy
    case suspect
    case stale
    case disconnected
}

private enum ConnectionDisplayState: String {
    case connected
    case reconnecting
    case disconnected
}

// Main-queue confined by parseStatus. Reference storage avoids making a
// copy of every previously received line and part on every notification.
private final class LyricSecondaryLineParts {
    let partCount: Int
    var parts: [Int: String] = [:]
    init(partCount: Int) { self.partCount = partCount }
}

private final class LyricSecondaryTransfer {
    let trackId: String
    let transferId: String
    let mode: LyricSecondaryMode
    let itemCount: Int
    let requestToken: UUID
    let connectionAttemptId: UUID
    var lines: [Int: LyricSecondaryLineParts] = [:]
    var completed: [Int: String] = [:]

    init(transferId: String, itemCount: Int, request: LyricSecondaryRequest) {
        self.transferId = transferId
        self.itemCount = itemCount
        trackId = request.trackId
        mode = request.mode
        requestToken = request.token
        connectionAttemptId = request.connectionAttemptId
    }
}

struct SecondaryProgressDeadline {
    let started: Int64
    private var idle: Int64
    init(started: Int64) {
        self.started = started
        idle = started + LYRIC_SECONDARY_START_TIMEOUT_MS
    }
    func remaining(at now: Int64) -> Int64 {
        max(0, min(idle, started + LYRIC_SECONDARY_TOTAL_TIMEOUT_MS) - now)
    }
    func valid(at now: Int64) -> Bool { remaining(at: now) > 0 }
    mutating func progress(at now: Int64) -> Bool {
        guard valid(at: now) else { return false }
        idle = now + LYRIC_SECONDARY_IDLE_TIMEOUT_MS
        return true
    }
}

private struct LyricSecondaryRequest {
    let trackId: String
    let mode: LyricSecondaryMode
    let token: UUID
    let connectionAttemptId: UUID
    let retryCount: Int
}

private struct ClockSyncProbe {
    let sequence: UInt64
    let clientSendElapsedMs: Int64
    let clientSendDate: Date
}

private struct DeferredClockSyncProbeBatch {
    let count: Int
    let reason: String
}

final class BLETestManager: NSObject, ObservableObject, @unchecked Sendable {
    private static let logTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    @Published private(set) var appExperienceMode: AppExperienceMode = PreferencesStore.shared.appExperienceMode
    @Published private(set) var mode = "BLE Central / GATT Client"
    @Published private(set) var connectionStatus = "未连接" {
        didSet { syncConnectionStore() }
    }
    @Published private(set) var logs: [String] = [] {
        didSet { syncDiagnosticsStore() }
    }
    @Published private(set) var title = "-" {
        didSet { syncPlaybackMetadataStore() }
    }
    @Published private(set) var artist = "-" {
        didSet { syncPlaybackMetadataStore() }
    }
    @Published private(set) var album = "-" {
        didSet { syncPlaybackMetadataStore() }
    }
    @Published private(set) var lyric = "" {
        didSet { syncLiveLyricsStore() }
    }
    @Published private(set) var fullLyrics: [LyricLine] = [] {
        didSet { syncFullLyricsStore() }
    }
    @Published private(set) var fullLyricsTrackId = "" {
        didSet { syncFullLyricsStore() }
    }
    @Published private(set) var isFullLyricsCurrent = false {
        didSet { syncFullLyricsStore() }
    }
    @Published private(set) var isFullLyricsReceiving = false {
        didSet {
            syncFullLyricsStore()
            if oldValue, !isFullLyricsReceiving {
                resumeDeferredClockSyncProbesIfPossible()
            }
        }
    }
    @Published private(set) var translationLyricsState: LyricSecondaryLoadState = .idle {
        didSet { syncFullLyricsStore() }
    }
    @Published private(set) var romanizationLyricsState: LyricSecondaryLoadState = .idle {
        didSet { syncFullLyricsStore() }
    }
    @Published private(set) var lyricDiagnostic: LyricDiagnostic?
    @Published private(set) var lyricDiagnosticLoading = false {
        didSet { syncDiagnosticsStore() }
    }
    @Published private(set) var lyricDiagnosticLastUpdatedAt: Date?
    @Published private(set) var lyricDiagnosticRequestError: String?
    @Published private(set) var isPlaying = false {
        didSet { syncPlaybackTimelineStore() }
    }
    // A BLE time anchor is one transition. Publish only the complete
    // position through PlaybackStore and the compatibility slice. SwiftUI
    // observes these stores directly, including the diagnostics screen.
    private struct Playhead: Equatable {
        var source: Int64
        var display: Int64
        var seek: Int64
        var seeking: Bool

        init(_ position: Int64 = 0) {
            source = position
            display = position
            seek = position
            seeking = false
        }
    }

    private var playhead = Playhead() {
        didSet { if playhead != oldValue { syncPlaybackTimelineStore() } }
    }
    var positionMs: Int64 { playhead.source }
    var displayPositionMs: Int64 { playhead.display }
    var seekPositionMs: Int64 { playhead.seek }
    var isSeeking: Bool { playhead.seeking }
    @Published private(set) var durationMs: Int64 = 0 {
        didSet { syncPlaybackTimelineStore() }
    }
    private var volumeInteraction = VolumeInteraction() {
        didSet { if oldValue.view != volumeInteraction.view { syncPlaybackVolumeStore() } }
    }
    var volumeCurrent: Int { volumeInteraction.view.current }
    var volumeMax: Int { volumeInteraction.view.maximum }
    var volumeSeekValue: Int { volumeInteraction.view.seekValue }
    var isVolumeSeeking: Bool { volumeInteraction.view.isSeeking }
    @Published private(set) var albumArtImage: UIImage? {
        didSet { syncArtworkStore() }
    }
    @Published private(set) var connectedDeviceName = "-" {
        didSet { syncConnectionStore() }
    }
    @Published private(set) var artworkDisplayQuality: ArtworkDisplayQuality = .placeholder {
        didSet { syncArtworkStore() }
    }
    @Published private(set) var artworkEnhancementStatus = ArtworkEnhancementDebugStatus() {
        didSet { syncArtworkStore() }
    }
    @Published private(set) var isShowingLastNowPlayingSnapshot = false {
        didSet { syncArtworkStore() }
    }
    @Published private(set) var mediaLoadingState = MediaLoadingState() {
        didSet {
            syncLiveLyricsStore()
            syncArtworkStore()
        }
    }
    @Published private(set) var artworkEnhancementTargetPixelSize = 780
    @Published private(set) var artworkEnhancementSharpness = 0.30
    @Published private(set) var remoteLogText = ""
    @Published private(set) var remoteLogCopyStatus = ""
    @Published private(set) var isRemoteLogTransferInProgress = false {
        didSet { syncDiagnosticsStore() }
    }
    @Published private(set) var mediaFieldDumpText = ""
    @Published private(set) var mediaFieldDumpCopyStatus = ""
    @Published private(set) var isMediaFieldDumpReceiving = false {
        didSet { syncDiagnosticsStore() }
    }
    @Published private(set) var mediaFieldDumpProgressText = ""
    @Published private(set) var automaticLyricSyncEnabled =
        PreferencesStore.shared.automaticLyricSyncEnabled
    @Published private(set) var karaokeOffsetMs: Int64 = Int64(PreferencesStore.shared.lyricOffsetMs)
    @Published private(set) var localLogActionStatus = ""
    @Published private(set) var liveActivityControlStatus = LiveActivityControlStatus()
    @Published private(set) var playbackHistorySessions: [PlaybackHistorySession] = []
    @Published private(set) var playbackStats: [String: PlaybackStatsSnapshot] = [:]
    @Published private(set) var isPlaybackHistorySyncing = false
    @Published private(set) var playbackHistoryStatus = ""
    @Published private(set) var autoReconnectEnabled = PreferencesStore.shared.autoReconnectEnabled
    @Published private(set) var autoReconnectState = AutoReconnectState.idle.rawValue {
        didSet { syncConnectionStore() }
    }
    @Published private(set) var autoReconnectAttempt = 0 {
        didSet { syncConnectionStore() }
    }
    @Published private(set) var autoReconnectNextRetryAt: Date?
    @Published private(set) var autoReconnectWorkItemExists = false
    @Published private(set) var autoReconnectScheduledAgeMs: Int64 = -1
    @Published private(set) var autoReconnectScheduledDelayMs: Int64 = 0
    @Published private(set) var autoReconnectIsConnecting = false
    @Published private(set) var autoReconnectIsScanning = false
    @Published private(set) var autoReconnectLastPeripheralId =
        UserDefaults.standard.string(forKey: AUTO_RECONNECT_LAST_PERIPHERAL_KEY) ?? "-"
    @Published private(set) var autoReconnectLastDisconnectError = "-"
    @Published private(set) var autoReconnectLastCostMs: Int64 = 0
    @Published private(set) var autoReconnectLastRetrieveCostMs: Int64 = 0
    @Published private(set) var autoReconnectLastScanCostMs: Int64 = 0
    @Published private(set) var autoReconnectLastConnectCostMs: Int64 = 0
    @Published private(set) var autoReconnectLastSubscribeCostMs: Int64 = 0
    @Published private(set) var manualReconnectCount = 0
    @Published private(set) var autoReconnectCount = 0
    @Published private(set) var connectionHealthState = ConnectionHealthState.disconnected.rawValue {
        didSet { syncConnectionStore() }
    }
    @Published private(set) var connectionHealthLastNotifyAgeMs: Int64 = -1
    @Published private(set) var connectionHealthLastProbeAtText = "-"
    @Published private(set) var connectionHealthProbeInFlight = false
    @Published private(set) var connectionHealthLastHardReconnectReason = "-" {
        didSet { syncDiagnosticsStore() }
    }
    @Published private(set) var connectionHealthAttemptId = "-" {
        didSet { syncDiagnosticsStore() }
    }
    @Published private(set) var connectionHealthPeripheralState = "-"
    @Published private(set) var connectionHealthCharacteristicReady = false {
        didSet { syncConnectionStore() }
    }
    @Published private(set) var connectionDisplayState = ConnectionDisplayState.disconnected.rawValue {
        didSet { syncConnectionStore() }
    }
    @Published private(set) var connectionHealthSuspectCount = 0
    @Published private(set) var connectionHealthStaleCount = 0
    @Published private(set) var connectionHealthHardReconnectCount = 0
    @Published private(set) var connectionHealthMaxNotifyGapMs: Int64 = 0
    private(set) var currentWordLineIndex = -1
    private(set) var currentWordIndex = -1
    // Pulled when a diagnostic snapshot is requested. Publishing these
    // counters on every word needlessly refreshes unrelated views.
    private(set) var currentWordPushCount: Int64 = 0
    private(set) var currentWordDropCount: Int64 = 0
    private(set) var currentWordAverageUpdateIntervalMs: Int64 = 0
    private(set) var currentWordLastLatencyMs: Int64 = 0
    private(set) var lyricAutomaticCompensationMs: Int64 = 0
    @Published private(set) var lyricClockBestRoundTripMs: Int64 = 0
    @Published private(set) var lyricClockOffsetJitterMs: Int64 = 0
    @Published private(set) var lyricClockSampleCount = 0
    @Published private(set) var lyricClockSyncConfident = false

    let connectionStore = ConnectionStore()
    let playbackStore = PlaybackStore()
    let lyricsStore = LyricsStore()
    let artworkStore = ArtworkStore()
    let diagnosticsStore = DiagnosticsStore()

    // Transitional read-only slices keep older diagnostic views and tests
    // source-compatible while production UI observes the focused stores above.
    let connectionStateModel = ObservableStateSlice(BLEConnectionViewState())
    let playbackStateModel = ObservableStateSlice(BLEPlaybackViewState())
    let lyricsStateModel = ObservableStateSlice(BLELyricsViewState())
    let artworkStateModel = ObservableStateSlice(BLEArtworkViewState())

    @Published private(set) var bluetoothAvailability: BLEBluetoothAvailability = .unknown {
        didSet { syncConnectionStore() }
    }
    @Published private(set) var negotiatedV3Features: BLEProtocolV3Features = []
    @Published private(set) var serverSessionId = "-"
    private var capabilitiesServerSessionID = "-"
    // Sequence diagnostics do not drive the UI. Keep one source of truth.
    var lastServerEventSequence: UInt64 { eventSequenceDiagnostics.highestSequence }
    @Published private(set) var lastCommandErrorSummary = "-"

    private let preferences = PreferencesStore.shared
    private let inboundPipeline = BLEInboundPipeline()
    private let protocolDecodeQueue = DispatchQueue(
        label: "com.musicblecontroller.protocol-decode",
        qos: .userInitiated
    )
    private let uiLogQueue = DispatchQueue(
        label: "com.musicblecontroller.ui-log",
        qos: .utility
    )
    private var pendingUILogLines: [String] = []
    private var isUILogFlushScheduled = false
    private var isUILogStreamingEnabled = false
    private lazy var centralManager = CBCentralManager(
        delegate: self,
        queue: nil,
        options: [
            CBCentralManagerOptionRestoreIdentifierKey: CENTRAL_RESTORE_IDENTIFIER,
            CBCentralManagerOptionShowPowerAlertKey: true
        ]
    )
    private lazy var peripheralManager = CBPeripheralManager(delegate: self, queue: nil)

    private var sonyPeripheral: CBPeripheral?
    private var sonyCommandCharacteristic: CBCharacteristic?
    private var sonyStatusCharacteristic: CBCharacteristic?
    private var commandSeq: UInt64 = 0
    private var realtimeHandoffCorrelation = RealtimeHandoffCorrelation()
    private var commandWriteInflight: [CommandWriteInfo] = []
    private var pendingCommandWrites: [PendingCommandWrite] = []
    private var playbackStateRefreshWorkItem: DispatchWorkItem?
    private var commandWriteTimeoutWorkItem: DispatchWorkItem?
    private var consecutiveCommandWriteTimeouts = 0
    private var volumeSettleWorkItem: DispatchWorkItem?
    private var volumeRefreshWorkItem: DispatchWorkItem?
    private var volumeThrottleWorkItem: DispatchWorkItem?
    private var liveActivityControlInFlightSeq: UInt64?
    private var liveActivityControlWriteStartedAtMs: Int64 = 0
    private var lastLiveActivityCommandAcceptedAtMs: [LiveActivityControlCommand: Int64] = [:]
    private var mainHeartbeatWorkItem: DispatchWorkItem?
    private var lastMainHeartbeatAtMs: Int64 = 0
    private var lastMainHeartbeatAppState = "active"
    private var appLifecycleState = "active"
    private var lifecycleGeneration: UInt64 = 0
    private var backgroundEnteredAt: Date?
    private var foregroundValidationPending = false
    private var foregroundValidationWaitingForInflight = false
    private var foregroundValidationCommandSeq: UInt64?
    private var foregroundValidationStartedAt: Date?
    private var foregroundValidationTimeoutWorkItem: DispatchWorkItem?
    private var foregroundInflightSettleWorkItem: DispatchWorkItem?
    private var firstConnectionReadyAtMs: Int64 = 0
    private var lastKaraokeOffsetLogAtMs: Int64 = 0
    private var currentTrackID = ""
    func recordNowPlayingStateConsumed() {
        let handoff = realtimeHandoffCorrelation.context(for: currentTrackID)
        RealtimeTraceStore.shared.record(
            stage: "nowPlayingStateConsumed",
            trackId: currentTrackID,
            generation: currentTrackGeneration,
            payloadType: "trackIdentity",
            result: "changed",
            handoffId: handoff?.handoffId,
            triggerType: handoff?.triggerType.rawValue
        )
    }
    private var currentTrackGeneration: Int64 = 0
    private var currentTrackGenerationSessionId = ""
    private var currentLiveArtworkKey: String?
    private var currentLiveArtworkRevision = 0
    private var liveArtworkRevisionFence = LiveActivityArtworkRevisionFence()
    private var lastLiveActivityRequestAt = Date.distantPast
    private var pendingLiveActivityUpdateWorkItem: DispatchWorkItem?
    private var lastLiveActivityRequestTrackID = ""
    private var lastLiveActivityLyricTrackID = ""
    private var lastLiveActivityLyricLineIndex = Int.min
    private var lastLiveActivityLyricText = ""
    private var lastLiveActivityLyricsKey: LyricsPresentationSnapshot.Key?
    private var lyricsPresentationRevision: UInt64 = 0
    private var lyricsTimelineRevision: UInt64 = 0
    private var lastLyricsPresentationKey: LyricsPresentationSnapshot.Key?
    private var lyricsConfirmedTrackID = ""
    private var lyricsConfirmedGeneration: Int64 = 0
    private var lyricsConfirmedServerSessionID = "-"
    private var lyricsConfirmedUptime: TimeInterval = 0
    private var lyricsConfirmedWasPlaying = false
    private var lyricsPlaybackConfirmationRevision: UInt64 = 0
    private var floatingPlaybackTargetPolicy = LyricsPlaybackTargetPolicy()
    private var floatingPlaybackReconciliationTask: Task<Void, Never>?
    private var floatingPlaybackResolutionTask: Task<Void, Never>?
    private var connectionTransportEpoch: UInt64 = 0
    private let liveActivityPublisher: LiveActivityManager?
    private let lyricsPresentationUptime: () -> TimeInterval
    private let floatingPlaybackCommandSender: (@MainActor (LiveActivityControlCommand, UInt64, Date) -> LiveActivityControlResult)?
    private var lastLiveActivityCurrentWordSkipLogAtMs: Int64 = 0
    private var requestedFullLyricsTrackIDs: Set<String> = []
    private var lastSnapshotQueuedAtMs: Int64 = 0
    private var completedFullLyricsTrackIDs: Set<String> = []
    private let lyricsCacheStore: FullLyricsCacheStore
    private var lyricsCacheRevision = UUID()
    private var currentLyricsCacheRecord: FullLyricsCacheStore.Record?
    private var currentFullLyricsCacheEntry: FullLyricsCacheEntry? { currentLyricsCacheRecord?.entry }
    private var currentFullLyricsCacheDescriptor: FullLyricsCacheValidationDescriptor?
    private var fullLyricsCacheValidationRetryTrackIDs: Set<String> = []
    private var fullLyricsUnavailableTrackIDs: Set<String> = []
    private var fullLyricsDelayedRetryTrackIDs: Set<String> = []
    private var fullLyricsOptionalRefreshTrackIDs: Set<String> = []
    private var requestedLyricSecondaryKeys: Set<String> = []
    private var completedLyricSecondaryKeys: Set<String> = []
    private var demandedLyricDisplay: LyricDisplayMode = .original
    private var pendingLyricSecondaryModes: [LyricSecondaryMode] = []
    private var scheduledSecondaryRetries: [LyricSecondaryMode: UUID] = [:]
    private var verifiedSecondaryModes: Set<LyricSecondaryMode> = []
    private var requestedValidationDescriptor: FullLyricsCacheValidationDescriptor?
    private var pendingFullLyricsDescriptor: FullLyricsCacheValidationDescriptor?
    private var fullLyricsRequestToken = UUID()
    private var lyricsIdentityToken = UUID()
    private var lyricSecondaryTransfer: LyricSecondaryTransfer?
    private var activeLyricSecondaryRequest: LyricSecondaryRequest?
    private var lyricSecondaryRetryCounts: [String: Int] = [:]
    private var lyricSecondaryFailureCooldownUntilMs: [String: Int64] = [:]
    private var recentSecondaryIDs: [String] = []
    private var secondaryProgressRevision = 0
    private var secondaryDeadline = SecondaryProgressDeadline(started: 0)
    private var pendingSecondaryDisplay: [String: (id: String, start: Int64)] = [:]

    func consumeSecondaryDisplay(trackID: String, display: LyricDisplayMode) {
        guard trackID == currentTrackID, fullLyricsTrackId == trackID else { return }
        for (mode, visible) in [(LyricSecondaryMode.translation, display.showsTranslation),
                                (.romanization, display.showsRomanization)] where visible {
            let key = lyricSecondaryKey(trackID: trackID, mode: mode)
            if let sample = pendingSecondaryDisplay.removeValue(forKey: key) {
                log("[Lyrics-iOS] secondary ui transfer=\(sample.id) mode=\(mode.rawValue) requestToUiMs=\(monotonicTimeMs() - sample.start)")
            }
        }
    }
    private var lyricSecondaryStartTimeoutWorkItem: DispatchWorkItem?
    private var lyricSecondaryIdleTimeoutWorkItem: DispatchWorkItem?
    private var lyricSecondaryTotalTimeoutWorkItem: DispatchWorkItem?
    private var lyricSecondaryDeferredRequestWorkItem: DispatchWorkItem?
    private var lastAutomaticLyricDiagnosticRequestAt: [String: Date] = [:]
    private var fullLyricsReceivingTrackID = ""
    private var fullLyricsExpectedCount = 0
    private var fullLyricsChunks: [Int: LyricLine] = [:]
    private var fullLyricsBinaryTransfer: FullLyricsBinaryTransfer?
    private var fullLyricsBinaryDecodingTransferID: String?
    private var fullLyricsBinaryRetryCounts: [String: Int] = [:]
    private var fullLyricsBinaryFallbackTrackIDs: Set<String> = []
    private var lyricWindowTransfer: LyricWindowTransfer?
    private var requestedLyricWindowTrackIDs: Set<String> = []
    private var fullLyricsTimeoutWorkItem: DispatchWorkItem?
    private var fullLyricsRequestStartTimeouts: [String: DispatchWorkItem] = [:]
    private var fullLyricsRequestStartRetryCounts: [String: Int] = [:]
    private var lastFullLyricsPartialPublishAtMs: Int64 = 0
    private var fullLyricsRequestCreatedAtMs: [String: Int64] = [:]
    private var lyricTraceTrackInfoAtMs: [String: Int64] = [:]
    private var lyricTraceFullLyricsRequestAtMs: [String: Int64] = [:]
    private var lyricTraceFullLyricsStartAtMs: [String: Int64] = [:]
    private var lyricTraceFirstPlaybackLyricAtMs: [String: Int64] = [:]
    #if DEBUG
    private var trackMatrixV31RunID = ""
    private var trackMatrixV31Active = false
    private var realtimeV4RunID = ""
    private var realtimeV4Active = false
    private var realtimeV4KeepsScreenAwake = false
    #endif
    private var remoteLogExpectedChunks = 0
    private var remoteLogExpectedLines = 0
    private var remoteLogChunks: [Int: Data] = [:]
    private var mediaFieldDumpExpectedSize = 0
    private var mediaFieldDumpExpectedChunks = 0
    private var mediaFieldDumpChunks: [Int: Data] = [:]
    private var historyPayloads: [String: HistoryPayloadAssembly] = [:]
    private var pendingHistoryRequests: [String: HistoryRequestKind] = [:]
    private var historyRequestTimeouts: [String: DispatchWorkItem] = [:]
    private var historyRequestSequences: [String: UInt64] = [:]
    private var historyTransferToken = UUID()
    private var lyricDiagnosticRequestToken = UUID()
    private var lyricDiagnosticTimeout: DispatchWorkItem?
    private var lyricDiagnosticRequestSequence: UInt64?
    private var backgroundArtworkTask: BoundedBackgroundTask?
    private var backgroundArtworkID = ""
    #if DEBUG
    var commandSenderForTesting: ((String, [String: Any]) -> Bool)?
    var historyHeadIDForTesting: String?
    var responseTimeoutForTesting: TimeInterval?

    func configureResponseTests(trackID: String = "fixture-track") {
        currentTrackID = trackID
        connectionStatus = "已连接"
        connectionDisplayState = ConnectionDisplayState.connected.rawValue
        appLifecycleState = "active"
    }

    func markStatusForTesting(type: String, at time: Date) {
        markStatusNotifyReceived(type: type, now: time)
    }

    func receiveStatusForTesting(_ object: [String: Any]) {
        parseStatus(object, type: object["type"] as? String ?? "", recordTransportActivity: false)
    }

    func configureLyricsForTesting(generation: Int64 = 7, entry: FullLyricsCacheEntry? = nil,
                                   negotiated: Bool = true) {
        configureResponseTests(trackID: entry?.trackId ?? "fixture-track")
        title = "Fixture"
        artist = "Artist"
        currentTrackGeneration = generation
        negotiatedV3Features = negotiated ? [.mediaCacheValidationV1] : []
        if let entry {
            currentLyricsCacheRecord = FullLyricsCacheStore.Record(checking: entry)
            fullLyrics = entry.lines.map(Self.lyricLine(from:))
            fullLyricsTrackId = currentTrackID
            isFullLyricsCurrent = true
        }
    }

    var cachedLyricsForTesting: FullLyricsCacheEntry? { currentFullLyricsCacheEntry }
    func awaitLyricsCachePreparationForTesting() async {
        await lyricsCacheStore.afterPreparationForTesting()
    }
    var secondaryProgressForTesting: Int { secondaryProgressRevision }
    private(set) var secondaryIdleSchedulesForTesting = 0
    func requestTranslationForTesting(romanization: Bool = false) {
        fullLyricsTrackId = currentTrackID
        fullLyrics = [LyricLine(index: 0, timeMs: 0, durationMs: 1000, text: "fixture",
                                translation: nil, romanization: nil, words: [])]
        isFullLyricsCurrent = true
        completedFullLyricsTrackIDs.insert(currentTrackID)
        requestFullLyricsOptionalFieldsIfNeeded(displayMode: romanization ? .originalRomanization : .originalTranslation)
    }

    func disconnectResponseTests() {
        handleUnavailableTransport(reason: "test disconnect")
        connectionStatus = "未连接"
    }
    #endif
    private var pendingPlaybackStatsRanges: [String] = []
    private var refreshStatsAfterHistorySync = false
    private var lastSyncedHistorySessionId: Int64 = 0
    private var isLoadingMoreHistory = false
    private var olderHistoryCursor: Int64?
    private var hasOlderHistory = true
    private enum HistoryLoadPhase { case idle, loading, ready, clearing, failed }
    private var historyPhase: HistoryLoadPhase = .idle
    private var syncAfterHistoryLoad = false
    private var previewAfterLoad = false
    private var latestPreview: [PlaybackHistorySession] = []
    private var coldCommitted: [PlaybackHistorySession]?

    private func discardHistoryPreview() {
        if let coldCommitted { playbackHistorySessions = coldCommitted }
        coldCommitted = nil
        latestPreview.removeAll()
    }
    private var historyCommitPending = false
    private var earliestOpenSession: Int64?
    private var historyLoadRevision = 0
    private var historySinceCursor: Int64 = 0
    private var pendingHistoryBatch: [PlaybackHistorySession] = []
    private var trackInfoExpectedSize = 0
    private var trackInfoExpectedChunks = 0
    private var trackInfoChunks: [Int: Data] = [:]
    private var trackInfoTransferToken = UUID()
    private var basePlaybackPositionMs: Int64 = 0
    private var playbackAnchorElapsedMs: Int64 = 0
    private let progressUptime: () -> TimeInterval
    private let progressTimerScheduler: PlaybackProgressTimerScheduler
    private let playbackPowerState: PlaybackPowerState
    private let progressNotificationCenter: NotificationCenter
    private var progressPerformanceMode = PreferencesStore.shared.playbackPerformanceMode
    private var progressLowPowerModeEnabled: Bool
    private var progressTimer: AnyCancellable?
    private var scheduledProgressInterval: TimeInterval?
    private var progressTimerRevision: UInt64 = 0
    // A restored snapshot, a ready transport, or a local seek is not a new
    // authoritative playback anchor. Invalidate it with the transport epoch.
    private var progressAnchorTransportEpoch: UInt64?
    private var playbackPerformanceSubscription: AnyCancellable?
    private var progressLifecycleObservers: [NSObjectProtocol] = []
    private var lastCurrentWordReceivedAtMs: Int64 = 0
    private var currentWordIntervalTotalMs: Int64 = 0
    private var currentWordIntervalCount: Int64 = 0
    private var currentWordFence = CurrentWordOrderingFence()
    private var lastCurrentWordLoggedLineIndex = -1
    private var lastCurrentWordDiagnosticLogAtMs: Int64 = 0
    private let selfHealingEngine = SelfHealingEngine.shared
    private lazy var albumArtReceiver: AlbumArtReceiver = {
        let receiver = AlbumArtReceiver(delegate: self)
        receiver.onStateChanged = { [weak self] receiver in
            self?.syncAlbumArtReceiverState(receiver)
        }
        return receiver
    }()

    private var commandCharacteristic: CBMutableCharacteristic?
    private var statusCharacteristic: CBMutableCharacteristic?
    private var subscribedCentrals: [CBCentral] = []
    private var shouldStartAdvertising = false
    private var shouldScanWhenPoweredOn = false
    private var scanTimeoutWorkItem: DispatchWorkItem?
    private var reconnectWorkItem: DispatchWorkItem?
    private var reconnectStuckCheckWorkItem: DispatchWorkItem?
    private var coreBluetoothRestoreTimeoutWorkItem: DispatchWorkItem?
    private var reconnectScheduledAt: Date?
    private var reconnectScheduledDelayMs: Int64 = 0
    private var connectTimeoutWorkItem: DispatchWorkItem?
    private var healthCheckWorkItem: DispatchWorkItem?
    private var healthProbeTimeoutWorkItem: DispatchWorkItem?
    private var subscribeNotifyTimeoutWorkItem: DispatchWorkItem?
    private var reconnectStartedAtMs: Int64 = 0
    private var scanStartedAtMs: Int64 = 0
    private var connectStartedAtMs: Int64 = 0
    private var subscribeStartedAtMs: Int64 = 0
    private var isConnectingToSony = false
    private var currentScanIsAutoReconnect = false
    private var currentConnectIsAutoReconnect = false
    private var currentConnectIsRetrievedPeripheral = false
    private var coreBluetoothRestoreInProgress = false
    private var systemAutoReconnectInProgress = false
    private var systemAutoReconnectStartedAt: Date?
    private var connectionAttemptId = UUID()
    private var lastStatusNotifyAt: Date?
    private var lastPlaybackStateAt: Date?
    private var lastSuccessfulWriteAt: Date?
    private var lastNotifySubscribedAt: Date?
    private var reconnectStateSyncWindowUntilMs: Int64 = 0
    private var reconnectStateSyncPlaybackLogged = false
    private var reconnectStateSyncRequestedFullLyricsTrackIDs: Set<String> = []
    private var connectionReadyAt: Date?
    private var lastHealthProbeAt: Date?
    private var healthProbeCommandSeq: UInt64?
    private var healthProbeStartedAt: Date?
    private var healthPingClockProbeStartedAt: Date?
    private var sonyClockOffsetMs: Int64?
    private var serverSupportsClockSyncV1 = false
    private var clockSynchronizer = MonotonicClockSynchronizer()
    private var sonyUnixMinusElapsedMs: Int64?
    private var clockSyncProbes: [String: ClockSyncProbe] = [:]
    private var clockSyncBootstrapWorkItems: [DispatchWorkItem] = []
    private var clockSyncRefreshWorkItem: DispatchWorkItem?
    private var deferredClockSyncProbeBatch: DeferredClockSyncProbeBatch?
    private var remotePlaybackSpeed = 1.0
    private var lastStaleRemoteAnchorLogAtMs: Int64 = 0
    private var healthProbeFailureCount = 0
    private var serverProtocolVersion = 1
    private var serverSupportsAlbumArtBinary = false
    private var serverSupportsFullLyricsZlib = false
    private var serverSupportsLyricWindow = false
    private var serverSupportsPing = false
    private var serverSupportsTransferRetry = false
    private var lastMediaLoadStateKeyByResource: [BLEMediaResource: String] = [:]
    private var eventSequenceDiagnostics = BLEEventSequenceDiagnostics()
    private var lastHardReconnectAt: Date?
    private var connectionDisplayStateChangedAt = Date()
    private var connectionDisplayWorkItem: DispatchWorkItem?
    private var connectionRecoveryPresentationWorkItem: DispatchWorkItem?
    private var preservesConnectedPresentationDuringRecovery = false

    private struct CommandWriteInfo {
        let seq: UInt64
        let cmd: String
        let writeCalledAtMs: Int64
        let writeCalledMonoMs: Int64
    }

    private struct PendingCommandWrite {
        let seq: UInt64
        let cmd: String
        let data: Data
        let payloadText: String
        let enqueuedAtMs: Int64
        let enqueuedMonoMs: Int64
        let isControl: Bool
        let volumeValue: Int?
        let volumeReason: String?
        var artworkID: String? = nil
        var artworkQuality: String? = nil
    }

    private struct TrackInfoTransferPayload: Decodable, Sendable {
        let type: String
        let title: String?
        let artist: String?
        let album: String?
        let trackId: String?
        let generation: Int64?
    }

    private enum HistoryRequestKind {
        case head
        case since
        case page
        case stats(String)
    }

    private struct HistoryPayloadAssembly {
        let responseType: String
        let expectedSize: Int
        let expectedChunks: Int
        var receivedBytes = 0
        var chunks: [Int: Data] = [:]
    }

    private struct FullLyricsBinaryTransfer {
        let trackId: String
        let transferId: String
        let generation: Int64
        let expectedSize: Int
        let uncompressedSize: Int
        let expectedChunks: Int
        let expectedLineCount: Int
        let expectedCRC32: UInt32
        var chunks: [Int: Data] = [:]
    }

    private enum FullLyricsBinaryDecodeResult {
        case success(lines: [LyricLine], compressedSize: Int)
        case failure(reason: String)
    }

    private struct LyricWindowTransfer {
        let trackId: String
        let transferId: String
        let generation: Int64
        let expectedCount: Int
        var chunks: [Int: LyricLine] = [:]
    }

    override convenience init() {
        self.init(automaticallyStartBluetooth: true)
    }

    init(
        automaticallyStartBluetooth: Bool,
        liveActivityPublisher: LiveActivityManager? = nil,
        lyricsPresentationUptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        remoteClock: MonotonicClockSynchronizer = MonotonicClockSynchronizer(),
        floatingPlaybackCommandSender: (@MainActor (LiveActivityControlCommand, UInt64, Date) -> LiveActivityControlResult)? = nil,
        floatingPlaybackConfirmationTimeout: TimeInterval = 8,
        playbackPowerState: PlaybackPowerState = .shared,
        progressTimerScheduler: @escaping PlaybackProgressTimerScheduler = PlaybackProgressTimer.schedule,
        progressUptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        progressNotificationCenter: NotificationCenter = .default,
        lyricsCacheStore: FullLyricsCacheStore = .shared
    ) {
        self.lyricsCacheStore = lyricsCacheStore
        self.liveActivityPublisher = liveActivityPublisher
        self.lyricsPresentationUptime = lyricsPresentationUptime
        self.clockSynchronizer = remoteClock
        self.floatingPlaybackCommandSender = floatingPlaybackCommandSender
        self.floatingPlaybackTargetPolicy = LyricsPlaybackTargetPolicy(confirmationTimeout: floatingPlaybackConfirmationTimeout)
        self.playbackPowerState = playbackPowerState
        self.progressLowPowerModeEnabled = playbackPowerState.isLowPowerModeEnabled
        self.progressTimerScheduler = progressTimerScheduler
        self.progressUptime = progressUptime
        self.progressNotificationCenter = progressNotificationCenter
        self.playbackAnchorElapsedMs = Int64((progressUptime() * 1_000).rounded())
        super.init()
        syncAllStores()
        syncPreferencesStateFromStore()
        observePlaybackPerformance()
        observeProgressLifecycle()
        guard automaticallyStartBluetooth else { return }
        logAppExperienceModeLoaded()
        log("[BLE-iOS] app log store ready")
        LiveActivityCommandBridge.shared.register(self, logger: { [weak self] message in
            self?.log(message)
        })
        refreshLiveActivityControlStatus()
        updateAppLifecycleState(UIApplication.shared.applicationState, emitLog: false)
        registerAppLifecycleDiagnostics()
        _ = centralManager
        #if DEBUG
        startMainHeartbeatDiagnostics()
        #endif
        loadCachedPlaybackHistory()
        restoreLastNowPlayingSnapshot()
        syncAlbumArtReceiverState(albumArtReceiver)
        runDebugSmokeTestIfNeeded()
    }

    private func syncAllStores() {
        syncConnectionStore()
        syncPlaybackMetadataStore()
        syncPlaybackTimelineStore()
        syncPlaybackVolumeStore()
        syncLiveLyricsStore()
        syncFullLyricsStore()
        syncArtworkStore()
        syncDiagnosticsStore()
    }

    private func syncConnectionStore() {
        let state = BLEConnectionViewState(
            status: connectionStatus,
            displayState: connectionDisplayState,
            healthState: connectionHealthState,
            deviceName: connectedDeviceName,
            characteristicReady: connectionHealthCharacteristicReady,
            autoReconnectState: autoReconnectState
        )
        let deviceName = connectedDeviceName == "-" ? nil : connectedDeviceName
        let presentation: BLEConnectionPresentationState
        if bluetoothAvailability != .available,
           bluetoothAvailability != .unknown {
            presentation = .unavailable(bluetoothAvailability)
        } else {
            switch connectionDisplayState {
            case ConnectionDisplayState.connected.rawValue:
                presentation = .connected(
                    deviceName: deviceName ?? "Sony",
                    health: connectionHealthState
                )
            case ConnectionDisplayState.reconnecting.rawValue:
                if connectionStatus.contains("搜索") || connectionStatus.contains("扫描") {
                    presentation = .scanning
                } else if connectionStatus.contains("连接") && autoReconnectAttempt == 0 {
                    presentation = .connecting(deviceName: deviceName)
                } else {
                    presentation = .reconnecting(
                        deviceName: deviceName,
                        attempt: autoReconnectAttempt
                    )
                }
            default:
                if connectionStatus.contains("未找到") {
                    presentation = .failed(.deviceNotFound)
                } else {
                    presentation = .disconnected(lastDeviceName: deviceName)
                }
            }
        }
        connectionStore.update(state: state, presentation: presentation)
        connectionStateModel.update(state)
    }

    private func syncPlaybackMetadataStore() {
        playbackStore.updateMetadata(
            BLEPlaybackMetadataState(title: title, artist: artist, album: album)
        )
        syncLegacyPlaybackSlice()
    }

    private func syncPlaybackTimelineStore() {
        playbackStore.updateTimeline(
            BLEPlaybackTimelineState(
                isPlaying: isPlaying,
                positionMs: positionMs,
                displayPositionMs: displayPositionMs,
                durationMs: durationMs,
                seekPositionMs: seekPositionMs,
                isSeeking: isSeeking
            )
        )
        syncLegacyPlaybackSlice()
    }

    private func syncPlaybackVolumeStore() {
        playbackStore.updateVolume(volumeInteraction.view)
        syncLegacyPlaybackSlice()
    }

    private func setCurrentWord(line: Int, word: Int, text: String?) {
        let moved = line != currentWordLineIndex || word != currentWordIndex
        currentWordLineIndex = line
        currentWordIndex = word
        if let text, text != lyric {
            lyric = text // didSet publishes the matching line, word and text together
        } else if moved {
            syncLiveLyricsStore()
        }
    }

    private func syncLiveLyricsStore() {
        lyricsStore.updateLive(
            BLELiveLyricState(
                text: lyric,
                currentWordLineIndex: currentWordLineIndex,
                currentWordIndex: currentWordIndex,
                loadingStage: mediaLoadingState.lyric
            )
        )
        syncLegacyLyricsSlice()
    }

    private func syncFullLyricsStore() {
        lyricsStore.updateDocument(
            BLEFullLyricsViewState(
                lines: fullLyrics,
                trackId: fullLyricsTrackId,
                isCurrent: isFullLyricsCurrent,
                isReceiving: isFullLyricsReceiving,
                translationState: translationLyricsState,
                romanizationState: romanizationLyricsState
            )
        )
        syncLegacyLyricsSlice()
    }

    private func syncArtworkStore() {
        artworkStore.update(
            BLEArtworkViewState(
                image: albumArtImage,
                displayQuality: artworkDisplayQuality,
                enhancementStatus: artworkEnhancementStatus,
                isRestoredSnapshot: isShowingLastNowPlayingSnapshot,
                loadingStage: mediaLoadingState.artwork
            )
        )
        artworkStateModel.update(artworkStore.state)
    }

    private func syncLegacyPlaybackSlice() {
        playbackStateModel.update(
            BLEPlaybackViewState(
                title: playbackStore.metadata.title,
                artist: playbackStore.metadata.artist,
                album: playbackStore.metadata.album,
                isPlaying: playbackStore.timeline.isPlaying,
                positionMs: playbackStore.timeline.positionMs,
                displayPositionMs: playbackStore.timeline.displayPositionMs,
                durationMs: playbackStore.timeline.durationMs,
                seekPositionMs: playbackStore.timeline.seekPositionMs,
                isSeeking: playbackStore.timeline.isSeeking,
                volumeCurrent: playbackStore.volume.current,
                volumeMax: playbackStore.volume.maximum,
                volumeSeekValue: playbackStore.volume.seekValue,
                isVolumeSeeking: playbackStore.volume.isSeeking
            )
        )
    }

    private func syncLegacyLyricsSlice() {
        lyricsStateModel.update(
            BLELyricsViewState(
                lyric: lyricsStore.live.text,
                fullLyrics: lyricsStore.document.lines,
                fullLyricsTrackId: lyricsStore.document.trackId,
                isCurrent: lyricsStore.document.isCurrent,
                isReceiving: lyricsStore.document.isReceiving,
                currentWordLineIndex: lyricsStore.live.currentWordLineIndex,
                currentWordIndex: lyricsStore.live.currentWordIndex,
                loadingStage: lyricsStore.live.loadingStage,
                translationState: lyricsStore.document.translationState,
                romanizationState: lyricsStore.document.romanizationState
            )
        )
    }

    private func syncDiagnosticsStore() {
        diagnosticsStore.update(
            BLEDiagnosticsViewState(
                logCount: logs.count,
                connectionAttemptId: connectionHealthAttemptId,
                lastHardReconnectReason: connectionHealthLastHardReconnectReason,
                remoteLogInProgress: isRemoteLogTransferInProgress,
                mediaDumpInProgress: isMediaFieldDumpReceiving,
                lyricDiagnosticLoading: lyricDiagnosticLoading
            )
        )
    }

    func toggleAppExperienceMode() {
        setAppExperienceMode(appExperienceMode.toggled)
    }

    func setAppExperienceMode(_ mode: AppExperienceMode) {
        guard preferences.appExperienceMode != mode else { return }
        preferences.appExperienceMode = mode
        appExperienceMode = mode
        log("[AppMode] changed mode=\(mode.rawValue)")
        if mode == .daily {
            log("[AppMode] daily mode skip debug stats")
        } else {
            log("[AppMode] debug mode debug tools available")
        }
    }

    private func syncPreferencesStateFromStore() {
        appExperienceMode = preferences.appExperienceMode
        autoReconnectEnabled = preferences.autoReconnectEnabled
        automaticLyricSyncEnabled = preferences.automaticLyricSyncEnabled
        karaokeOffsetMs = Int64(preferences.lyricOffsetMs)
    }

    private func syncAlbumArtReceiverState(_ receiver: AlbumArtReceiver) {
        if albumArtImage !== receiver.albumArtImage {
            albumArtImage = receiver.albumArtImage
        }
        if artworkDisplayQuality != receiver.artworkDisplayQuality {
            artworkDisplayQuality = receiver.artworkDisplayQuality
        }
        if artworkEnhancementStatus != receiver.artworkEnhancementStatus {
            artworkEnhancementStatus = receiver.artworkEnhancementStatus
        }
        if artworkEnhancementTargetPixelSize != receiver.artworkEnhancementTargetPixelSize {
            artworkEnhancementTargetPixelSize = receiver.artworkEnhancementTargetPixelSize
        }
        if artworkEnhancementSharpness != receiver.artworkEnhancementSharpness {
            artworkEnhancementSharpness = receiver.artworkEnhancementSharpness
        }
        let transfer = receiver.transferSnapshot()
        let artworkStage: ArtworkLoadingStage
        if transfer.state == "failed" || transfer.state == "timeout" {
            artworkStage = .failed(reason: transfer.lastFailureReason)
        } else if transfer.state == "receiving" || transfer.state == "decoding" {
            if transfer.quality.lowercased() == "hq" {
                artworkStage = .hq(
                    received: transfer.receivedChunks,
                    expected: transfer.totalChunks
                )
            } else {
                artworkStage = .preview(
                    received: transfer.receivedChunks,
                    expected: transfer.totalChunks
                )
            }
        } else if receiver.artworkDisplayQuality >= .hq {
            artworkStage = .hqReady
        } else if receiver.albumArtImage != nil {
            artworkStage = .previewReady
        } else if !receiver.currentAlbumArtID.isEmpty {
            artworkStage = .preview(received: 0, expected: 0)
        } else {
            artworkStage = .idle
        }
        if mediaLoadingState.artwork != artworkStage {
            mediaLoadingState.artwork = artworkStage
        }
        if transfer.state != "receiving", transfer.state != "decoding" {
            resumeDeferredClockSyncProbesIfPossible()
        }
    }

    private func logAppExperienceModeLoaded() {
        let mode = preferences.appExperienceMode
        log("[AppMode] loaded mode=\(mode.rawValue)")
        if mode == .daily {
            log("[AppMode] daily mode skip debug stats")
        } else {
            log("[AppMode] debug mode debug tools available")
        }
    }

    private func runDebugSmokeTestIfNeeded() {
        #if DEBUG
        runFullLyricsProtocolSelfTest()
        let defaults = UserDefaults.standard
        var arguments = ProcessInfo.processInfo.arguments
        arguments.append(contentsOf: consumeDebugSmokeLaunchArguments())
        let markerKey = "smokeTestPreferencesWritten"
        if arguments.contains("--smoke-force-v2") {
            preferences.forceProtocolV2 = true
            log("[SmokeTest] force protocol V2")
        } else if arguments.contains("--smoke-force-v3") {
            preferences.forceProtocolV2 = false
            log("[SmokeTest] force protocol V3")
        }
        if arguments.contains("--smoke-test-preferences") {
            let expectedArtworkSize = ArtworkDisplaySizeOption.small.rawValue
            setAppExperienceMode(.debug)
            preferences.artworkDisplaySize = .small
            setKaraokeOffsetMs(300)
            setAutoReconnectEnabled(true)
            defaults.set(true, forKey: markerKey)
            AppLogStore.shared.clear { [weak self] in
                guard let self else { return }
                self.log("[SmokeTest] preferences written")
                let verified = self.preferences.appExperienceMode == .debug &&
                    self.preferences.artworkDisplaySize.rawValue == expectedArtworkSize &&
                    self.karaokeOffsetMs == 300 &&
                    self.preferences.autoReconnectEnabled
                if verified {
                    self.log(
                        "[SmokeTest] preferences verified mode=debug " +
                            "artworkDisplaySize=\(expectedArtworkSize) " +
                            "lyricOffsetMs=300 autoReconnect=true"
                    )
                } else {
                    self.log(
                        "[SmokeTest] preferences verification failed " +
                            "mode=\(self.preferences.appExperienceMode.rawValue) " +
                            "artworkDisplaySize=\(self.preferences.artworkDisplaySize.rawValue) " +
                            "lyricOffsetMs=\(self.karaokeOffsetMs) autoReconnect=\(self.preferences.autoReconnectEnabled)"
                    )
                }
            }
        } else if defaults.bool(forKey: markerKey),
                  preferences.appExperienceMode == .debug,
                  preferences.artworkDisplaySize == .small,
                  karaokeOffsetMs == 300,
                  preferences.autoReconnectEnabled {
            log("[SmokeTest] preferences persisted")
        }
        if arguments.contains("--smoke-control-e2e") {
            scheduleControlE2ESmokeTest()
        }
        if arguments.contains("--smoke-source-capability") {
            scheduleSourceCapabilitySmokeTest()
        }
        if arguments.contains("--smoke-track-matrix-v31") {
            scheduleTrackMatrixV31SmokeTest()
        }
        if arguments.contains("--smoke-realtime-v4") {
            let requestedRuns = arguments.first {
                $0.hasPrefix("--smoke-realtime-runs=")
            }
            .flatMap { Int($0.split(separator: "=").last ?? "") } ?? 30
            let mode = arguments.first {
                $0.hasPrefix("--smoke-realtime-mode=")
            }
            .map { String($0.split(separator: "=").last ?? "next") } ?? "next"
            scheduleRealtimeV4SmokeTest(
                runs: min(max(requestedRuns, 1), 500),
                mode: mode,
                fastSwitch: arguments.contains("--smoke-realtime-fast-switch")
            )
        }
        #endif
    }

    #if DEBUG
    private func consumeDebugSmokeLaunchArguments() -> [String] {
        guard let documentsURL = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first else {
            return []
        }
        let markerURL = documentsURL.appendingPathComponent(
            DEBUG_SMOKE_LAUNCH_ARGUMENTS_FILE,
            isDirectory: false
        )
        guard let text = try? String(contentsOf: markerURL, encoding: .utf8) else {
            return []
        }
        try? FileManager.default.removeItem(at: markerURL)
        let arguments = text
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { $0.hasPrefix("--smoke-") }
        if !arguments.isEmpty {
            log("[SmokeTest] restored launch arguments=\(arguments.joined(separator: ","))")
        }
        return arguments
    }

    private func runFullLyricsProtocolSelfTest() {
        let raw = Data(
            "{\"trackId\":\"fixed\",\"generation\":7,\"lines\":[{\"index\":0,\"timeMs\":0,\"durationMs\":1000,\"text\":\"hello\"}]}"
                .utf8
        )
        let compressed = Self.dataFromHex(
            "7801ab562a294a4ccef64c51b2524acbac484d51d2514a4fcd4b2d4a2cc9cccf53b232d751cac9cc4b2d56b28aae56cacc4b49ad50b232d0512ac9cc4df5050a029929a510b520aea181014832b5a204685c466a4e4ebe526d6c2d0075732076"
        )
        let pieces = stride(from: 0, to: compressed.count, by: 17).map { offset in
            compressed.subdata(in: offset..<min(offset + 17, compressed.count))
        }
        var reordered: [Int: Data] = [:]
        Array(pieces.indices.reversed()).forEach { reordered[$0] = pieces[$0] }
        if let first = pieces.indices.first {
            reordered[first] = pieces[first]
        }
        let assembled = pieces.indices.reduce(into: Data()) { value, index in
            value.append(reordered[index] ?? Data())
        }
        let missingDetected = pieces.indices.filter { reordered[$0] == nil }.isEmpty
        let decoded = Self.zlibDecompress(assembled, expectedSize: raw.count)
        let legacyLine = Self.decodeLyricLine([
            "index": 0,
            "timeMs": 0,
            "durationMs": 1_000,
            "text": "hello"
        ])
        let magicDispatchValid = Data([0xA1]).first == 0xA1 && Data([0xA2]).first == 0xA2
        let passed = decoded == raw &&
            Self.crc32(compressed) == 0x74f3_85b3 &&
            assembled == compressed &&
            missingDetected &&
            legacyLine?.text == "hello" &&
            magicDispatchValid
        log("[ProtocolSelfTest] fullLyricsV2 \(passed ? "PASS" : "FAIL")")
    }

    private func scheduleRealtimeV4SmokeTest(
        runs: Int,
        mode: String,
        fastSwitch: Bool
    ) {
        let runID = "\(currentTimeMs())"
        realtimeV4RunID = runID
        realtimeV4Active = true
        realtimeV4KeepsScreenAwake = mode != "natural"
        UIApplication.shared.isIdleTimerDisabled = realtimeV4KeepsScreenAwake
        RealtimeTraceStore.shared.buffer.clear()
        AppLogStore.shared.clear()
        log(
            "[RealtimeV4] scheduled runId=\(runID) runs=\(runs) " +
                "mode=\(mode) fastSwitch=\(fastSwitch)"
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.runRealtimeV4WhenReady(
                attempt: 0,
                runID: runID,
                runs: runs,
                mode: mode,
                fastSwitch: fastSwitch
            )
        }
    }

    private func runRealtimeV4WhenReady(
        attempt: Int,
        runID: String,
        runs: Int,
        mode: String,
        fastSwitch: Bool
    ) {
        guard realtimeV4Active, realtimeV4RunID == runID else { return }
        let requiresForeground = mode != "natural"
        // Clock sync quality controls only cross-device duration eligibility.
        // Same-device handoff segments remain valid and must still be sampled.
        let traceProtocolReady = serverProtocolVersion >= 3
        let ready = sonyPeripheral?.state == .connected &&
            sonyCommandCharacteristic != nil &&
            sonyStatusCharacteristic != nil &&
            isConnectionHealthyOrSuspect &&
            !currentTrackID.isEmpty &&
            traceProtocolReady &&
            (!requiresForeground || appLifecycleState == "active")
        guard ready else {
            if attempt >= 40 {
                finishRealtimeV4SmokeTest(
                    runID: runID,
                    message: "[RealtimeV4] abort runId=\(runID) reason=not_ready"
                )
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.runRealtimeV4WhenReady(
                    attempt: attempt + 1,
                    runID: runID,
                    runs: runs,
                    mode: mode,
                    fastSwitch: fastSwitch
                )
            }
            return
        }
        let maximumWriteLength = sonyPeripheral?.maximumWriteValueLength(for: .withResponse) ?? 0
        let negotiatedMTU = maximumWriteLength > 0 ? maximumWriteLength + 3 : 0
        log(
            "[RealtimeV4] start runId=\(runID) runs=\(runs) " +
                "mode=\(mode) fastSwitch=\(fastSwitch) " +
                "protocolVersion=\(serverProtocolVersion) mtu=\(negotiatedMTU) " +
                "clockSyncTrusted=\(lyricClockSyncConfident)"
        )
        if mode == "auto" {
            log("[RealtimeV4] observing Sony-local track changes runId=\(runID)")
            let observationSeconds = TimeInterval(runs * 4 + 16)
            DispatchQueue.main.asyncAfter(deadline: .now() + observationSeconds) { [weak self] in
                self?.finishRealtimeV4SmokeTest(
                    runID: runID,
                    message: "[RealtimeV4] end runId=\(runID) observed=\(runs)"
                )
            }
            return
        }
        if mode == "natural" {
            finishRealtimeV4SmokeTest(
                runID: runID,
                message: "[RealtimeV4] observing Sony-local track changes runId=\(runID)"
            )
            return
        }
        runRealtimeV4Command(
            index: 0,
            runID: runID,
            runs: runs,
            mode: mode,
            interval: fastSwitch ? 0.65 : 4.0
        )
    }

    private func runRealtimeV4Command(
        index: Int,
        runID: String,
        runs: Int,
        mode: String,
        interval: TimeInterval
    ) {
        guard realtimeV4Active, realtimeV4RunID == runID else { return }
        guard appLifecycleState == "active" else {
            finishRealtimeV4SmokeTest(
                runID: runID,
                message: "[RealtimeV4] abort runId=\(runID) reason=left_foreground " +
                    "completed=\(index)"
            )
            return
        }
        guard index < runs else {
            finishRealtimeV4SmokeTest(
                runID: runID,
                message: "[RealtimeV4] end runId=\(runID) completed=\(runs)"
            )
            return
        }
        let command: String
        switch mode {
        case "previous":
            command = "PREVIOUS"
        case "fast":
            command = index.isMultiple(of: 2) ? "NEXT" : "PREVIOUS"
        default:
            command = "NEXT"
        }
        log(
            "[RealtimeV4] command runId=\(runID) index=\(index + 1) " +
                "cmd=\(command) trackId=\(currentTrackID)"
        )
        sendUserCommand(cmd: command)
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) { [weak self] in
            self?.runRealtimeV4Command(
                index: index + 1,
                runID: runID,
                runs: runs,
                mode: mode,
                interval: interval
            )
        }
    }

    private func finishRealtimeV4SmokeTest(runID: String, message: String) {
        guard realtimeV4RunID == runID else { return }
        log(message)
        realtimeV4Active = false
        if realtimeV4KeepsScreenAwake {
            UIApplication.shared.isIdleTimerDisabled = false
            realtimeV4KeepsScreenAwake = false
        }
    }

    private static func dataFromHex(_ text: String) -> Data {
        var data = Data()
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            if let byte = UInt8(text[index..<next], radix: 16) {
                data.append(byte)
            }
            index = next
        }
        return data
    }

    private func scheduleTrackMatrixV31SmokeTest() {
        let runID = "\(currentTimeMs())"
        trackMatrixV31RunID = runID
        trackMatrixV31Active = true
        AppLogStore.shared.clear()
        trackMatrixLog("scheduled")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.runTrackMatrixV31WhenReady(attempt: 0, runID: runID)
        }
    }

    private func trackMatrixLog(_ message: String) {
        // Keep the action immediately after the tag: the shell report parser
        // intentionally keys on stable markers such as `sampleStart`.
        log("[TrackMatrixV31] \(message) runId=\(trackMatrixV31RunID)")
    }

    private func isActiveTrackMatrixRun(_ runID: String) -> Bool {
        trackMatrixV31Active && runID == trackMatrixV31RunID
    }

    private func runTrackMatrixV31WhenReady(attempt: Int, runID: String) {
        guard isActiveTrackMatrixRun(runID) else {
            log("[TrackMatrixV31] runId=\(runID) ignored reason=stale_run activeRunId=\(trackMatrixV31RunID)")
            return
        }
        let ready = sonyPeripheral?.state == .connected &&
            sonyCommandCharacteristic != nil &&
            sonyStatusCharacteristic != nil &&
            isConnectionHealthyOrSuspect &&
            !currentTrackID.isEmpty &&
            title != "-"
        guard ready else {
            if attempt >= 40 {
                trackMatrixLog(
                    "abort reason=not_ready " +
                        "attempt=\(attempt) connected=\(sonyPeripheral?.state == .connected) " +
                        "commandReady=\(sonyCommandCharacteristic != nil) " +
                        "statusReady=\(sonyStatusCharacteristic != nil) " +
                        "health=\(connectionHealthState)"
                )
                trackMatrixV31Active = false
                return
            }
            trackMatrixLog(
                "waiting connection attempt=\(attempt) " +
                    "connected=\(sonyPeripheral?.state == .connected) " +
                    "commandReady=\(sonyCommandCharacteristic != nil) " +
                    "statusReady=\(sonyStatusCharacteristic != nil) " +
                    "health=\(connectionHealthState)"
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.runTrackMatrixV31WhenReady(attempt: attempt + 1, runID: runID)
            }
            return
        }
        trackMatrixLog("start totalTracks=10 dwellMs=10000")
        runTrackMatrixV31Sample(index: 1, previousTrackID: "", runID: runID)
    }

    private func runTrackMatrixV31Sample(index: Int, previousTrackID: String, runID: String) {
        guard isActiveTrackMatrixRun(runID) else {
            log("[TrackMatrixV31] runId=\(runID) ignored reason=stale_sample activeRunId=\(trackMatrixV31RunID)")
            return
        }
        guard index <= 10 else {
            trackMatrixLog("end timeMs=\(currentTimeMs())")
            trackMatrixV31Active = false
            return
        }
        let trackID = currentTrackID
        trackMatrixLog(
            "sampleStart index=\(index) timeMs=\(currentTimeMs()) " +
                "trackId=\(trackID) previousTrackId=\(previousTrackID) " +
                "title=\(title.prefix(60)) artist=\(artist.prefix(60)) " +
                "position=\(displayPositionMs) duration=\(durationMs)"
        )
        sendGetPlaybackState()
        let lyricRequestAt = currentTimeMs()
        sendGetFullLyrics(force: true)
        trackMatrixLog(
            "requestFullLyrics index=\(index) " +
                "trackId=\(trackID) timeMs=\(lyricRequestAt)"
        )
        let artRequestAt = currentTimeMs()
        let artRequested = albumArtReceiver.requestCurrentPreviewAlbumArt()
        trackMatrixLog(
            "requestAlbumArt index=\(index) " +
                "trackId=\(trackID) timeMs=\(artRequestAt) quality=preview result=\(artRequested)"
        )
        guard index < 10 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) { [weak self] in
                guard let self, self.isActiveTrackMatrixRun(runID) else { return }
                self.trackMatrixLog("end timeMs=\(self.currentTimeMs())")
                self.trackMatrixV31Active = false
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) { [weak self] in
            guard let self else { return }
            guard self.isActiveTrackMatrixRun(runID) else {
                self.log("[TrackMatrixV31] runId=\(runID) ignored reason=stale_next activeRunId=\(self.trackMatrixV31RunID)")
                return
            }
            let beforeNext = self.currentTrackID
            self.trackMatrixLog(
                "next index=\(index) " +
                    "fromTrackId=\(beforeNext) timeMs=\(self.currentTimeMs())"
            )
            self.sendNext()
            self.waitTrackMatrixV31TrackChange(
                nextIndex: index + 1,
                previousTrackID: beforeNext,
                attempt: 0,
                retriedNext: false,
                forceRetryCount: 0,
                runID: runID
            )
        }
    }

    private func waitTrackMatrixV31TrackChange(
        nextIndex: Int,
        previousTrackID: String,
        attempt: Int,
        retriedNext: Bool,
        forceRetryCount: Int,
        runID: String
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            guard self.isActiveTrackMatrixRun(runID) else {
                self.log("[TrackMatrixV31] runId=\(runID) ignored reason=stale_wait activeRunId=\(self.trackMatrixV31RunID)")
                return
            }
            let current = self.currentTrackID
            if !current.isEmpty, !previousTrackID.isEmpty, current != previousTrackID {
                self.trackMatrixLog(
                    "trackChanged nextIndex=\(nextIndex) " +
                        "previousTrackId=\(previousTrackID) currentTrackId=\(current) " +
                        "attempt=\(attempt) timeMs=\(self.currentTimeMs())"
                )
                self.runTrackMatrixV31Sample(index: nextIndex, previousTrackID: previousTrackID, runID: runID)
                return
            }
            if attempt == 4, !retriedNext {
                self.trackMatrixLog(
                    "retryNext nextIndex=\(nextIndex) " +
                        "previousTrackId=\(previousTrackID) currentTrackId=\(current)"
                )
                self.sendNext()
                self.waitTrackMatrixV31TrackChange(
                    nextIndex: nextIndex,
                    previousTrackID: previousTrackID,
                    attempt: attempt + 1,
                    retriedNext: true,
                    forceRetryCount: forceRetryCount,
                    runID: runID
                )
                return
            }
            if attempt >= 14 {
                self.trackMatrixLog(
                    "track_not_changed nextIndex=\(nextIndex) " +
                        "previousTrackId=\(previousTrackID) currentTrackId=\(current) " +
                        "forceRetryCount=\(forceRetryCount)"
                )
                if forceRetryCount >= 3 {
                    self.trackMatrixLog(
                        "abort reason=track_not_changed " +
                            "nextIndex=\(nextIndex) previousTrackId=\(previousTrackID)"
                    )
                    self.trackMatrixV31Active = false
                    return
                }
                self.sendNext()
                self.waitTrackMatrixV31TrackChange(
                    nextIndex: nextIndex,
                    previousTrackID: previousTrackID,
                    attempt: 0,
                    retriedNext: false,
                    forceRetryCount: forceRetryCount + 1,
                    runID: runID
                )
                return
            }
            self.waitTrackMatrixV31TrackChange(
                nextIndex: nextIndex,
                previousTrackID: previousTrackID,
                attempt: attempt + 1,
                retriedNext: retriedNext,
                forceRetryCount: forceRetryCount,
                runID: runID
            )
        }
    }

    private func scheduleSourceCapabilitySmokeTest() {
        log("[SourceCapabilitySmoke] scheduled")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.runSourceCapabilityWhenReady(attempt: 0)
        }
    }

    private func runSourceCapabilityWhenReady(attempt: Int) {
        let ready = sonyPeripheral?.state == .connected &&
            sonyCommandCharacteristic != nil &&
            sonyStatusCharacteristic != nil &&
            isConnectionHealthyOrSuspect
        guard ready else {
            if attempt >= 40 {
                log(
                    "[SourceCapabilitySmoke] abort reason=not_ready " +
                        "attempt=\(attempt) connected=\(sonyPeripheral?.state == .connected) " +
                        "commandReady=\(sonyCommandCharacteristic != nil) " +
                        "statusReady=\(sonyStatusCharacteristic != nil) " +
                        "health=\(connectionHealthState)"
                )
                return
            }
            log(
                "[SourceCapabilitySmoke] waiting connection attempt=\(attempt) " +
                    "connected=\(sonyPeripheral?.state == .connected) " +
                    "commandReady=\(sonyCommandCharacteristic != nil) " +
                    "statusReady=\(sonyStatusCharacteristic != nil) " +
                    "health=\(connectionHealthState)"
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.runSourceCapabilityWhenReady(attempt: attempt + 1)
            }
            return
        }
        runSourceCapabilitySequence()
    }

    private func runSourceCapabilitySequence() {
        log("[SourceCapabilitySmoke] start")
        for index in 0..<5 {
            // The observable display state intentionally settles after the raw
            // CoreBluetooth state. Give it a short grace period so the smoke
            // request exercises the wire instead of being locally rejected.
            let delay = 0.8 + TimeInterval(index * 30)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.log(
                    "[SourceCapabilitySmoke] sample=\(index + 1) " +
                        "trackId=\(self.currentTrackID) title=\(self.title.prefix(40))"
                )
                self.sendGetPlaybackState()
                self.sendGetFullLyrics(force: true)
                let requested = self.requestCurrentHqAlbumArt(forceRefresh: true)
                self.log(
                    "[SourceCapabilitySmoke] albumArt force request result=\(requested)"
                )
            }
        }
    }

    private func scheduleControlE2ESmokeTest() {
        log("[ControlE2E] scheduled")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.runControlE2EWhenReady(attempt: 0)
        }
    }

    private func runControlE2EWhenReady(attempt: Int) {
        let ready = sonyPeripheral?.state == .connected &&
            sonyCommandCharacteristic != nil &&
            sonyStatusCharacteristic != nil &&
            isConnectionHealthyOrSuspect
        guard ready else {
            if attempt >= 30 {
                log(
                    "[ControlE2E] abort reason=not_ready " +
                        "attempt=\(attempt) connected=\(sonyPeripheral?.state == .connected) " +
                        "commandReady=\(sonyCommandCharacteristic != nil) " +
                        "statusReady=\(sonyStatusCharacteristic != nil) " +
                        "health=\(connectionHealthState)"
                )
                return
            }
            log(
                "[ControlE2E] waiting connection attempt=\(attempt) " +
                    "connected=\(sonyPeripheral?.state == .connected) " +
                    "commandReady=\(sonyCommandCharacteristic != nil) " +
                    "statusReady=\(sonyStatusCharacteristic != nil) " +
                    "health=\(connectionHealthState)"
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.runControlE2EWhenReady(attempt: attempt + 1)
            }
            return
        }
        runControlE2ESequence()
    }

    private func runControlE2ESequence() {
        let startMs = currentTimeMs()
        log(
            "[ControlE2E] start timeMs=\(startMs) " +
                "trackId=\(currentTrackID) title=\(title.prefix(40)) " +
                "position=\(displayPositionMs) duration=\(durationMs)"
        )
        var delay: TimeInterval = 0
        scheduleControlE2EStep(name: "GET_PLAYBACK_STATE", delay: delay) { [weak self] in
            self?.sendGetPlaybackState()
        }
        delay += 1.0
        scheduleControlE2EStep(name: "GET_VOLUME", delay: delay) { [weak self] in
            self?.sendGetVolume()
        }
        delay += 1.0
        scheduleControlE2EStep(name: "PLAY_PAUSE", delay: delay) { [weak self] in
            self?.sendPlayPause()
        }
        delay += 2.0
        scheduleControlE2EStep(name: "PLAY_PAUSE_RESTORE", delay: delay) { [weak self] in
            self?.sendPlayPause()
        }
        delay += 2.0
        scheduleControlE2EStep(name: "NEXT", delay: delay) { [weak self] in
            self?.sendNext()
        }
        delay += 4.0
        scheduleControlE2EStep(name: "PREVIOUS", delay: delay) { [weak self] in
            self?.sendPrevious()
        }
        delay += 4.0
        scheduleControlE2EStep(name: "VOLUME_UP", delay: delay) { [weak self] in
            self?.sendVolumeUp()
        }
        delay += 1.5
        scheduleControlE2EStep(name: "VOLUME_DOWN", delay: delay) { [weak self] in
            self?.sendVolumeDown()
        }
        delay += 1.5
        scheduleControlE2EStep(name: "SEEK_TO", delay: delay) { [weak self] in
            guard let self else { return }
            let current = self.displayPositionMs
            let duration = self.durationMs
            let target: Int64
            if duration > 30_000 {
                target = min(max(current + 15_000, 0), max(duration - 5_000, 0))
            } else {
                target = max(current + 15_000, 0)
            }
            self.log(
                "[ControlE2E] seek target=\(target) " +
                    "from=\(current) duration=\(duration)"
            )
            self.seek(to: target)
            self.refreshPlaybackState(after: 0.7)
        }
        delay += 2.0
        scheduleControlE2EStep(name: "GET_FULL_LYRICS", delay: delay) { [weak self] in
            self?.sendGetFullLyrics(force: true)
        }
        delay += 2.0
        scheduleControlE2EStep(name: "REQUEST_HQ_ALBUM_ART", delay: delay) { [weak self] in
            guard let self else { return }
            let requested = self.requestCurrentHqAlbumArt()
            self.log("[ControlE2E] albumArt request result=\(requested)")
        }
        delay += 2.0
        scheduleControlE2EStep(name: "FINAL_GET_PLAYBACK_STATE", delay: delay) { [weak self] in
            self?.sendGetPlaybackState()
        }
        delay += 1.0
        scheduleControlE2EStep(name: "END", delay: delay) { [weak self] in
            guard let self else { return }
            self.log(
                "[ControlE2E] end timeMs=\(self.currentTimeMs()) " +
                    "trackId=\(self.currentTrackID) position=\(self.displayPositionMs)"
            )
        }
    }

    private func scheduleControlE2EStep(
        name: String,
        delay: TimeInterval,
        action: @escaping () -> Void
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.log("[ControlE2E] step=\(name) action=start delayMs=\(Int(delay * 1_000))")
            action()
            self?.log("[ControlE2E] step=\(name) action=sent")
        }
    }
    #endif

    deinit {
        LiveActivityCommandBridge.shared.unregister(self)
        playbackPerformanceSubscription?.cancel()
        progressLifecycleObservers.forEach(progressNotificationCenter.removeObserver)
        progressTimer?.cancel()
        mainHeartbeatWorkItem?.cancel()
        healthCheckWorkItem?.cancel()
        healthProbeTimeoutWorkItem?.cancel()
        subscribeNotifyTimeoutWorkItem?.cancel()
        foregroundValidationTimeoutWorkItem?.cancel()
        foregroundInflightSettleWorkItem?.cancel()
        historyRequestTimeouts.values.forEach { $0.cancel() }
        lyricDiagnosticTimeout?.cancel()
        backgroundArtworkTask?.end()
        NotificationCenter.default.removeObserver(self)
    }

    func startPeripheral() {
        setMode("Peripheral / GATT Server (Scheme B)")
        shouldStartAdvertising = true
        _ = peripheralManager
        log("[BLE-B] Start BLE Peripheral requested")

        if peripheralManager.state == .poweredOn {
            configurePeripheralService()
        } else {
            setStatus("Waiting for Bluetooth")
        }
    }

    func scanSony() {
        log("[BLE-iOS] scanSony called")
        if sonyPeripheral?.state == .connected,
           connectionHealthState == ConnectionHealthState.stale.rawValue ||
            connectionHealthState == ConnectionHealthState.disconnected.rawValue {
            performHardReconnect(reason: "manual scan unhealthy state=\(connectionHealthState)", manual: true)
            return
        }
        cancelPendingReconnect(reason: "manual scan")
        manualReconnectCount += 1
        autoReconnectAttempt = 0
        setMode("BLE Central / GATT Client")
        shouldScanWhenPoweredOn = true
        _ = centralManager
        log("[BLE-iOS] central state=\(centralManager.state.rawValue)")

        guard centralManager.state == .poweredOn else {
            setStatus("未连接")
            log("[BLE] waiting for Bluetooth")
            return
        }

        beginSonyScan(reason: "manual scan", isAutoReconnect: false, force: false)
    }

    func scanSonyFromMenu() {
        log("[UI] menu scan reconnect tapped")
        scanSony()
    }

    func setAutoReconnectEnabled(_ enabled: Bool) {
        preferences.autoReconnectEnabled = enabled
        autoReconnectEnabled = enabled
        log("[BLE-Reconnect] enabled=\(enabled)")
        if enabled {
            scheduleReconnect(reason: "enabled", immediate: true)
        } else {
            cancelPendingReconnect(reason: "disabled")
            if systemAutoReconnectInProgress, let sonyPeripheral {
                systemAutoReconnectInProgress = false
                systemAutoReconnectStartedAt = nil
                isConnectingToSony = false
                centralManager.cancelPeripheralConnection(sonyPeripheral)
                self.sonyPeripheral = nil
            }
            setAutoReconnectState(.idle)
        }
    }

    func forceReconnect() {
        log("[BLE-Reconnect] hard reconnect requested reason=manual")
        performHardReconnect(reason: "manual force reconnect", manual: true)
    }

    func resyncCurrentPlaybackFromDevice() {
        syncAfterReconnect(reason: "device detail manual resync")
    }

    private func performHardReconnect(
        reason: String,
        manual: Bool,
        preserveConnectedPresentation: Bool = false
    ) {
        let now = Date()
        if !manual,
           let lastHardReconnectAt,
           Int64(now.timeIntervalSince(lastHardReconnectAt) * 1_000) < CONNECTION_HEALTH_HARD_RECONNECT_MIN_INTERVAL_MS {
            log("[BLE-Health] hard reconnect skipped reason=rate limited trigger=\(reason)")
            setConnectionHealth(.stale, reason: "hard reconnect rate limited")
            return
        }
        if preserveConnectedPresentation {
            beginConnectedRecoveryPresentation(reason: reason)
        } else {
            finishConnectedRecoveryPresentation(
                reason: "visible hard reconnect",
                refresh: false
            )
        }
        lastHardReconnectAt = now
        systemAutoReconnectInProgress = false
        systemAutoReconnectStartedAt = nil
        connectionHealthHardReconnectCount += 1
        log("[BLE-Health] hard reconnect reason=\(reason)")
        cancelPendingReconnect(reason: manual ? "manual hard reconnect" : "force reconnect")
        if manual {
            manualReconnectCount += 1
            autoReconnectAttempt = 0
        }
        connectionAttemptId = UUID()
        connectionHealthAttemptId = connectionAttemptId.uuidString
        connectionHealthLastHardReconnectReason = reason
        log("[BLE-Reconnect] hard reconnect reason=\(reason) manual=\(manual) attempt=\(connectionAttemptId.uuidString)")
        stopHealthMonitoring(reason: "hard reconnect")
        currentScanIsAutoReconnect = false
        currentConnectIsAutoReconnect = false
        currentConnectIsRetrievedPeripheral = false
        scanTimeoutWorkItem?.cancel()
        connectTimeoutWorkItem?.cancel()
        connectTimeoutWorkItem = nil
        centralManager.stopScan()
        if let sonyPeripheral, sonyPeripheral.state != .disconnected {
            centralManager.cancelPeripheralConnection(sonyPeripheral)
        }
        clearConnectionTransports(reason: "force reconnect")
        sonyPeripheral = nil
        if !preservesConnectedPresentationDuringRecovery {
            connectedDeviceName = "-"
        }
        setConnectionHealth(.disconnected, reason: reason)
        setStatus("正在重新连接")
        refreshConnectionDisplayState(reason: "hard reconnect \(reason)")
        if manual {
            log("[BLE-Reconnect] start fresh scan")
            beginSonyScan(reason: "force reconnect", isAutoReconnect: false, force: true)
        } else {
            setAutoReconnectState(.failed)
            scheduleReconnect(reason: "hard reconnect: \(reason)", immediate: false)
        }
    }

    func forgetLastSonyDevice() {
        UserDefaults.standard.removeObject(forKey: AUTO_RECONNECT_LAST_PERIPHERAL_KEY)
        autoReconnectLastPeripheralId = "-"
        log("[BLE-Reconnect] forget last Sony device")
    }

    func sendPlayPause() {
        sendUserCommand(cmd: "PLAY_PAUSE")
        refreshPlaybackState(after: CommandRefreshPolicy.fallbackDelay(for: "PLAY_PAUSE"))
    }

    func sendNext() {
        sendUserCommand(cmd: "NEXT")
        refreshPlaybackState(after: CommandRefreshPolicy.fallbackDelay(for: "NEXT"))
    }

    func sendPrevious() {
        sendUserCommand(cmd: "PREVIOUS")
        refreshPlaybackState(after: CommandRefreshPolicy.fallbackDelay(for: "PREVIOUS"))
    }

    func sendVolumeUp() {
        sendUserCommand(cmd: "VOLUME_UP")
        refreshVolume(after: 0.3)
    }

    func sendVolumeDown() {
        sendUserCommand(cmd: "VOLUME_DOWN")
        refreshVolume(after: 0.3)
    }

    func sendGetPlaybackState() {
        sendCommand(cmd: "GET_PLAYBACK_STATE")
    }

    func sendGetVolume() {
        sendCommand(cmd: "GET_VOLUME")
    }

    func sendGetFullLyrics(force: Bool = false) {
        requestFullLyricsIfNeeded(force: force)
    }

    func requestLyricDiagnostic(manual: Bool = false) {
        let trackID = currentTrackID
        guard !trackID.isEmpty, connectionStatus == "已连接", appLifecycleState == "active" else {
            finishLyricDiagnosticRequest(error: "诊断暂不可用，请确认连接后重试")
            log("[LyricsDiag-iOS] request skipped reason=not ready")
            return
        }
        if !manual,
           let last = lastAutomaticLyricDiagnosticRequestAt[trackID],
           Date().timeIntervalSince(last) < 10 {
            log("[LyricsDiag-iOS] request skipped reason=rate limited trackId=\(trackID)")
            return
        }
        if !manual {
            lastAutomaticLyricDiagnosticRequestAt[trackID] = Date()
        }
        finishLyricDiagnosticRequest()
        lyricDiagnosticLoading = true
        let token = UUID()
        lyricDiagnosticRequestToken = token
        let sequence = nextCommandSeq()
        lyricDiagnosticRequestSequence = sequence
        log("[LyricsDiag-iOS] request trackId=\(trackID) manual=\(manual)")
        guard sendCommand(
            cmd: "GET_LYRIC_DIAGNOSTIC",
            extra: [
                "trackId": trackID,
                "time": Int64(Date().timeIntervalSince1970 * 1_000)
            ],
            seq: sequence
        ) else {
            finishLyricDiagnosticRequest(error: "诊断暂不可用，请确认连接后重试")
            return
        }
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.lyricDiagnosticRequestToken == token else { return }
            self.finishLyricDiagnosticRequest(error: "诊断请求超时，请重试")
        }
        lyricDiagnosticTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + responseTimeout(default: 10), execute: timeout)
    }

    private func responseTimeout(default seconds: TimeInterval) -> TimeInterval {
        #if DEBUG
        return responseTimeoutForTesting ?? seconds
        #else
        return seconds
        #endif
    }

    private func finishLyricDiagnosticRequest(error: String? = nil) {
        lyricDiagnosticTimeout?.cancel()
        lyricDiagnosticTimeout = nil
        lyricDiagnosticRequestToken = UUID()
        if let sequence = lyricDiagnosticRequestSequence {
            pendingCommandWrites.removeAll { $0.seq == sequence }
        }
        lyricDiagnosticRequestSequence = nil
        lyricDiagnosticLoading = false
        lyricDiagnosticRequestError = error
        if error != nil {
            lastAutomaticLyricDiagnosticRequestAt.removeValue(forKey: currentTrackID)
        }
    }

    func refreshNowPlayingDiagnostics() {
        log("[NowDiag] refresh all start trackId=\(currentTrackID)")
        sendGetPlaybackState()
        sendGetVolume()
        requestLyricDiagnostic(manual: true)
        _ = makeNowPlayingDiagnosticSnapshot()
        log("[NowDiag] refresh all requested trackId=\(currentTrackID)")
    }

    func refreshSystemHealthOverview() {
        log("[SystemHealth] refresh requested trackId=\(currentTrackID)")
        sendGetPlaybackState()
        requestLyricDiagnostic(manual: true)
    }

    func refreshCurrentLyricFromNowPlayingDiagnostics() {
        log("[NowDiag] refresh lyric requested trackId=\(currentTrackID)")
        requestLyricDiagnostic(manual: true)
        sendGetFullLyrics(force: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.log("[NowDiag] lyric refresh completed trackId=\(self?.currentTrackID ?? "-")")
        }
    }

    func retryCurrentLyricsFromMain() {
        let trackID = currentTrackID
        guard !trackID.isEmpty else { return }
        fullLyricsRequestStartTimeouts.removeValue(forKey: trackID)?.cancel()
        fullLyricsRequestStartRetryCounts.removeValue(forKey: trackID)
        requestedFullLyricsTrackIDs.remove(trackID)
        completedFullLyricsTrackIDs.remove(trackID)
        fullLyricsRequestToken = UUID()
        pendingFullLyricsDescriptor = nil
        requestedValidationDescriptor = nil
        resetSecondaryDocument()
        fullLyricsUnavailableTrackIDs.remove(trackID)
        fullLyricsDelayedRetryTrackIDs.remove(trackID)
        requestedLyricWindowTrackIDs.remove(trackID)
        lyricDiagnostic = nil
        lyricDiagnosticLoading = true
        mediaLoadingState.lyric = .waitingQqQrc
        log("[LyricRetry] main UI retry current trackId=\(trackID)")
        sendCommand(
            cmd: "GET_FULL_LYRICS",
            extra: [
                "trackId": trackID,
                "positionMs": displayPositionMs,
                "includeWordsAroundCurrent": true,
                "forceRefresh": true,
                "format": serverSupportsFullLyricsZlib ? "zlib-json-v1" : "legacy"
            ]
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            guard let self, self.currentTrackID == trackID else { return }
            if self.serverSupportsLyricWindow {
                self.requestedLyricWindowTrackIDs.remove(trackID)
                self.requestLyricWindow(trackID: trackID)
            }
            self.requestFullLyricsIfNeeded(force: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            guard let self, self.currentTrackID == trackID else { return }
            self.requestLyricDiagnostic(manual: true)
        }
    }

    func retryCurrentAlbumArtFromMain() {
        mediaLoadingState.artwork = .preview(received: 0, expected: 0)
        let requested = forceRefreshCurrentAlbumArt()
        log("[AlbumArtRefresh] main UI retry requested=\(requested)")
    }

    @discardableResult
    func requestCurrentHqAlbumArt(forceRefresh: Bool = false) -> Bool {
        albumArtReceiver.requestCurrentHqAlbumArt(forceRefresh: forceRefresh)
    }

    @discardableResult
    func forceRefreshCurrentAlbumArt() -> Bool {
        albumArtReceiver.forceRefreshCurrentAlbumArt()
    }

    func noteNowPlayingDiagnosticsCopied(trackId: String) {
        log("[NowDiag] copied diagnostics trackId=\(trackId)")
    }

    func makeNowPlayingDiagnosticSnapshot() -> NowPlayingDiagnosticSnapshot {
        let hqWriteLength = sonyPeripheral?.maximumWriteValueLength(for: .withResponse) ?? 0
        let connection = ConnectionDiagnosticSnapshot(
            connectionStatus: connectionStatus,
            displayState: connectionDisplayState,
            healthState: connectionHealthState,
            autoReconnectState: autoReconnectState,
            autoReconnectAttempt: autoReconnectAttempt,
            mtuBytes: hqWriteLength > 0 ? hqWriteLength + 3 : 0,
            lastNotifyAgeMs: connectionHealthLastNotifyAgeMs,
            peripheralState: connectionHealthPeripheralState,
            characteristicReady: connectionHealthCharacteristicReady,
            probeInFlight: connectionHealthProbeInFlight,
            lastHardReconnectReason: connectionHealthLastHardReconnectReason,
            reconnectWorkItemExists: autoReconnectWorkItemExists
        )
        let artwork = albumArtReceiver.snapshot()
        let selfHealing = selfHealingEngine.evaluate(
            trackId: currentTrackID,
            title: title,
            connection: connection,
            artwork: artwork,
            lyric: lyricDiagnostic,
            currentLyric: lyric,
            fullLyricsLineCount: fullLyrics.count,
            isFullLyricsCurrent: isFullLyricsCurrent
        )
        return NowPlayingDiagnosticSnapshot(
            generatedAt: Date(),
            title: title,
            artist: artist,
            album: album,
            trackId: currentTrackID,
            albumArtId: artwork.id,
            albumArtDisplayQuality: artwork.displayQuality.label,
            displayArtworkPixelWidth: artwork.displayPixelWidth,
            displayArtworkPixelHeight: artwork.displayPixelHeight,
            artworkEnhancementStatus: artwork.enhancementStatus,
            artworkCaches: artwork.caches,
            hqUnavailableReason: artwork.hqUnavailableReason,
            hqUnavailableBestBytes: artwork.hqUnavailableBestBytes,
            hqUnavailableBestChunks: artwork.hqUnavailableBestChunks,
            hqUnavailableMinCandidateScale: artwork.hqUnavailableMinCandidateScale,
            albumArtTransfer: artwork.transfer,
            predictiveAlbumArt: PredictiveAlbumArtDiagnosticSnapshot(
                lastAlbumArtId: artwork.predictive.lastAlbumArtId,
                pendingHq: artwork.predictive.pendingHq,
                pendingHqId: artwork.predictive.pendingHqId,
                lastSkipReason: artwork.predictive.lastSkipReason,
                offerCount: artwork.predictive.offerCount,
                hqPrefetchScheduled: artwork.predictive.hqPrefetchScheduled,
                hqPrefetchSent: artwork.predictive.hqPrefetchSent,
                hqPrefetchSkippedCacheHit: artwork.predictive.hqPrefetchSkippedCacheHit,
                hqPrefetchSkippedInFlight: artwork.predictive.hqPrefetchSkippedInFlight,
                hqPrefetchSkippedNotConnected: artwork.predictive.hqPrefetchSkippedNotConnected,
                hqPrefetchCancelledTrackChanged: artwork.predictive.hqPrefetchCancelledTrackChanged,
                hqArrivedBeforeDisplayCount: artwork.predictive.hqArrivedBeforeDisplayCount,
                avgOfferToHqRequestMs: artwork.predictive.avgOfferToHqRequestMs,
                avgOfferToHqReadyMs: artwork.predictive.avgOfferToHqReadyMs,
                lastOfferToHqRequestMs: artwork.predictive.lastOfferToHqRequestMs,
                lastOfferToHqReadyMs: artwork.predictive.lastOfferToHqReadyMs
            ),
            isPlaying: isPlaying,
            positionMs: displayPositionMs,
            durationMs: durationMs,
            currentLyric: lyric,
            lyricDiagnostic: lyricDiagnostic,
            fullLyricsLineCount: fullLyrics.count,
            isFullLyricsCurrent: isFullLyricsCurrent,
            isFullLyricsReceiving: isFullLyricsReceiving,
            currentWord: CurrentWordDiagnosticSnapshot(
                lineIndex: currentWordLineIndex,
                wordIndex: currentWordIndex,
                pushCount: currentWordPushCount,
                dropCount: currentWordDropCount,
                averageUpdateIntervalMs: currentWordAverageUpdateIntervalMs,
                lastLatencyMs: currentWordLastLatencyMs,
                automaticSyncEnabled: automaticLyricSyncEnabled,
                automaticCompensationMs: lyricAutomaticCompensationMs,
                manualFineTuneMs: karaokeOffsetMs,
                legacyFallbackMs: legacyLyricFallbackOffsetMs,
                clockBestRoundTripMs: lyricClockBestRoundTripMs,
                clockOffsetJitterMs: lyricClockOffsetJitterMs,
                clockSampleCount: lyricClockSampleCount,
                clockSyncConfident: lyricClockSyncConfident
            ),
            connection: connection,
            selfHealing: selfHealing
        )
    }

    func setKaraokeOffsetMs(_ value: Int64) {
        let normalized = min(max(value, -2_000), 2_000)
        preferences.lyricOffsetMs = Int(normalized)
        karaokeOffsetMs = normalized
        log("[Lyrics-iOS] manual fine tune offsetMs=\(value)")
    }

    func setAutomaticLyricSyncEnabled(_ enabled: Bool) {
        guard automaticLyricSyncEnabled != enabled else { return }
        preferences.automaticLyricSyncEnabled = enabled
        automaticLyricSyncEnabled = enabled
        if !enabled {
            lyricAutomaticCompensationMs = 0
        }
        log("[Lyrics-iOS] automatic sync enabled=\(enabled)")
    }

    func refreshLiveActivityAppearance() {
        log("[LiveActivity] refresh appearance requested")
        updateLiveActivity(force: true, reason: "preferences")
    }

    func makeLyricsPresentationSnapshot() -> LyricsPresentationSnapshot {
        let now = lyricsPresentationUptime()
        let deadline = lyricsConfirmedUptime + (lyricsConfirmedWasPlaying ? 45 : 300)
        let confirmed = lyricsConfirmedTrackID == currentTrackID &&
            lyricsConfirmedGeneration == currentTrackGeneration &&
            lyricsConfirmedServerSessionID == serverSessionId && lyricsConfirmedUptime > 0 &&
            (capabilitiesServerSessionID == "-" || serverSessionId == capabilitiesServerSessionID)
        let fresh = confirmed && now < deadline
        var position = displayPositionMs
        if fresh, isPlaying, !isSeeking, durationMs > 0 {
            let elapsed = max(progressTimeMs() - playbackAnchorElapsedMs, 0)
            position = (basePlaybackPositionMs + Int64(Double(elapsed) * max(remotePlaybackSpeed, 0)))
                .clamped(to: 0...durationMs)
        }
        let resolved = resolveCurrentLyric(positionMs: position, fullLyrics: fullLyrics, playbackStateLyric: lyric)
        var text = resolved.text
        var lineIndex = resolved.lineIndex
        var status: LyricsPresentationSnapshot.Status = .ready
        if liveActivityConnectionState == "disconnected" {
            status = .disconnected
        } else if liveActivityConnectionState != "connected" || isShowingLastNowPlayingSnapshot ||
                    currentTrackID.isEmpty || !confirmed {
            status = .syncing
        } else if !fresh {
            status = .stale
        } else if fullLyricsTrackId == currentTrackID, let first = fullLyrics.first {
            let effectivePosition = karaokePositionMs(rawPositionMs: position)
            if effectivePosition < first.timeMs {
                status = .intro
                lineIndex = -1
            } else if let index = currentLyricIndex(lines: fullLyrics, positionMs: effectivePosition) {
                let line = fullLyrics[index]
                if line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    (line.durationMs > 0 && effectivePosition >= line.timeMs + line.durationMs) {
                    status = .instrumental
                }
            }
        }
        if status == .ready, text.isEmpty || text == "暂无歌词" || text == "-" {
            status = fullLyricsUnavailableTrackIDs.contains(currentTrackID) ? .unavailable : .loading
        }
        if status != .ready { text = "" }
        var nextText = ""
        if fresh, fullLyricsTrackId == currentTrackID,
           status == .ready || status == .intro || status == .instrumental {
            // Reuse the accepted timeline; never borrow the next line from an old song.
            nextText = fullLyrics.dropFirst(max(lineIndex + 1, 0))
                .first { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?.text ?? ""
        }
        let key = LyricsPresentationSnapshot.Key(
            trackID: currentTrackID, trackGeneration: currentTrackGeneration,
            timelineRevision: lyricsTimelineRevision, lineIndex: lineIndex, text: text,
            title: title, artist: artist, isPlaying: isPlaying, status: status, nextText: nextText
        )
        if key != lastLyricsPresentationKey {
            lyricsPresentationRevision &+= 1
            lastLyricsPresentationKey = key
        }
        return LyricsPresentationSnapshot(
            trackID: currentTrackID, trackGeneration: currentTrackGeneration,
            revision: lyricsPresentationRevision, timelineRevision: lyricsTimelineRevision,
            lineIndex: lineIndex, text: text, title: title, artist: artist, isPlaying: isPlaying,
            status: status, validUntilUptime: deadline,
            playbackControlState: lyricsStore.floatingPlaybackControlState, nextText: nextText
        )
    }

    private func confirmLyricsPresentationClock() {
        lyricsConfirmedTrackID = currentTrackID
        lyricsConfirmedGeneration = currentTrackGeneration
        lyricsConfirmedServerSessionID = serverSessionId
        lyricsConfirmedUptime = lyricsPresentationUptime()
        lyricsConfirmedWasPlaying = isPlaying
    }

    @MainActor
    func requestFloatingLyricsPlayback(_ target: Bool) -> Bool {
        floatingPlaybackTargetPolicy.expire(now: lyricsPresentationUptime())
        syncFloatingPlaybackControlState()
        let snapshot = makeLyricsPresentationSnapshot()
        guard !isSeeking, snapshot.hasAuthoritativePlayback,
              lyricsPresentationUptime() < snapshot.validUntilUptime else {
            if floatingPlaybackTargetPolicy.controlState != .unknown {
                lyricsStore.updateFloatingPlaybackControlState(.unavailable)
            }
            return false
        }
        let reserved = floatingPlaybackTargetPolicy.request(
            target: target, snapshot: snapshot,
            confirmationRevision: lyricsPlaybackConfirmationRevision, now: lyricsPresentationUptime(),
            connectionEpoch: connectionTransportEpoch, serverSessionID: serverSessionId
        )
        syncFloatingPlaybackControlState()
        // true means an accepted intent or an already confirmed target, never
        // media execution. The observable state explicitly shows pending/unknown.
        guard reserved else {
            return floatingPlaybackTargetPolicy.controlState == .idle ||
                floatingPlaybackTargetPolicy.controlState == .pending
        }
        return sendFloatingLyricsPlaybackCommand(allowDeferredRetry: true)
    }

    @MainActor
    private func reconcileFloatingLyricsPlayback(allowDeferredRetry: Bool = true) {
        floatingPlaybackTargetPolicy.expire(now: lyricsPresentationUptime())
        syncFloatingPlaybackControlState()
        guard !isSeeking else { return }
        let snapshot = makeLyricsPresentationSnapshot()
        let reserved = floatingPlaybackTargetPolicy.reconcile(
            snapshot: snapshot, confirmationRevision: lyricsPlaybackConfirmationRevision,
            now: lyricsPresentationUptime(), connectionEpoch: connectionTransportEpoch,
            serverSessionID: serverSessionId
        )
        syncFloatingPlaybackControlState()
        guard reserved else { return }
        _ = sendFloatingLyricsPlaybackCommand(allowDeferredRetry: allowDeferredRetry)
    }

    @MainActor
    private func sendFloatingLyricsPlaybackCommand(allowDeferredRetry: Bool) -> Bool {
        let sequence = nextCommandSeq()
        let issuedAt = Date()
        let result = floatingPlaybackCommandSender?(.playPause, sequence, issuedAt) ??
            sendLiveActivityCommand(.playPause, seq: sequence, issuedAt: issuedAt)
        if result == .sent {
            floatingPlaybackTargetPolicy.commandSent(sequence: sequence, now: lyricsPresentationUptime())
            syncFloatingPlaybackControlState()
            scheduleFloatingPlaybackResolution()
            return true
        }
        floatingPlaybackTargetPolicy.commandNotSent()
        // The next toggle was not sent. Respect the existing transport gate, then
        // recheck current authority and the last intent once, without blind retries.
        let transportBusy = result == .debounced || result == .writeInFlight
        if allowDeferredRetry, transportBusy {
            floatingPlaybackReconciliationTask?.cancel()
            let delayMs = result == .debounced
                ? LIVE_ACTIVITY_PLAY_PAUSE_DEBOUNCE_MS + 50
                : LIVE_ACTIVITY_WRITE_STALL_MS + 50
            floatingPlaybackReconciliationTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
                guard !Task.isCancelled, let self else { return }
                self.floatingPlaybackReconciliationTask = nil
                self.reconcileFloatingLyricsPlayback(allowDeferredRetry: false)
            }
            return true
        }
        floatingPlaybackTargetPolicy.commandSendFailed()
        syncFloatingPlaybackControlState()
        log("[Lyrics-PiP] playback target command not sent result=\(result)")
        return false
    }

    func cancelFloatingLyricsPlaybackIntent() {
        floatingPlaybackReconciliationTask?.cancel()
        floatingPlaybackReconciliationTask = nil
        floatingPlaybackTargetPolicy.cancelDesired()
        syncFloatingPlaybackControlState()
    }

    private func syncFloatingPlaybackControlState() {
        lyricsStore.updateFloatingPlaybackControlState(floatingPlaybackTargetPolicy.controlState)
        if floatingPlaybackTargetPolicy.takeStateQuery() {
            // One existing state request per recovery transition, never a toggle
            // retry or a polling loop. An unchanged report cannot release it.
            sendGetPlaybackState()
        }
        if floatingPlaybackTargetPolicy.receipt == nil {
            floatingPlaybackResolutionTask?.cancel()
            floatingPlaybackResolutionTask = nil
        }
    }

    @MainActor
    private func scheduleFloatingPlaybackResolution() {
        floatingPlaybackResolutionTask?.cancel()
        guard let receipt = floatingPlaybackTargetPolicy.receipt else { return }
        let delay = floatingPlaybackTargetPolicy.confirmationTimeout
        floatingPlaybackResolutionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self,
                  self.floatingPlaybackTargetPolicy.receipt == receipt else { return }
            self.floatingPlaybackResolutionTask = nil
            self.reconcileFloatingLyricsPlayback(allowDeferredRetry: false)
        }
    }

    func copyIOSLogs() {
        AppLogStore.shared.readRecentText { [weak self] text in
            guard let self else { return }
            if text.isEmpty {
                self.localLogActionStatus = "暂无 iOS 日志"
            } else {
                UIPasteboard.general.string = text
                self.localLogActionStatus = "已复制 iOS 日志"
            }
        }
    }

    func setUILogStreamingEnabled(_ enabled: Bool) {
        uiLogQueue.async { [weak self] in
            guard let self else { return }
            self.isUILogStreamingEnabled = enabled
            if !enabled {
                self.pendingUILogLines.removeAll(keepingCapacity: true)
                self.isUILogFlushScheduled = false
                return
            }
            AppLogStore.shared.readRecentText { [weak self] text in
                guard let self else { return }
                self.logs = text
                    .split(separator: "\n", omittingEmptySubsequences: true)
                    .suffix(300)
                    .map(String.init)
            }
        }
    }

    func clearIOSLogs() {
        AppLogStore.shared.clear { [weak self] in
            guard let self else { return }
            self.logs.removeAll()
            self.localLogActionStatus = "已清空 iOS 日志"
        }
    }

    func setArtworkEnhancementEnabled(_ enabled: Bool) {
        albumArtReceiver.setArtworkEnhancementEnabled(enabled)
    }

    func setArtworkEnhancementTargetPixelSize(_ value: Int) {
        albumArtReceiver.setArtworkEnhancementTargetPixelSize(value)
    }

    func setArtworkEnhancementSharpness(_ value: Double) {
        albumArtReceiver.setArtworkEnhancementSharpness(value)
    }

    func clearEnhancedArtworkCache() {
        albumArtReceiver.clearEnhancedArtworkCache()
    }

    var artworkEnhancementEnabledForPreferences: Bool {
        artworkEnhancementStatus.enabled
    }

    var currentMtuBytesForPreferences: Int {
        let writeLength = sonyPeripheral?.maximumWriteValueLength(for: .withResponse) ?? 0
        return writeLength > 0 ? writeLength + 3 : 0
    }

    func rebuildCurrentEnhancedArtwork() {
        albumArtReceiver.rebuildCurrentEnhancedArtwork()
    }

    func toggleArtworkEnhancementABComparison() {
        albumArtReceiver.toggleArtworkEnhancementABComparison()
    }

    func karaokePositionMs(rawPositionMs: Int64) -> Int64 {
        rawPositionMs + karaokeOffsetMs + legacyLyricFallbackOffsetMs
    }

    private var legacyLyricFallbackOffsetMs: Int64 {
        automaticLyricSyncEnabled &&
            !serverSupportsClockSyncV1 &&
            karaokeOffsetMs == 0
            ? 600
            : 0
    }

    private func resolveRemotePlaybackAnchor(
        object: [String: Any],
        remotePositionMs: Int64,
        timestampMs: Int64 = 0,
        isPlaying: Bool,
        durationMs: Int64? = nil
    ) -> RemotePlaybackAnchorResolution {
        guard automaticLyricSyncEnabled else {
            return .unavailable
        }
        let parsedSpeed = Self.doubleValue(object["speed"])
        let speed = parsedSpeed.isFinite && parsedSpeed > 0
            ? parsedSpeed
            : remotePlaybackSpeed
        let durationMs = durationMs ?? self.durationMs
        let sampleElapsedMs = Self.int64Value(object["sampleMono"])
        if sampleElapsedMs > 0 {
            let resolved = RemotePlaybackAnchorPolicy.resolve(
                remotePositionMs: remotePositionMs,
                serverSampleElapsedMs: sampleElapsedMs,
                localReceiveElapsedMs: monotonicTimeMs(),
                playbackSpeed: speed,
                isPlaying: isPlaying,
                durationMs: durationMs,
                synchronizer: clockSynchronizer
            )
            if resolved != .unavailable {
                return resolved
            }
        }
        if timestampMs > 0,
           serverSupportsClockSyncV1,
           lyricClockSyncConfident,
           let sonyUnixMinusElapsedMs {
            let bridgedServerSampleElapsedMs = timestampMs - sonyUnixMinusElapsedMs
            let resolved = RemotePlaybackAnchorPolicy.resolve(
                remotePositionMs: remotePositionMs,
                serverSampleElapsedMs: bridgedServerSampleElapsedMs,
                localReceiveElapsedMs: monotonicTimeMs(),
                playbackSpeed: speed,
                isPlaying: isPlaying,
                durationMs: durationMs,
                synchronizer: clockSynchronizer
            )
            if resolved != .unavailable {
                return resolved
            }
        }
        if timestampMs > 0,
           let sonyClockOffsetMs,
           !serverSupportsClockSyncV1 || lyricClockSyncConfident {
            let mappedSampleTimeMs = timestampMs - sonyClockOffsetMs
            let measuredAgeMs = currentTimeMs() - mappedSampleTimeMs
            return RemotePlaybackAnchorPolicy.resolve(
                remotePositionMs: remotePositionMs,
                measuredTransportAgeMs: measuredAgeMs,
                playbackSpeed: speed,
                isPlaying: isPlaying,
                durationMs: durationMs
            )
        }
        return .unavailable
    }

    private func calibratedRemotePosition(
        from resolution: RemotePlaybackAnchorResolution,
        remotePositionMs: Int64,
        source: String
    ) -> Int64? {
        switch resolution {
        case .unavailable:
            lyricAutomaticCompensationMs = 0
            return remotePositionMs
        case let .stale(transportAgeMs):
            lyricAutomaticCompensationMs = transportAgeMs
            let nowMs = currentTimeMs()
            if nowMs - lastStaleRemoteAnchorLogAtMs >= 1_000 {
                lastStaleRemoteAnchorLogAtMs = nowMs
                log(
                    "[ClockSync] stale anchor discarded source=\(source) " +
                        "ageMs=\(transportAgeMs) positionMs=\(remotePositionMs)"
                )
            }
            return nil
        case let .resolved(targetPositionMs, transportAgeMs):
            lyricAutomaticCompensationMs = automaticLyricSyncEnabled
                ? transportAgeMs
                : 0
            return RemotePlaybackAnchorPolicy.smoothedPosition(
                currentPositionMs: displayPositionMs,
                targetPositionMs: targetPositionMs
            )
        }
    }

    private func locallyResolvedWord(
        positionMs: Int64
    ) -> (lineIndex: Int, wordIndex: Int, text: String)? {
        guard isSameTrackId(incoming: fullLyricsTrackId, current: currentTrackID),
              let arrayIndex = currentLyricIndex(lines: fullLyrics, positionMs: positionMs),
              fullLyrics.indices.contains(arrayIndex) else {
            return nil
        }
        let line = fullLyrics[arrayIndex]
        var wordIndex = -1
        for (index, word) in line.words.enumerated() where word.startMs <= positionMs {
            wordIndex = index
        }
        return (line.index, wordIndex, line.text)
    }

    func resolveCurrentLyric(
        positionMs: Int64,
        fullLyrics: [LyricLine],
        playbackStateLyric: String
    ) -> ResolvedLyric {
        let trackID = currentTrackID
        let effectivePositionMs = karaokePositionMs(rawPositionMs: positionMs)
        if fullLyricsTrackId == trackID,
           !fullLyrics.isEmpty,
           let index = currentLyricIndex(lines: fullLyrics, positionMs: effectivePositionMs),
           fullLyrics.indices.contains(index) {
            let text = fullLyrics[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                return ResolvedLyric(
                    trackId: trackID,
                    lineIndex: fullLyrics[index].index,
                    text: text,
                    source: "fullLyrics"
                )
            }
        }

        let fallbackText = playbackStateLyric.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fallbackText.isEmpty {
            return ResolvedLyric(
                trackId: trackID,
                lineIndex: currentWordLineIndex,
                text: fallbackText,
                source: "playbackState"
            )
        }

        if trackID == lastLiveActivityLyricTrackID,
           !lastLiveActivityLyricText.isEmpty,
           lastLiveActivityLyricText != "暂无歌词" {
            return ResolvedLyric(
                trackId: trackID,
                lineIndex: lastLiveActivityLyricLineIndex,
                text: lastLiveActivityLyricText,
                source: "previous"
            )
        }

        return ResolvedLyric(
            trackId: trackID,
            lineIndex: -1,
            text: "暂无歌词",
            source: "none"
        )
    }

    func logKaraokeOffset(rawPositionMs: Int64) {
        let now = currentTimeMs()
        guard now - lastKaraokeOffsetLogAtMs >= 3_000 else { return }
        lastKaraokeOffsetLogAtMs = now
        log(
            "[Lyrics-iOS] automaticSync=\(automaticLyricSyncEnabled) " +
                "autoCompensationMs=\(lyricAutomaticCompensationMs) " +
                "manualOffsetMs=\(karaokeOffsetMs) " +
                "legacyFallbackMs=\(legacyLyricFallbackOffsetMs) " +
                "rawPosition=\(rawPositionMs) " +
                "effectivePosition=\(karaokePositionMs(rawPositionMs: rawPositionMs))"
        )
    }

    func sendGetSonyLogs() {
        remoteLogCopyStatus = ""
        isRemoteLogTransferInProgress = true
        sendCommand(cmd: "GET_LOGS", extra: ["limit": 30])
    }

    func copySonyLogs() {
        guard !remoteLogText.isEmpty else { return }
        UIPasteboard.general.string = remoteLogText
        remoteLogCopyStatus = "已复制 Sony 日志"
    }

    func sendDumpMediaFields() {
        resetMediaFieldDumpTransfer()
        mediaFieldDumpText = ""
        mediaFieldDumpCopyStatus = ""
        isMediaFieldDumpReceiving = true
        mediaFieldDumpProgressText = "Media dump receiving..."
        sendCommand(cmd: "DUMP_MEDIA_FIELDS")
    }

    func copyMediaFieldDump() {
        guard !mediaFieldDumpText.isEmpty else { return }
        UIPasteboard.general.string = mediaFieldDumpText
        mediaFieldDumpCopyStatus = "已复制 Media Field Dump"
    }

    func loadCachedPlaybackHistory() {
        if historyPhase == .ready, olderHistoryCursor != nil,
           !isLoadingMoreHistory, !isPlaybackHistorySyncing, !historyCommitPending {
            historyPhase = .idle
        }
        guard historyPhase == .idle || historyPhase == .failed else { return }
        historyPhase = .loading
        let revision = historyLoadRevision
        PlaybackHistoryStore.shared.loadSnapshot { [weak self] snapshot in
            DispatchQueue.main.async {
                guard let self, revision == self.historyLoadRevision else { return }
                guard let (rows, cursor) = snapshot else {
                    self.historyPhase = .failed
                    self.syncAfterHistoryLoad = false
                    self.playbackHistoryStatus = "历史缓存读取失败，请重试"
                    return
                }
                self.playbackHistorySessions = rows
                self.olderHistoryCursor = nil
                self.hasOlderHistory = true
                guard let cursor else {
                    self.historyPhase = .failed
                    self.syncAfterHistoryLoad = false
                    self.playbackHistoryStatus = "本地历史进度不可读，已暂停同步，请重试"
                    return
                }
                self.lastSyncedHistorySessionId = cursor
                self.historyPhase = .ready
                self.playbackHistoryStatus = rows.isEmpty ? "暂无本地历史" : "已加载本地历史"
                self.resumeHistoryIfNeeded()
            }
        }
        PlaybackHistoryStore.shared.loadStats { [weak self] stats in
            DispatchQueue.main.async {
                guard let self, self.historyLoadRevision == revision else { return }
                self.playbackStats = stats
            }
        }
    }

    private func resumeHistoryIfNeeded() {
        guard syncAfterHistoryLoad, !historyCommitPending, historyPhase == .ready else { return }
        syncAfterHistoryLoad = false
        let preview = previewAfterLoad
        previewAfterLoad = false
        syncPlaybackHistory(previewFirst: preview)
    }

    func syncPlaybackHistory(previewFirst: Bool = false) {
        guard connectionStatus == "已连接" else {
            playbackHistoryStatus = "Sony 未连接"
            log("[History-iOS] sync skipped reason=not connected")
            return
        }
        guard !isPlaybackHistorySyncing, !isLoadingMoreHistory else {
            playbackHistoryStatus = "同步中..."
            return
        }
        guard historyPhase != .clearing else { return }
        if historyPhase == .failed { loadCachedPlaybackHistory() }
        if historyPhase == .loading || historyCommitPending {
            previewAfterLoad = previewAfterLoad || previewFirst
            syncAfterHistoryLoad = true
            return
        }
        earliestOpenSession = nil
        refreshStatsAfterHistorySync = true
        playbackHistoryStatus = "同步播放历史..."
        if previewFirst, lastSyncedHistorySessionId == 0, playbackHistorySessions.isEmpty {
            var id = "history-head-\(UUID().uuidString.prefix(8))"
            #if DEBUG
            if let historyHeadIDForTesting { id = historyHeadIDForTesting }
            #endif
            sendHistoryRequest(requestId: id, kind: .head, cmd: "GET_PLAY_HISTORY_PAGE",
                               extra: ["requestId": id, "limit": 20])
        } else {
            requestPlaybackHistorySince(afterSessionId: lastSyncedHistorySessionId)
        }
    }

    func loadMorePlaybackHistory() {
        guard connectionStatus == "已连接" else {
            playbackHistoryStatus = "Sony 未连接"
            return
        }
        guard historyPhase != .loading, historyPhase != .failed, historyPhase != .clearing, !historyCommitPending,
              !isLoadingMoreHistory, !isPlaybackHistorySyncing, hasOlderHistory else { return }
        let beforeSessionId = olderHistoryCursor ?? playbackHistorySessions.last?.sessionId
        guard let beforeSessionId else {
            syncPlaybackHistory()
            return
        }
        olderHistoryCursor = beforeSessionId
        historyLoadRevision &+= 1
        let requestId = "history-page-\(UUID().uuidString.prefix(8))"
        log("[HistorySync] request page requestId=\(requestId) before=\(beforeSessionId)")
        sendHistoryRequest(
            requestId: requestId,
            kind: .page,
            cmd: "GET_PLAY_HISTORY_PAGE",
            extra: [
                "requestId": requestId,
                "beforeSessionId": beforeSessionId,
                "limit": 10
            ]
        )
    }

    func refreshPlaybackStats() {
        guard connectionStatus == "已连接" else { return }
        guard pendingPlaybackStatsRanges.isEmpty,
              !pendingHistoryRequests.values.contains(where: {
                  if case .stats = $0 { return true }
                  return false
              }) else { return }
        pendingPlaybackStatsRanges = ["TODAY", "WEEK", "MONTH"]
        requestNextPlaybackStats()
    }

    private func requestNextPlaybackStats() {
        guard connectionStatus == "已连接",
              !pendingPlaybackStatsRanges.isEmpty else { return }
        let range = pendingPlaybackStatsRanges.removeFirst()
        let requestId = "stats-\(range)-\(UUID().uuidString.prefix(8))"
        log("[HistorySync] request stats requestId=\(requestId) range=\(range)")
        sendHistoryRequest(
            requestId: requestId,
            kind: .stats(range),
            cmd: "GET_PLAY_STATS",
            extra: [
                "requestId": requestId,
                "range": range
            ]
        )
    }

    func clearLocalPlaybackHistory() {
        historyPhase = .clearing
        pendingHistoryBatch.removeAll()
        historyLoadRevision &+= 1
        olderHistoryCursor = nil
        hasOlderHistory = true
        resetHistoryRequests(reason: "local cache cleared")
        PlaybackHistoryStore.shared.clearChecked { [weak self] ok in
            DispatchQueue.main.async {
                guard let self else { return }
                self.historyPhase = ok ? .ready : .idle
                guard ok else {
                    self.playbackHistoryStatus = "历史清理失败，请重试"
                    self.loadCachedPlaybackHistory()
                    return
                }
                self.playbackHistorySessions = []
                self.playbackStats = [:]
                self.lastSyncedHistorySessionId = 0
                self.playbackHistoryStatus = "已清空 iPhone 本地缓存"
                self.log("[History-iOS] local cache cleared")
            }
        }
    }

    private func requestPlaybackHistorySince(afterSessionId: Int64) {
        historySinceCursor = afterSessionId
        let requestId = "history-since-\(UUID().uuidString.prefix(8))"
        log("[HistorySync] request since requestId=\(requestId) after=\(afterSessionId)")
        sendHistoryRequest(
            requestId: requestId,
            kind: .since,
            cmd: "GET_PLAY_HISTORY_SINCE",
            extra: [
                "requestId": requestId,
                "afterSessionId": afterSessionId,
                "limit": 20
            ]
        )
    }

    private func sendHistoryRequest(
        requestId: String,
        kind: HistoryRequestKind,
        cmd: String,
        extra: [String: Any]
    ) {
        pendingHistoryRequests[requestId] = kind
        switch kind {
        case .head, .since: isPlaybackHistorySyncing = true
        case .page: isLoadingMoreHistory = true
        case .stats: break
        }
        let sequence = nextCommandSeq()
        historyRequestSequences[requestId] = sequence
        guard appLifecycleState == "active", sendCommand(cmd: cmd, extra: extra, seq: sequence) else {
            failHistoryRequest(requestId, reason: "请求未发送，请确认 Sony 连接")
            return
        }
        let token = historyTransferToken
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.historyTransferToken == token else { return }
            self.failHistoryRequest(requestId, reason: "请求超时，请重试")
        }
        guard pendingHistoryRequests[requestId] != nil else { return }
        historyRequestTimeouts[requestId] = timeout
        let budget: TimeInterval
        if case .head = kind { budget = 4 } else { budget = 30 }
        DispatchQueue.main.asyncAfter(deadline: .now() + responseTimeout(default: budget), execute: timeout)
    }

    private func removeHistoryRequest(_ requestId: String) -> HistoryRequestKind? {
        historyRequestTimeouts.removeValue(forKey: requestId)?.cancel()
        historyPayloads.removeValue(forKey: requestId)
        if let sequence = historyRequestSequences.removeValue(forKey: requestId) {
            pendingCommandWrites.removeAll { $0.seq == sequence }
        }
        return pendingHistoryRequests.removeValue(forKey: requestId)
    }

    private func failHistoryRequest(_ requestId: String, reason: String) {
        guard let kind = removeHistoryRequest(requestId) else { return }
        playbackHistoryStatus = "同步失败：\(reason)"
        log("[HistorySync] failed requestId=\(requestId) reason=\(reason)")
        switch kind {
        case .head:
            requestPlaybackHistorySince(afterSessionId: lastSyncedHistorySessionId)
        case .since:
            discardHistoryPreview()
            commitHistoryBatch()
            isPlaybackHistorySyncing = false
            refreshStatsAfterHistorySync = false
        case .page:
            isLoadingMoreHistory = false
        case .stats:
            requestNextPlaybackStats()
        }
    }

    private func resetHistoryRequests(reason: String) {
        historyTransferToken = UUID()
        previewAfterLoad = false
        discardHistoryPreview()
        syncAfterHistoryLoad = false
        commitHistoryBatch()
        let hadRequests = !pendingHistoryRequests.isEmpty
        for requestId in Array(pendingHistoryRequests.keys) { _ = removeHistoryRequest(requestId) }
        historyPayloads.removeAll()
        pendingPlaybackStatsRanges.removeAll()
        isPlaybackHistorySyncing = false
        isLoadingMoreHistory = false
        refreshStatsAfterHistorySync = false
        if hadRequests { playbackHistoryStatus = "同步已取消，请重试" }
        log("[HistorySync] reset reason=\(reason)")
    }

    private func sendUserCommand(cmd: String, extra: [String: Any] = [:]) {
        playbackStateRefreshWorkItem?.cancel()
        playbackStateRefreshWorkItem = nil
        let seq = nextCommandSeq()
        let intentMonoMs = monotonicTimeMs()
        let handoff = realtimeHandoffCorrelation.registerCommand(
            sequence: Int64(seq),
            command: cmd,
            monoMs: intentMonoMs
        )
        RealtimeTraceStore.shared.record(
            stage: "commandIntent",
            monoMs: intentMonoMs,
            commandSeq: Int64(seq),
            commandType: cmd,
            result: "accepted",
            handoffId: handoff?.handoffId,
            triggerType: handoff?.triggerType.rawValue
        )
        ctrlLog("[CTRL-iOS] tap seq=\(seq) cmd=\(cmd) uiTimeMs=\(currentTimeMs())")
        sendCommand(cmd: cmd, extra: extra, seq: seq)
    }

    @discardableResult
    func sendCommand(cmd: String, extra: [String: Any] = [:]) -> Bool {
        return sendCommand(cmd: cmd, extra: extra, seq: nil)
    }

    @discardableResult
    private func sendCommand(cmd: String, extra: [String: Any] = [:], seq providedSeq: UInt64?) -> Bool {
        let seq = providedSeq ?? nextCommandSeq()
        let startMs = currentTimeMs()
        var payload = extra
        payload["cmd"] = cmd
        // Capability payloads sit close to the common 182-byte ATT limit.
        // Their wall-clock field was never consumed by Sony, so omit it to
        // leave room for additive capability flags without fragmenting writes.
        if cmd != "CLIENT_CAPABILITIES" && cmd != "GET_FULL_LYRICS" {
            payload["time"] = startMs
        }
        payload["seq"] = seq

        #if DEBUG
        if let sender = commandSenderForTesting { return sender(cmd, payload) }
        #endif

        let connected = sonyPeripheral?.state == .connected
        let characteristicReady = sonyCommandCharacteristic != nil
        ctrlLog(
            "[CTRL-iOS] send start seq=\(seq) cmd=\(cmd) timeMs=\(startMs) " +
                "connected=\(connected) characteristicReady=\(characteristicReady) " +
                "connectionStatus=\(connectionStatus) centralState=\(centralManager.state.rawValue) " +
                "peripheralId=\(sonyPeripheral?.identifier.uuidString ?? "nil") " +
                "health=\(connectionHealthState)"
        )

        if isControlCommand(cmd),
           !isConnectionHealthyOrSuspect {
            ctrlLog(
                "[CTRL-iOS] write skipped seq=\(seq) cmd=\(cmd) " +
                    "reason=unhealthy health=\(connectionHealthState)"
            )
            log("[Command] send failed \(cmd): unhealthy \(connectionHealthState)")
            return false
        }

        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else {
            ctrlLog("[CTRL-iOS] write skipped seq=\(seq) cmd=\(cmd) reason=encode_failed")
            log("[Command] encode failed \(cmd)")
            return false
        }

        guard let sonyPeripheral,
              sonyPeripheral.state == .connected,
              sonyCommandCharacteristic != nil else {
            let reason = isReconnectInProgress ? "reconnecting" : "not_connected"
            ctrlLog("[CTRL-iOS] write skipped seq=\(seq) cmd=\(cmd) reason=\(reason)")
            log("[Command] send failed \(cmd): \(reason)")
            if connected, sonyCommandCharacteristic == nil {
                performHardReconnect(reason: "command characteristic nil while connected", manual: false)
            }
            return false
        }

        enqueueCommandWrite(
            PendingCommandWrite(
                seq: seq,
                cmd: cmd,
                data: data,
                payloadText: text,
                enqueuedAtMs: startMs,
                enqueuedMonoMs: monotonicTimeMs(),
                isControl: isControlCommand(cmd),
                volumeValue: nil,
                volumeReason: nil,
                artworkID: cmd == "ALBUM_ART_REQUEST" ? extra["id"] as? String : nil,
                artworkQuality: cmd == "ALBUM_ART_REQUEST" ? extra["quality"] as? String : nil
            )
        )
        return true
    }

    private func enqueueCommandWrite(_ request: PendingCommandWrite) {
        let protectedSequences = Set(
            [foregroundValidationCommandSeq, healthProbeCommandSeq].compactMap { $0 }
        )
        let pendingBeforeCoalescing = pendingCommandWrites.count
        pendingCommandWrites.removeAll { existing in
            CommandWriteQueuePolicy.shouldDropPending(
                existingCommand: existing.cmd,
                existingIsProtected: protectedSequences.contains(existing.seq),
                incomingCommand: request.cmd,
                incomingIsControl: request.isControl
            )
        }
        let supersededCount = pendingBeforeCoalescing - pendingCommandWrites.count
        if supersededCount > 0 {
            ctrlLog(
                "[CTRL-iOS] superseded playback refresh count=\(supersededCount) " +
                    "incomingSeq=\(request.seq) incomingCmd=\(request.cmd)"
            )
            RealtimeTraceStore.shared.record(
                stage: "commandRefreshSuperseded",
                commandSeq: Int64(request.seq),
                commandType: request.cmd,
                processingMs: Int64(supersededCount),
                result: "dropped",
                reason: "control_or_newer_refresh"
            )
        }
        if foregroundValidationPending,
           foregroundValidationCommandSeq == request.seq {
            pendingCommandWrites.insert(request, at: 0)
        } else if request.isControl,
           let firstBackgroundIndex = pendingCommandWrites.firstIndex(where: { !$0.isControl }) {
            pendingCommandWrites.insert(request, at: firstBackgroundIndex)
        } else {
            pendingCommandWrites.append(request)
        }
        let handoff = realtimeHandoffCorrelation.commandContext(sequence: Int64(request.seq))
        RealtimeTraceStore.shared.record(
            stage: "commandEnqueued",
            commandSeq: Int64(request.seq),
            commandType: request.cmd,
            queueWaitMs: 0,
            result: "queued",
            handoffId: handoff?.handoffId,
            triggerType: handoff?.triggerType.rawValue
        )
        if !commandWriteInflight.isEmpty {
            ctrlLog(
                "[CTRL-iOS] write queued seq=\(request.seq) cmd=\(request.cmd) " +
                    "pending=\(pendingCommandWrites.count)"
            )
        }
        flushCommandWriteQueue()
    }

    private func flushCommandWriteQueue() {
        let artworkID = albumArtReceiver.currentAlbumArtID
        pendingCommandWrites.removeAll {
            $0.cmd == "ALBUM_ART_REQUEST" && $0.artworkID != artworkID
        }
        // A BLE wake-up may fetch the current preview for the Island. HQ,
        // history, diagnostics and periodic synchronization wait for foreground.
        guard commandWriteInflight.isEmpty,
              let requestIndex = pendingCommandWrites.firstIndex(where: {
                  CommandWriteQueuePolicy.canRun(
                      appIsActive: appLifecycleState == "active",
                      isControl: $0.isControl,
                      command: $0.cmd,
                      artworkID: $0.artworkID,
                      artworkQuality: $0.artworkQuality,
                      currentArtworkID: artworkID
                  )
              }),
              let sonyPeripheral,
              sonyPeripheral.state == .connected,
              let sonyCommandCharacteristic else {
            return
        }

        let request = pendingCommandWrites.remove(at: requestIndex)
        let writeBeginMs = currentTimeMs()
        let writeBeginMonoMs = monotonicTimeMs()
        commandWriteInflight.append(
            CommandWriteInfo(
                seq: request.seq,
                cmd: request.cmd,
                writeCalledAtMs: writeBeginMs,
                writeCalledMonoMs: writeBeginMonoMs
            )
        )
        let handoff = realtimeHandoffCorrelation.commandContext(sequence: Int64(request.seq))
        RealtimeTraceStore.shared.record(
            stage: "commandWriteStart",
            monoMs: writeBeginMonoMs,
            commandSeq: Int64(request.seq),
            commandType: request.cmd,
            queueWaitMs: max(writeBeginMonoMs - request.enqueuedMonoMs, 0),
            result: "started",
            handoffId: handoff?.handoffId,
            triggerType: handoff?.triggerType.rawValue
        )
        if request.cmd == "SET_VOLUME", let value = request.volumeValue {
            volumeInteraction.started(seq: request.seq, value: value, nowMs: writeBeginMonoMs)
            if request.volumeReason == "final" { refreshVolume(after: 0.3) }
        }
        ctrlLog(
            "[CTRL-iOS] write begin seq=\(request.seq) cmd=\(request.cmd) " +
                "timeMs=\(writeBeginMs) queuedMs=\(writeBeginMs - request.enqueuedAtMs)"
        )
        sonyPeripheral.writeValue(
            request.data,
            for: sonyCommandCharacteristic,
            type: .withResponse
        )
        ctrlLog(
            "[CTRL-iOS] write called seq=\(request.seq) cmd=\(request.cmd) " +
                "timeMs=\(currentTimeMs())"
        )
        if request.cmd == "SET_VOLUME" {
            log(
                "[VOL-iOS] send SET_VOLUME value=\(request.volumeValue ?? -1) " +
                    "reason=\(request.volumeReason ?? "unknown")"
            )
        } else {
            log("[Command] send \(request.cmd)")
        }
        log("[BLE] write requested \(request.payloadText)")
        scheduleCommandWriteTimeout(seq: request.seq, cmd: request.cmd)
        if healthProbeCommandSeq == request.seq {
            startHealthProbeResponseTimeout(seq: request.seq, command: request.cmd)
        }
        if foregroundValidationPending,
           foregroundValidationCommandSeq == request.seq {
            startForegroundValidationTimeout(seq: request.seq)
        }
    }

    private func scheduleCommandWriteTimeout(seq: UInt64, cmd: String) {
        commandWriteTimeoutWorkItem?.cancel()
        guard appLifecycleState == "active" else {
            commandWriteTimeoutWorkItem = nil
            ctrlLog(
                "[CTRL-iOS] write timeout suspended seq=\(seq) cmd=\(cmd) " +
                    "appState=\(appLifecycleState)"
            )
            return
        }
        let expectedLifecycleGeneration = lifecycleGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.appLifecycleState == "active",
                  self.lifecycleGeneration == expectedLifecycleGeneration,
                  self.commandWriteInflight.first?.seq == seq else {
                return
            }
            self.commandWriteTimeoutWorkItem = nil
            self.ctrlLog(
                "[CTRL-iOS] write timeout seq=\(seq) cmd=\(cmd) " +
                    "timeoutMs=\(COMMAND_WRITE_CALLBACK_TIMEOUT_MS) " +
                    "pending=\(self.pendingCommandWrites.count)"
            )
            RealtimeTraceStore.shared.record(
                stage: "commandWriteTimeout",
                commandSeq: Int64(seq),
                commandType: cmd,
                processingMs: COMMAND_WRITE_CALLBACK_TIMEOUT_MS,
                result: "timeout",
                reason: "callback_timeout"
            )
            self.handleCommandWriteCallbackTimeout(seq: seq, cmd: cmd)
        }
        commandWriteTimeoutWorkItem = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Double(COMMAND_WRITE_CALLBACK_TIMEOUT_MS) / 1_000.0,
            execute: item
        )
    }

    private func handleCommandWriteCallbackTimeout(seq: UInt64, cmd: String) {
        let now = Date()
        let recentNotifyAgeMs = lastStatusNotifyAt.map {
            Int64(now.timeIntervalSince($0) * 1_000)
        } ?? Int64.max
        let transportReady = sonyPeripheral?.state == .connected &&
            sonyCommandCharacteristic != nil
        let recentLinkThresholdMs = isPlaying
            ? CONNECTION_HEALTH_PLAYING_SUSPECT_MS
            : CONNECTION_HEALTH_PAUSED_SUSPECT_MS
        let linkRecentlyActive = transportReady &&
            recentNotifyAgeMs <= recentLinkThresholdMs
        let nextTimeoutCount = consecutiveCommandWriteTimeouts + 1
        let action = CommandWriteTimeoutPolicy.action(
            appIsActive: appLifecycleState == "active",
            transportReady: transportReady,
            linkRecentlyActive: linkRecentlyActive,
            timeoutCountAfterIncrement: nextTimeoutCount,
            reconnectThreshold: COMMAND_WRITE_TIMEOUTS_BEFORE_RECONNECT
        )
        switch action {
        case .suspendUntilForeground:
            ctrlLog(
                "[CTRL-iOS] write timeout ignored during lifecycle suspension " +
                    "seq=\(seq) cmd=\(cmd) appState=\(appLifecycleState)"
            )
        case .extendWithoutAdvancingQueue:
            consecutiveCommandWriteTimeouts = nextTimeoutCount
            // Never pop the in-flight request here. CoreBluetooth can deliver
            // its callback late; advancing the queue would then attribute that
            // callback to a different command.
            setConnectionHealth(
                .suspect,
                reason: "write callback delayed recentNotifyAgeMs=\(recentNotifyAgeMs)"
            )
            ctrlLog(
                "[CTRL-iOS] write timeout extended seq=\(seq) cmd=\(cmd) " +
                    "count=\(consecutiveCommandWriteTimeouts) " +
                    "recentNotify=\(recentNotifyAgeMs <= COMMAND_WRITE_RECENT_NOTIFY_GRACE_MS)"
            )
            scheduleCommandWriteTimeout(seq: seq, cmd: cmd)
        case .reconnectPreservingPresentation:
            consecutiveCommandWriteTimeouts = nextTimeoutCount
            ctrlLog(
                "[CTRL-iOS] write path recovery keeps connected presentation " +
                    "seq=\(seq) cmd=\(cmd) recentNotifyAgeMs=\(recentNotifyAgeMs)"
            )
            performHardReconnect(
                reason: "command write callback timeout x\(nextTimeoutCount) cmd=\(cmd) seq=\(seq)",
                manual: false,
                preserveConnectedPresentation: true
            )
        case .reconnect:
            consecutiveCommandWriteTimeouts = nextTimeoutCount
            performHardReconnect(
                reason: "command write callback timeout x\(nextTimeoutCount) cmd=\(cmd) seq=\(seq)",
                manual: false
            )
        }
    }

    func seek(to position: Int64) {
        sendUserCommand(cmd: "SEEK_TO", extra: ["position": max(position, 0)])
    }

    func seekToLyricLine(_ timeMs: Int64) {
        let targetPosition = timeMs.clamped(to: 0...max(durationMs, 0))
        playhead = Playhead(targetPosition)
        basePlaybackPositionMs = targetPosition
        playbackAnchorElapsedMs = progressTimeMs()
        log("[iOS][Seek] lyric line position=\(targetPosition)")
        updateLiveActivity(force: true, reason: "seek")
        seek(to: targetPosition)
        refreshPlaybackState(after: 0.5)
    }

    func requestFullLyricsOptionalFieldsIfNeeded(displayMode: LyricDisplayMode) {
        demandedLyricDisplay = displayMode
        let trackID = currentTrackID
        for mode in LyricSecondaryMode.allCases where !mode.isVisible(in: displayMode) {
            // Keep a started transfer fenced until its End. Drop only unsent
            // languages and delayed automatic retries when the user hides them.
            guard activeLyricSecondaryRequest?.mode != mode else { continue }
            pendingLyricSecondaryModes.removeAll { $0 == mode }
            scheduledSecondaryRetries.removeValue(forKey: mode)
            let key = lyricSecondaryKey(trackID: trackID, mode: mode)
            requestedLyricSecondaryKeys.remove(key)
            lyricSecondaryRetryCounts.removeValue(forKey: key)
            switch secondaryState(mode) {
            case .queued, .waitingForDocument, .retrying, .loading:
                setLyricSecondaryState(.idle, mode: mode)
            default: break
            }
        }
        fulfillSecondaryDemand()
    }

    private func secondaryState(_ mode: LyricSecondaryMode) -> LyricSecondaryLoadState {
        mode == .translation ? translationLyricsState : romanizationLyricsState
    }

    private var hasAuthoritativeDocument: Bool {
        !currentTrackID.isEmpty && fullLyricsTrackId == currentTrackID &&
            isFullLyricsCurrent && !fullLyrics.isEmpty && completedFullLyricsTrackIDs.contains(currentTrackID)
    }

    private func fulfillSecondaryDemand() {
        for mode in LyricSecondaryMode.allCases where mode.isVisible(in: demandedLyricDisplay) {
            guard hasAuthoritativeDocument else {
                if secondaryState(mode) == .idle { setLyricSecondaryState(.waitingForDocument, mode: mode) }
                continue
            }
            enqueueLyricSecondaryIfNeeded(mode: mode, trackID: currentTrackID)
        }
        requestNextLyricSecondaryIfPossible()
    }

    func retryLyricSecondary(_ mode: LyricSecondaryMode, attempt: UUID) {
        guard hasAuthoritativeDocument, mode.isVisible(in: demandedLyricDisplay),
              case .failed(_, let active) = secondaryState(mode), active == attempt else { return }
        let key = lyricSecondaryKey(trackID: currentTrackID, mode: mode)
        // An explicit tap retries this one failed attempt. Automatic mode
        // changes still respect the failure cooldown.
        lyricSecondaryFailureCooldownUntilMs.removeValue(forKey: key)
        enqueueLyricSecondaryIfNeeded(mode: mode, trackID: currentTrackID)
        requestNextLyricSecondaryIfPossible()
    }

    private func enqueueLyricSecondaryIfNeeded(mode: LyricSecondaryMode, trackID: String) {
        let key = lyricSecondaryKey(trackID: trackID, mode: mode)
        let nowMs = currentTimeMs()
        if let cooldownUntil = lyricSecondaryFailureCooldownUntilMs[key],
           cooldownUntil > nowMs {
            log(
                "[Lyrics-iOS] secondary cooldown mode=\(mode.rawValue) " +
                    "remainingMs=\(cooldownUntil - nowMs)"
            )
            return
        }
        lyricSecondaryFailureCooldownUntilMs.removeValue(forKey: key)
        guard !completedLyricSecondaryKeys.contains(key),
              !requestedLyricSecondaryKeys.contains(key),
              !pendingLyricSecondaryModes.contains(mode),
              lyricSecondaryTransfer?.mode != mode else {
            return
        }
        requestedLyricSecondaryKeys.insert(key)
        pendingLyricSecondaryModes.append(mode)
        setLyricSecondaryState(.queued, mode: mode)
        log("[Lyrics-iOS] secondary queued mode=\(mode.rawValue) trackId=\(trackID)")
    }

    private func requestNextLyricSecondaryIfPossible() {
        guard activeLyricSecondaryRequest == nil else { return }
        guard lyricSecondaryTransfer == nil else { return }
        guard !pendingLyricSecondaryModes.isEmpty else { return }
        let trackID = currentTrackID
        guard hasAuthoritativeDocument else { return }
        if isInStartupLoadWindow() {
            let delay = startupLoadRemainingDelay()
            guard lyricSecondaryDeferredRequestWorkItem == nil else { return }
            log("[StartupLoad] defer request=GET_LYRIC_SECONDARY reason=first connection warmup delayMs=\(Int(delay * 1_000))")
            let item = DispatchWorkItem { [weak self] in
                self?.lyricSecondaryDeferredRequestWorkItem = nil
                self?.requestNextLyricSecondaryIfPossible()
            }
            lyricSecondaryDeferredRequestWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
            return
        }
        let mode = pendingLyricSecondaryModes.removeFirst()
        let key = lyricSecondaryKey(trackID: trackID, mode: mode)
        let request = LyricSecondaryRequest(
            trackId: trackID,
            mode: mode,
            token: UUID(),
            connectionAttemptId: connectionAttemptId,
            retryCount: lyricSecondaryRetryCounts[key] ?? 0
        )
        secondaryDeadline = SecondaryProgressDeadline(started: monotonicTimeMs())
        activeLyricSecondaryRequest = request
        setLyricSecondaryState(request.retryCount == 0 ? .loading : .retrying, mode: mode)
        log("[Lyrics-iOS] secondary request mode=\(mode.rawValue) trackId=\(trackID)")
        let sent = sendCommand(
            cmd: "GET_LYRIC_SECONDARY",
            extra: ["trackId": trackID, "mode": mode.rawValue]
        )
        guard activeLyricSecondaryRequest?.token == request.token else { return }
        guard sent else {
            handleLyricSecondaryFailure(trackID: trackID, mode: mode, reason: "send rejected",
                                        explicitlyUnavailable: false)
            return
        }
        scheduleLyricSecondaryStartTimeout(for: request)
        scheduleLyricSecondaryTotalTimeout(for: request)
    }

    private func lyricSecondaryKey(trackID: String, mode: LyricSecondaryMode) -> String {
        "\(trackID)|\(mode.rawValue)"
    }

    private func setLyricSecondaryState(
        _ state: LyricSecondaryLoadState,
        mode: LyricSecondaryMode
    ) {
        switch mode {
        case .translation:
            guard translationLyricsState != state else { return }
            translationLyricsState = state
        case .romanization:
            guard romanizationLyricsState != state else { return }
            romanizationLyricsState = state
        }
    }

    private func scheduleLyricSecondaryStartTimeout(for request: LyricSecondaryRequest) {
        lyricSecondaryStartTimeoutWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.activeLyricSecondaryRequest?.token == request.token,
                  self.lyricSecondaryTransfer == nil else { return }
            self.handleLyricSecondaryFailure(
                trackID: request.trackId,
                mode: request.mode,
                reason: "start timeout",
                explicitlyUnavailable: false
            )
        }
        lyricSecondaryStartTimeoutWorkItem = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .milliseconds(Int(LYRIC_SECONDARY_START_TIMEOUT_MS)),
            execute: item
        )
    }

    private func scheduleLyricSecondaryIdleTimeout(for request: LyricSecondaryRequest) {
        guard lyricSecondaryIdleTimeoutWorkItem == nil else { return }
        #if DEBUG
        secondaryIdleSchedulesForTesting += 1
        #endif
        let delay = secondaryDeadline.remaining(at: monotonicTimeMs())
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.activeLyricSecondaryRequest?.token == request.token,
                  self.lyricSecondaryTransfer?.requestToken == request.token else { return }
            self.lyricSecondaryIdleTimeoutWorkItem = nil
            // Genuine progress only moves the deadline. Re-arm once at the
            // previous deadline instead of creating one work item per part.
            if self.secondaryDeadline.valid(at: self.monotonicTimeMs()) {
                self.scheduleLyricSecondaryIdleTimeout(for: request)
                return
            }
            self.handleLyricSecondaryFailure(trackID: request.trackId, mode: request.mode,
                                            reason: "chunk idle timeout", explicitlyUnavailable: false)
        }
        lyricSecondaryIdleTimeoutWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(delay)), execute: item)
    }

    private func scheduleLyricSecondaryTotalTimeout(for request: LyricSecondaryRequest) {
        lyricSecondaryTotalTimeoutWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.activeLyricSecondaryRequest?.token == request.token else { return }
            self.handleLyricSecondaryFailure(
                trackID: request.trackId,
                mode: request.mode,
                reason: "total timeout",
                explicitlyUnavailable: false
            )
        }
        lyricSecondaryTotalTimeoutWorkItem = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .milliseconds(Int(LYRIC_SECONDARY_TOTAL_TIMEOUT_MS)),
            execute: item
        )
    }

    private func cancelLyricSecondaryTimeouts() {
        lyricSecondaryStartTimeoutWorkItem?.cancel()
        lyricSecondaryStartTimeoutWorkItem = nil
        lyricSecondaryIdleTimeoutWorkItem?.cancel()
        lyricSecondaryIdleTimeoutWorkItem = nil
        lyricSecondaryTotalTimeoutWorkItem?.cancel()
        lyricSecondaryTotalTimeoutWorkItem = nil
    }

    private func handleLyricSecondaryFailure(
        trackID: String,
        mode: LyricSecondaryMode,
        reason: String,
        explicitlyUnavailable: Bool,
        retryable: Bool = true
    ) {
        guard trackID == currentTrackID else { return }
        let key = lyricSecondaryKey(trackID: trackID, mode: mode)
        let retryCount = activeLyricSecondaryRequest?.retryCount ??
            lyricSecondaryRetryCounts[key] ?? 0
        let action = LyricSecondaryRetryPolicy.action(
            explicitlyUnavailable: explicitlyUnavailable,
            retryCount: retryCount,
            maximumRetries: retryable ? LYRIC_SECONDARY_MAX_RETRIES : 0
        )
        cancelLyricSecondaryTimeouts()
        activeLyricSecondaryRequest = nil
        lyricSecondaryTransfer = nil

        if !explicitlyUnavailable && !mode.isVisible(in: demandedLyricDisplay) {
            requestedLyricSecondaryKeys.remove(key)
            lyricSecondaryRetryCounts.removeValue(forKey: key)
            setLyricSecondaryState(.idle, mode: mode)
            requestNextLyricSecondaryIfPossible()
            return
        }
        switch action {
        case .retry:
            let nextRetry = retryCount + 1
            lyricSecondaryRetryCounts[key] = nextRetry
            let retryToken = UUID()
            scheduledSecondaryRetries[mode] = retryToken
            setLyricSecondaryState(.retrying, mode: mode)
            log("[Lyrics-iOS] secondary retry mode=\(mode.rawValue) attempt=\(nextRetry) reason=\(reason)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, self.currentTrackID == trackID,
                      self.scheduledSecondaryRetries[mode] == retryToken,
                      mode.isVisible(in: self.demandedLyricDisplay) else { return }
                self.scheduledSecondaryRetries.removeValue(forKey: mode)
                self.pendingLyricSecondaryModes.append(mode)
                self.requestNextLyricSecondaryIfPossible()
            }
            requestNextLyricSecondaryIfPossible()
            return
        case .markUnavailable:
            // A definitive response supersedes provisional text for this mode.
            if fullLyrics.contains(where: { mode == .translation ? $0.translation != nil : $0.romanization != nil }) {
                mergeLyricSecondary([:], mode: mode, trackID: trackID)
                saveFullLyricsCacheIfCurrent(reason: "secondary unavailable")
                scheduleLastNowPlayingSnapshotSave(reason: "secondary unavailable", force: true)
            }
            requestedLyricSecondaryKeys.remove(key)
            completedLyricSecondaryKeys.insert(key)
            lyricSecondaryRetryCounts.removeValue(forKey: key)
            setLyricSecondaryState(.unavailable, mode: mode)
        case .markFailed:
            requestedLyricSecondaryKeys.remove(key)
            lyricSecondaryRetryCounts.removeValue(forKey: key)
            lyricSecondaryFailureCooldownUntilMs[key] =
                currentTimeMs() + LYRIC_SECONDARY_FAILURE_COOLDOWN_MS
            setLyricSecondaryState(.failed(reason: reason), mode: mode)
        }
        log(
            "[Lyrics-iOS] secondary finished mode=\(mode.rawValue) " +
                "state=\(action) reason=\(reason)"
        )
        requestNextLyricSecondaryIfPossible()
    }

    func beginSeeking() {
        guard durationMs > 0 else { return }
        var next = playhead
        next.seeking = true
        next.seek = displayPositionMs
        playhead = next
    }

    func updateSeekPosition(_ value: Double) {
        guard isSeeking, value.isFinite else { return }
        let maximum = max(durationMs, 0)
        let target = max(0, value.rounded())
        playhead.seek = target >= Double(maximum) ? maximum : Int64(target)
    }

    func cancelSeeking() {
        guard isSeeking else { return }
        var next = playhead
        next.seeking = false
        next.seek = next.display
        playhead = next
        updateInterpolatedProgress()
    }

    func finishSeeking() {
        guard isSeeking else { return }
        let targetPosition = seekPositionMs.clamped(
            to: 0...max(durationMs, 0)
        )
        playhead = Playhead(targetPosition)
        basePlaybackPositionMs = targetPosition
        playbackAnchorElapsedMs = progressTimeMs()
        resetCurrentWordFence()
        log("[iOS][Seek] user set position=\(targetPosition)")
        updateLiveActivity(force: true, reason: "seek")
        seek(to: targetPosition)
        refreshPlaybackState(after: 0.5)
    }

    func beginVolumeSeeking() {
        guard volumeMax > 0, !isVolumeSeeking else { return }
        volumeInteraction.begin()
        log("[VOL-iOS] drag begin value=\(volumeSeekValue)")
    }

    func updateVolumeSeekValue(_ value: Double) {
        guard volumeInteraction.drag(value, nowMs: monotonicTimeMs()) else { return }
        volumeSettleWorkItem?.cancel()
        volumeRefreshWorkItem?.cancel()
        flushPendingVolumeIfPossible()
    }

    func cancelVolumeSeeking() {
        guard isVolumeSeeking else { return }
        volumeInteraction.cancel()
        if volumeInteraction.pending == nil {
            volumeThrottleWorkItem?.cancel()
            volumeThrottleWorkItem = nil
        }
    }

    func finishVolumeSeeking() {
        guard isVolumeSeeking else { return }
        let now = monotonicTimeMs()
        volumeInteraction.finish(nowMs: now)
        log("[VOL-iOS] drag end value=\(volumeSeekValue)")
        flushPendingVolumeIfPossible()
        guard let deadline = volumeInteraction.holdUntilMs else { return }
        volumeSettleWorkItem?.cancel()
        let epoch = connectionTransportEpoch
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.connectionTransportEpoch == epoch,
                  self.volumeInteraction.holdUntilMs == deadline else { return }
            self.volumeSettleWorkItem = nil
            self.volumeInteraction.expireHold(nowMs: self.monotonicTimeMs())
        }
        volumeSettleWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(max(0, deadline - now))), execute: item)
    }

    private func receiveVolume(_ object: [String: Any]) {
        let hadHold = volumeInteraction.holdUntilMs != nil
        volumeInteraction.receive(current: Self.intValue(object["current"]),
                                  maximum: Self.intValue(object["max"]), nowMs: monotonicTimeMs())
        if hadHold && volumeInteraction.holdUntilMs == nil {
            volumeSettleWorkItem?.cancel()
            volumeSettleWorkItem = nil
            volumeRefreshWorkItem?.cancel()
            volumeRefreshWorkItem = nil
        }
        if volumeInteraction.pending == nil {
            volumeThrottleWorkItem?.cancel()
            volumeThrottleWorkItem = nil
        }
        log("[Status] volumeState current=\(volumeCurrent) max=\(volumeMax)")
    }

    private func sendSetVolumeNow(_ request: VolumeInteraction.Request) {
        let value = request.value
        let seq = nextCommandSeq()
        let startMs = currentTimeMs()
        let payload: [String: Any] = [
            "cmd": "SET_VOLUME",
            "volume": value,
            "time": startMs,
            "seq": seq
        ]

        #if DEBUG
        if let sender = commandSenderForTesting {
            volumeInteraction.started(seq: seq, value: value, nowMs: monotonicTimeMs())
            let success = sender("SET_VOLUME", payload)
            volumeInteraction.completed(seq: seq, success: success)
            if request.final { refreshVolume(after: 0.3) }
            return
        }
        #endif
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else {
            log("[VOL-iOS] dropped reason=encode failed value=\(value)")
            return
        }
        guard isConnectionHealthyOrSuspect else {
            log("[VOL-iOS] dropped reason=unhealthy health=\(connectionHealthState) value=\(value)")
            return
        }
        guard let sonyPeripheral,
              sonyPeripheral.state == .connected else {
            log("[VOL-iOS] dropped reason=\(isReconnectInProgress ? "reconnecting" : "not connected") value=\(value)")
            return
        }
        guard sonyCommandCharacteristic != nil else {
            log("[VOL-iOS] dropped reason=\(isReconnectInProgress ? "reconnecting" : "characteristic not ready") value=\(value)")
            return
        }

        enqueueCommandWrite(
            PendingCommandWrite(
                seq: seq,
                cmd: "SET_VOLUME",
                data: data,
                payloadText: text,
                enqueuedAtMs: startMs,
                enqueuedMonoMs: monotonicTimeMs(),
                isControl: true,
                volumeValue: value,
                volumeReason: request.final ? "final" : "drag"
            )
        )
    }

    private func resetVolumeInteraction() {
        volumeInteraction = VolumeInteraction()
        volumeThrottleWorkItem?.cancel()
        volumeThrottleWorkItem = nil
        volumeRefreshWorkItem?.cancel()
        volumeRefreshWorkItem = nil
        volumeSettleWorkItem?.cancel()
        volumeSettleWorkItem = nil
    }

    private func flushPendingVolumeIfPossible() {
        guard volumeInteraction.pending != nil else { return }
        volumeThrottleWorkItem?.cancel()
        volumeThrottleWorkItem = nil
        let busy = !commandWriteInflight.isEmpty || !pendingCommandWrites.isEmpty
        switch volumeInteraction.next(nowMs: monotonicTimeMs(), busy: busy) {
        case .none:
            return
        case .wait(let remaining):
            let epoch = connectionTransportEpoch
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.connectionTransportEpoch == epoch else { return }
                self.flushPendingVolumeIfPossible()
            }
            volumeThrottleWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(remaining)), execute: item)
        case .send(let request):
            sendSetVolumeNow(request)
        }
    }

    private func handleVolumeWriteCompletion(seq: UInt64, error: Error?, costMs: Int64) {
        volumeInteraction.completed(seq: seq, success: error == nil)
        let errorText = error?.localizedDescription ?? "nil"
        log("[VOL-iOS] didWrite seq=\(seq) costMs=\(costMs) error=\(errorText)")
        flushPendingVolumeIfPossible()
    }

    private func beginSonyScan(
        reason: String,
        isAutoReconnect: Bool,
        force: Bool
    ) {
        shouldScanWhenPoweredOn = false
        log("[BLE-iOS] stop previous scan")
        centralManager.stopScan()
        if force {
            connectTimeoutWorkItem?.cancel()
            connectTimeoutWorkItem = nil
            isConnectingToSony = false
            updateAutoReconnectDebugFields()
        }
        if reason.hasPrefix("foreground") {
            reconnectStartedAtMs = currentTimeMs()
        }
        if sonyPeripheral?.state == .disconnected {
            sonyPeripheral = nil
        }

        if !force,
           let sonyPeripheral,
           sonyPeripheral.state == .connected,
           sonyCommandCharacteristic != nil,
           sonyStatusCharacteristic != nil,
           isConnectionHealthyOrSuspect {
            log("[BLE-Reconnect] scan skipped reason=already usable health=\(connectionHealthState)")
            setAutoReconnectState(.connected)
            syncAfterReconnect(reason: "already connected")
            return
        }
        if !force, isConnectingToSony {
            log("[BLE-Reconnect] scan skipped reason=connect in flight")
            return
        }

        if force,
           let sonyPeripheral,
           sonyPeripheral.state != .disconnected {
            log(
                "[BLE-iOS] cancel previous peripheral " +
                    "id=\(sonyPeripheral.identifier) state=\(sonyPeripheral.state.rawValue)"
            )
            centralManager.cancelPeripheralConnection(sonyPeripheral)
        }

        sonyPeripheral = force ? nil : sonyPeripheral
        sonyCommandCharacteristic = nil
        sonyStatusCharacteristic = nil
        firstConnectionReadyAtMs = 0
        albumArtReceiver.resetForReconnect(reason: force ? "hard reconnect" : "reconnect")
        resetRemoteLogTransfer()
        resetMediaFieldDumpTransfer()
        resetTrackInfoTransfer()
        resetFullLyricsTransfer()
        invalidateLyricsIdentity()
        isRemoteLogTransferInProgress = false
        isMediaFieldDumpReceiving = false
        mediaFieldDumpProgressText = ""
        scanTimeoutWorkItem?.cancel()
        currentScanIsAutoReconnect = isAutoReconnect
        scanStartedAtMs = currentTimeMs()
        setAutoReconnectState(.scanning)
        updateAutoReconnectDebugFields()
        centralManager.scanForPeripherals(
            withServices: [BLEUUIDs.service],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        setStatus("正在搜索 Sony")
        log("[BLE] scan started")
        log(
            "[BLE-Reconnect] scan start services=\(BLEUUIDs.service.uuidString) " +
                "reason=\(reason) attempt=\(connectionAttemptId.uuidString)"
        )
        log("[BLE-iOS] start scan services=\(BLEUUIDs.service.uuidString)")

        let timeoutWorkItem = DispatchWorkItem { [weak self] in
            guard let self,
                  self.sonyPeripheral == nil || self.sonyPeripheral?.state == .disconnected else { return }
            self.centralManager.stopScan()
            self.autoReconnectLastScanCostMs = self.currentTimeMs() - self.scanStartedAtMs
            self.setStatus(self.autoReconnectEnabled ? "未找到，稍后重试" : "未连接")
            self.setAutoReconnectState(.failed)
            self.updateAutoReconnectDebugFields()
            self.log("[BLE] scan timeout: SonyPlayerAgent not found")
            self.log("[BLE-Reconnect] scan timeout attempt=\(self.autoReconnectAttempt)")
            self.log("[BLE-iOS] scan timeout status reset")
            if isAutoReconnect {
                self.scheduleReconnect(reason: "scan timeout", immediate: false)
            }
        }
        scanTimeoutWorkItem = timeoutWorkItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeoutWorkItem)
    }

    private func refreshPlaybackState(after delay: TimeInterval) {
        playbackStateRefreshWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.playbackStateRefreshWorkItem = nil
            self.sendGetPlaybackState()
        }
        playbackStateRefreshWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func refreshVolume(after delay: TimeInterval) {
        volumeRefreshWorkItem?.cancel()
        let epoch = connectionTransportEpoch
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.connectionTransportEpoch == epoch else { return }
            self.volumeRefreshWorkItem = nil
            self.sendGetVolume()
        }
        volumeRefreshWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func configurePeripheralService() {
        peripheralManager.stopAdvertising()
        peripheralManager.removeAllServices()
        subscribedCentrals.removeAll()

        let command = CBMutableCharacteristic(
            type: BLEUUIDs.command,
            properties: [.notify, .read],
            value: nil,
            permissions: [.readable]
        )
        let status = CBMutableCharacteristic(
            type: BLEUUIDs.status,
            properties: [.write, .writeWithoutResponse],
            value: nil,
            permissions: [.writeable]
        )
        let service = CBMutableService(type: BLEUUIDs.service, primary: true)
        service.characteristics = [command, status]

        commandCharacteristic = command
        statusCharacteristic = status
        peripheralManager.add(service)
        setStatus("Adding GATT service")
        log("[BLE-B] adding service and characteristics")
    }

    private func startAdvertisingIfReady() {
        guard shouldStartAdvertising,
              peripheralManager.state == .poweredOn,
              commandCharacteristic != nil,
              statusCharacteristic != nil else {
            return
        }

        peripheralManager.startAdvertising([
            CBAdvertisementDataLocalNameKey: BLEUUIDs.iosControllerName,
            CBAdvertisementDataServiceUUIDsKey: [BLEUUIDs.service]
        ])
        setStatus("Starting advertising")
        log("[BLE-B] advertising name=\(BLEUUIDs.iosControllerName)")
    }

    private func log(_ message: String) {
        AppLogStore.shared.append(message)
        #if DEBUG
        if message.hasPrefix("[TrackMatrixV31]") ||
            message.hasPrefix("[LyricTrace-iOS]") ||
            message.hasPrefix("[BLE-Reconnect]") ||
            message.hasPrefix("[BLE-Health]") ||
            message.hasPrefix("[Reconnect]") ||
            message.hasPrefix("[BLE-iOS]") ||
            message.hasPrefix("[SmokeTest]") ||
            message.hasPrefix("[AppMode]") {
            AppLogStore.shared.appendTimeline(message)
        }
        #endif
        let timestamp = Date()
        uiLogQueue.async { [weak self] in
            guard let self, self.isUILogStreamingEnabled else { return }
            self.pendingUILogLines.append(
                "[\(Self.logTimestampFormatter.string(from: timestamp))] \(message)"
            )
            guard !self.isUILogFlushScheduled else { return }
            self.isUILogFlushScheduled = true
            self.uiLogQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                let batch = self.pendingUILogLines
                self.pendingUILogLines.removeAll(keepingCapacity: true)
                self.isUILogFlushScheduled = false
                guard !batch.isEmpty else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.logs.append(contentsOf: batch)
                    if self.logs.count > 300 {
                        self.logs.removeFirst(self.logs.count - 300)
                    }
                }
            }
        }
    }

    private func ctrlLog(_ message: String) {
        log(message)
        print(message)
    }

    private func nextCommandSeq() -> UInt64 {
        commandSeq += 1
        return commandSeq
    }

    private func currentTimeMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1_000)
    }

    private func monotonicTimeMs() -> Int64 {
        Int64((ProcessInfo.processInfo.systemUptime * 1_000).rounded())
    }

    private func progressTimeMs() -> Int64 {
        Int64((progressUptime() * 1_000).rounded())
    }

    private func resetClockSync(reason: String) {
        clockSyncBootstrapWorkItems.forEach { $0.cancel() }
        clockSyncBootstrapWorkItems.removeAll()
        clockSyncRefreshWorkItem?.cancel()
        clockSyncRefreshWorkItem = nil
        deferredClockSyncProbeBatch = nil
        clockSyncProbes.removeAll()
        clockSynchronizer.reset()
        sonyUnixMinusElapsedMs = nil
        sonyClockOffsetMs = nil
        lyricAutomaticCompensationMs = 0
        lyricClockBestRoundTripMs = 0
        lyricClockOffsetJitterMs = 0
        lyricClockSampleCount = 0
        lyricClockSyncConfident = false
        lastStaleRemoteAnchorLogAtMs = 0
        log("[ClockSync] reset reason=\(reason) monoMs=\(monotonicTimeMs())")
    }

    private func pauseClockSyncScheduling(reason: String) {
        clockSyncBootstrapWorkItems.forEach { $0.cancel() }
        clockSyncBootstrapWorkItems.removeAll()
        clockSyncRefreshWorkItem?.cancel()
        clockSyncRefreshWorkItem = nil
        deferredClockSyncProbeBatch = nil
        clockSyncProbes.removeAll()
        log("[ClockSync] scheduling paused reason=\(reason)")
    }

    private func scheduleClockSyncBootstrap(reason: String) {
        guard appLifecycleState == "active", serverSupportsClockSyncV1 else { return }
        scheduleClockSyncProbes(
            count: CLOCK_SYNC_BOOTSTRAP_SAMPLE_COUNT,
            reason: reason
        )
        scheduleClockSyncRefresh()
    }

    private func scheduleClockSyncProbes(count: Int, reason: String) {
        guard appLifecycleState == "active", count > 0 else { return }
        if deferClockSyncProbesIfMediaBusy(count: count, reason: reason) {
            return
        }
        clockSyncBootstrapWorkItems.forEach { $0.cancel() }
        clockSyncBootstrapWorkItems.removeAll()
        for index in 0..<count {
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.appLifecycleState == "active" else { return }
                let remainingCount = count - index
                if self.deferClockSyncProbesIfMediaBusy(
                    count: remainingCount,
                    reason: reason
                ) {
                    return
                }
                self.sendClockSyncProbe(reason: reason, sample: index + 1, total: count)
            }
            clockSyncBootstrapWorkItems.append(item)
            DispatchQueue.main.asyncAfter(
                deadline: .now() +
                    Double(Int64(index) * CLOCK_SYNC_SAMPLE_SPACING_MS) / 1_000.0,
                execute: item
            )
        }
    }

    private func scheduleClockSyncRefresh() {
        clockSyncRefreshWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.appLifecycleState == "active",
                  self.serverSupportsClockSyncV1 else { return }
            self.scheduleClockSyncProbes(
                count: CLOCK_SYNC_REFRESH_SAMPLE_COUNT,
                reason: "periodic"
            )
            self.scheduleClockSyncRefresh()
        }
        clockSyncRefreshWorkItem = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Double(CLOCK_SYNC_REFRESH_INTERVAL_MS) / 1_000.0,
            execute: item
        )
    }

    @discardableResult
    private func deferClockSyncProbesIfMediaBusy(count: Int, reason: String) -> Bool {
        let transfer = albumArtReceiver.transferSnapshot()
        guard ClockSyncProbeMediaPolicy.shouldDefer(
            isFullLyricsReceiving: isFullLyricsReceiving,
            artworkTransferState: transfer.state
        ) else {
            return false
        }

        clockSyncBootstrapWorkItems.forEach { $0.cancel() }
        clockSyncBootstrapWorkItems.removeAll()
        let boundedCount = min(max(count, 1), CLOCK_SYNC_BOOTSTRAP_SAMPLE_COUNT)
        let existing = deferredClockSyncProbeBatch
        if existing == nil || boundedCount > (existing?.count ?? 0) {
            deferredClockSyncProbeBatch = DeferredClockSyncProbeBatch(
                count: boundedCount,
                reason: reason
            )
        }
        let mediaReason: String
        if isFullLyricsReceiving {
            mediaReason = "full_lyrics"
        } else {
            let quality = transfer.quality.lowercased()
            mediaReason = quality.isEmpty || quality == "-"
                ? "artwork"
                : "artwork_\(quality)"
        }
        if existing == nil {
            log(
                "[ClockSync] probes deferred reason=\(reason) " +
                    "media=\(mediaReason) count=\(boundedCount)"
            )
            RealtimeTraceStore.shared.record(
                stage: "clockSyncProbeDeferred",
                payloadType: "clockSync",
                processingMs: Int64(boundedCount),
                result: "deferred",
                reason: mediaReason
            )
        }
        return true
    }

    private func resumeDeferredClockSyncProbesIfPossible() {
        guard let deferred = deferredClockSyncProbeBatch,
              appLifecycleState == "active",
              serverSupportsClockSyncV1,
              sonyCharacteristicsReady else {
            return
        }
        let transfer = albumArtReceiver.transferSnapshot()
        guard !ClockSyncProbeMediaPolicy.shouldDefer(
            isFullLyricsReceiving: isFullLyricsReceiving,
            artworkTransferState: transfer.state
        ) else {
            return
        }

        deferredClockSyncProbeBatch = nil
        log(
            "[ClockSync] probes resumed reason=\(deferred.reason) " +
                "count=\(deferred.count)"
        )
        RealtimeTraceStore.shared.record(
            stage: "clockSyncProbeResumed",
            payloadType: "clockSync",
            processingMs: Int64(deferred.count),
            result: "resumed",
            reason: "media_idle"
        )
        scheduleClockSyncProbes(count: deferred.count, reason: deferred.reason)
    }

    private func sendClockSyncProbe(reason: String, sample: Int, total: Int) {
        guard appLifecycleState == "active",
              serverSupportsClockSyncV1,
              sonyCharacteristicsReady else { return }
        let sequence = nextCommandSeq()
        let sentAtElapsedMs = monotonicTimeMs()
        let probe = ClockSyncProbe(
            sequence: sequence,
            clientSendElapsedMs: sentAtElapsedMs,
            clientSendDate: Date()
        )
        clockSyncProbes[String(sequence)] = probe
        log(
            "[ClockSync] probe sent seq=\(sequence) reason=\(reason) " +
                "sample=\(sample)/\(total)"
        )
        sendCommand(
            cmd: "PING",
            extra: [
                "clockSyncV1": true,
                "clientSendElapsedMs": sentAtElapsedMs
            ],
            seq: sequence
        )
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Double(CLOCK_SYNC_PROBE_TTL_MS) / 1_000.0
        ) { [weak self] in
            guard let self,
                  self.clockSyncProbes[String(sequence)]?.sequence == sequence else {
                return
            }
            self.clockSyncProbes.removeValue(forKey: String(sequence))
            self.log("[ClockSync] probe expired seq=\(sequence)")
        }
    }

    @discardableResult
    private func handleClockSyncPong(_ object: [String: Any]) -> Bool {
        let sequence = Self.int64Value(object["seq"])
        guard sequence > 0,
              let probe = clockSyncProbes.removeValue(forKey: String(sequence)) else {
            return false
        }
        let receivedAtElapsedMs = monotonicTimeMs()
        let receivedAt = Date()
        let echoedClientElapsedMs = Self.int64Value(object["clientSendElapsedMs"])
        let serverReceiveElapsedMs = Self.int64Value(object["serverReceiveElapsedMs"])
        let serverSendElapsedMs = Self.int64Value(object["serverSendElapsedMs"])
        let sonyTimeMs = Self.int64Value(object["time"])
        if sonyTimeMs > 0 {
            let midpointMs = Int64(
                (probe.clientSendDate.timeIntervalSince1970 +
                    receivedAt.timeIntervalSince1970) * 500
            )
            sonyClockOffsetMs = sonyTimeMs - midpointMs
        }
        guard echoedClientElapsedMs == probe.clientSendElapsedMs,
              serverReceiveElapsedMs > 0,
              serverSendElapsedMs >= serverReceiveElapsedMs else {
            log("[ClockSync] legacy pong seq=\(sequence) clockOffsetMs=\(sonyClockOffsetMs ?? 0)")
            return true
        }
        if sonyTimeMs > 0 {
            sonyUnixMinusElapsedMs = sonyTimeMs - serverSendElapsedMs
        }
        let snapshot = clockSynchronizer.record(
            clientSendElapsedMs: probe.clientSendElapsedMs,
            serverReceiveElapsedMs: serverReceiveElapsedMs,
            serverSendElapsedMs: serverSendElapsedMs,
            clientReceiveElapsedMs: receivedAtElapsedMs
        )
        if let snapshot {
            lyricClockBestRoundTripMs = snapshot.bestRoundTripMs
            lyricClockOffsetJitterMs = snapshot.offsetJitterMs
            lyricClockSampleCount = snapshot.sampleCount
            lyricClockSyncConfident = snapshot.isConfident
            log(
                "[ClockSync] pong seq=\(sequence) bestRttMs=\(snapshot.bestRoundTripMs) " +
                    "offsetMs=\(Int64(snapshot.localMinusServerMs.rounded())) " +
                    "jitterMs=\(snapshot.offsetJitterMs) samples=\(snapshot.sampleCount) " +
                    "confident=\(snapshot.isConfident) monoMs=\(receivedAtElapsedMs)"
            )
        }
        return true
    }

    private func isInStartupLoadWindow() -> Bool {
        guard firstConnectionReadyAtMs > 0 else { return false }
        return currentTimeMs() - firstConnectionReadyAtMs < 3_000
    }

    private var sonyCharacteristicsReady: Bool {
        sonyPeripheral?.state == .connected &&
            sonyCommandCharacteristic != nil &&
            sonyStatusCharacteristic != nil
    }

    private var isSonyHealthyForControls: Bool {
        sonyCharacteristicsReady &&
            connectionStatus == "已连接" &&
            isConnectionHealthyOrSuspect
    }

    private var isConnectionHealthyOrSuspect: Bool {
        connectionHealthState == ConnectionHealthState.healthy.rawValue ||
            connectionHealthState == ConnectionHealthState.suspect.rawValue
    }

    private func isControlCommand(_ cmd: String) -> Bool {
        switch cmd {
        case "PLAY_PAUSE", "NEXT", "PREVIOUS", "VOLUME_UP", "VOLUME_DOWN", "SEEK_TO", "SET_VOLUME":
            return true
        default:
            return false
        }
    }

    private func peripheralStateText(_ peripheral: CBPeripheral?) -> String {
        guard let peripheral else { return "nil" }
        switch peripheral.state {
        case .connected:
            return "connected"
        case .connecting:
            return "connecting"
        case .disconnected:
            return "disconnected"
        case .disconnecting:
            return "disconnecting"
        @unknown default:
            return "unknown"
        }
    }

    private func updateConnectionHealthDebugFields() {
        if let lastStatusNotifyAt {
            connectionHealthLastNotifyAgeMs = Int64(Date().timeIntervalSince(lastStatusNotifyAt) * 1_000)
        } else {
            connectionHealthLastNotifyAgeMs = -1
        }
        if let lastHealthProbeAt {
            connectionHealthLastProbeAtText = "\(Int64(Date().timeIntervalSince(lastHealthProbeAt) * 1_000))ms ago"
        } else {
            connectionHealthLastProbeAtText = "-"
        }
        connectionHealthProbeInFlight = healthProbeStartedAt != nil
        connectionHealthAttemptId = connectionAttemptId.uuidString
        connectionHealthPeripheralState = peripheralStateText(sonyPeripheral)
        connectionHealthCharacteristicReady = sonyCharacteristicsReady
    }

    private func setConnectionHealth(_ state: ConnectionHealthState, reason: String) {
        if connectionHealthState != state.rawValue {
            log("[BLE-Health] state=\(state.rawValue) reason=\(reason)")
            if state == .suspect {
                connectionHealthSuspectCount += 1
            } else if state == .stale {
                connectionHealthStaleCount += 1
            }
        }
        if connectionHealthState != state.rawValue { connectionHealthState = state.rawValue }
        updateConnectionHealthDebugFields()
        refreshLiveActivityControlStatus()
        refreshConnectionDisplayState(reason: "health \(state.rawValue) \(reason)")
    }

    private func refreshConnectionDisplayState(reason: String, explicitDisconnect: Bool = false) {
        let desired: ConnectionDisplayState
        if preservesConnectedPresentationDuringRecovery,
           connectionDisplayState == ConnectionDisplayState.connected.rawValue {
            desired = .connected
        } else if connectionHealthState == ConnectionHealthState.stale.rawValue || isReconnectInProgress {
            desired = .reconnecting
        } else if connectionStatus == "已连接",
                  connectionHealthState == ConnectionHealthState.healthy.rawValue ||
                    connectionHealthState == ConnectionHealthState.suspect.rawValue {
            desired = .connected
        } else if connectionStatus == "正在重新连接" ||
                    connectionStatus == "正在搜索 Sony" ||
                    connectionStatus == "正在连接 Sony" ||
                    connectionStatus == "正在恢复服务" ||
                    connectionStatus == "连接中" ||
                    connectionStatus == "扫描中" ||
                    connectionStatus == "未找到，稍后重试" {
            desired = .reconnecting
        } else {
            desired = .disconnected
        }
        setConnectionDisplayState(desired, reason: reason, explicitDisconnect: explicitDisconnect)
    }

    private func beginConnectedRecoveryPresentation(reason: String) {
        guard connectionDisplayState == ConnectionDisplayState.connected.rawValue else {
            return
        }
        preservesConnectedPresentationDuringRecovery = true
        connectionRecoveryPresentationWorkItem?.cancel()
        log("[BLE-UIState] silent transport recovery started reason=\(reason)")
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.preservesConnectedPresentationDuringRecovery else { return }
            self.preservesConnectedPresentationDuringRecovery = false
            self.connectionRecoveryPresentationWorkItem = nil
            self.log("[BLE-UIState] silent transport recovery grace expired")
            self.refreshConnectionDisplayState(reason: "transport recovery grace expired")
        }
        connectionRecoveryPresentationWorkItem = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() +
                Double(CONNECTION_RECOVERY_PRESENTATION_GRACE_MS) / 1_000.0,
            execute: item
        )
    }

    private func finishConnectedRecoveryPresentation(
        reason: String,
        refresh: Bool = true
    ) {
        connectionRecoveryPresentationWorkItem?.cancel()
        connectionRecoveryPresentationWorkItem = nil
        guard preservesConnectedPresentationDuringRecovery else { return }
        preservesConnectedPresentationDuringRecovery = false
        log("[BLE-UIState] silent transport recovery finished reason=\(reason)")
        if refresh {
            refreshConnectionDisplayState(reason: reason)
        }
    }

    private func setConnectionDisplayState(
        _ state: ConnectionDisplayState,
        reason: String,
        explicitDisconnect: Bool = false
    ) {
        connectionDisplayWorkItem?.cancel()
        connectionDisplayWorkItem = nil
        if connectionDisplayState == state.rawValue { return }

        if state == .disconnected, !explicitDisconnect {
            let delayMs: Int64
            if connectionDisplayState == ConnectionDisplayState.connected.rawValue {
                let heldMs = Int64(Date().timeIntervalSince(connectionDisplayStateChangedAt) * 1_000)
                delayMs = max(
                    CONNECTION_DISPLAY_DISCONNECTED_CONFIRM_MS,
                    CONNECTION_DISPLAY_CONNECTED_MIN_HOLD_MS - heldMs
                )
            } else {
                delayMs = CONNECTION_DISPLAY_DISCONNECTED_CONFIRM_MS
            }
            let item = DispatchWorkItem { [weak self] in
                self?.applyConnectionDisplayState(.disconnected, reason: reason)
            }
            connectionDisplayWorkItem = item
            DispatchQueue.main.asyncAfter(
                deadline: .now() + Double(max(delayMs, 0)) / 1_000.0,
                execute: item
            )
            return
        }

        applyConnectionDisplayState(state, reason: reason)
    }

    private func applyConnectionDisplayState(_ state: ConnectionDisplayState, reason: String) {
        if connectionDisplayState != state.rawValue {
            connectionDisplayState = state.rawValue
            connectionDisplayStateChangedAt = Date()
            if state == .connected, connectionHealthState == ConnectionHealthState.suspect.rawValue {
                log("[BLE-UIState] display connected reason=health suspect hidden")
            } else {
                log("[BLE-UIState] display \(state.rawValue) reason=\(reason)")
            }
            switch state {
            case .connected:
                updateLiveActivity(force: false, reason: "connectionState")
            case .reconnecting:
                updateLiveActivity(force: true, reason: "connectionState")
            case .disconnected:
                updateLiveActivityDisconnected()
            }
        }
    }

    private func stopHealthMonitoring(reason: String) {
        healthCheckWorkItem?.cancel()
        healthCheckWorkItem = nil
        healthProbeTimeoutWorkItem?.cancel()
        healthProbeTimeoutWorkItem = nil
        subscribeNotifyTimeoutWorkItem?.cancel()
        subscribeNotifyTimeoutWorkItem = nil
        healthProbeCommandSeq = nil
        healthProbeStartedAt = nil
        healthProbeFailureCount = 0
        connectionHealthProbeInFlight = false
        lastStatusNotifyAt = nil
        lastPlaybackStateAt = nil
        lastSuccessfulWriteAt = nil
        lastNotifySubscribedAt = nil
        connectionReadyAt = nil
        log("[BLE-Health] stopped reason=\(reason)")
        updateConnectionHealthDebugFields()
    }

    private func startHealthMonitoring(reason: String) {
        healthCheckWorkItem?.cancel()
        guard appLifecycleState == "active" else {
            healthCheckWorkItem = nil
            log("[BLE-Health] start deferred appState=\(appLifecycleState) reason=\(reason)")
            return
        }
        log("[BLE-Health] started reason=\(reason)")
        updateConnectionHealthDebugFields()
        scheduleHealthTick()
    }

    private func scheduleHealthTick() {
        healthCheckWorkItem?.cancel()
        guard appLifecycleState == "active" else {
            healthCheckWorkItem = nil
            return
        }
        let item = DispatchWorkItem { [weak self] in
            self?.runHealthTick()
        }
        healthCheckWorkItem = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Double(CONNECTION_HEALTH_TICK_MS) / 1_000.0,
            execute: item
        )
    }

    private func runHealthTick() {
        updateConnectionHealthDebugFields()
        guard appLifecycleState == "active" else {
            healthCheckWorkItem = nil
            log("[BLE-Health] tick suspended appState=\(appLifecycleState)")
            return
        }
        guard centralManager.state == .poweredOn else {
            handleUnavailableTransport(reason: "bluetooth not powered")
            return
        }
        guard sonyPeripheral?.state == .connected else {
            handleUnavailableTransport(reason: "peripheral not connected")
            return
        }
        guard sonyCommandCharacteristic != nil else {
            performHardReconnect(reason: "characteristic nil while connected", manual: false)
            return
        }
        guard sonyStatusCharacteristic != nil else {
            performHardReconnect(reason: "status characteristic nil while connected", manual: false)
            return
        }

        let now = Date()
        if let lastStatusNotifyAt {
            let ageMs = Int64(now.timeIntervalSince(lastStatusNotifyAt) * 1_000)
            connectionHealthLastNotifyAgeMs = ageMs
            let suspectThresholdMs = isPlaying
                ? CONNECTION_HEALTH_PLAYING_SUSPECT_MS
                : CONNECTION_HEALTH_PAUSED_SUSPECT_MS
            if ageMs > suspectThresholdMs {
                log("[BLE-Health] suspect no notify ageMs=\(ageMs)")
                setConnectionHealth(.suspect, reason: "notify suspect ageMs=\(ageMs)")
                sendHealthProbeIfNeeded(reason: "no notify ageMs=\(ageMs)")
            } else {
                setConnectionHealth(.healthy, reason: "recent notify ageMs=\(ageMs)")
            }
        } else if let lastNotifySubscribedAt {
            let subscribeAgeMs = Int64(now.timeIntervalSince(lastNotifySubscribedAt) * 1_000)
            if subscribeAgeMs > CONNECTION_SUBSCRIBE_NOTIFY_TIMEOUT_MS {
                performHardReconnect(reason: "notify subscribe no status timeout", manual: false)
                return
            }
            setConnectionHealth(.suspect, reason: "waiting first notify ageMs=\(subscribeAgeMs)")
        }
        scheduleHealthTick()
    }

    private func sendHealthProbeIfNeeded(reason: String) {
        guard appLifecycleState == "active" else {
            log("[BLE-Health] probe deferred appState=\(appLifecycleState) trigger=\(reason)")
            return
        }
        let now = Date()
        if healthProbeCommandSeq != nil {
            log("[BLE-Health] probe skipped reason=in flight trigger=\(reason)")
            return
        }
        if let lastHealthProbeAt,
           Date().timeIntervalSince(lastHealthProbeAt) * 1_000 < Double(CONNECTION_HEALTH_TICK_MS) {
            log("[BLE-Health] probe skipped reason=cooldown trigger=\(reason)")
            return
        }
        guard sonyCharacteristicsReady else {
            performHardReconnect(reason: "probe skipped not ready", manual: false)
            return
        }
        lastHealthProbeAt = now
        let seq = nextCommandSeq()
        healthProbeCommandSeq = seq
        updateConnectionHealthDebugFields()
        log("[BLE-Health] probe queued seq=\(seq) reason=\(reason)")
        sendCommand(cmd: serverSupportsPing ? "PING" : "GET_PLAYBACK_STATE", seq: seq)
    }

    private func startHealthProbeResponseTimeout(seq: UInt64, command: String) {
        guard healthProbeCommandSeq == seq,
              healthProbeStartedAt == nil,
              appLifecycleState == "active" else { return }
        let startedAt = Date()
        healthProbeStartedAt = startedAt
        healthPingClockProbeStartedAt = command == "PING" ? startedAt : nil
        log("[BLE-Health] probe sent seq=\(seq) cmd=\(command)")
        updateConnectionHealthDebugFields()
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.appLifecycleState == "active",
                  self.healthProbeCommandSeq == seq,
                  let healthProbeStartedAt = self.healthProbeStartedAt,
                  abs(healthProbeStartedAt.timeIntervalSince(startedAt)) < 0.001 else {
                return
            }
            let costMs = Int64(Date().timeIntervalSince(startedAt) * 1_000)
            self.log("[BLE-Health] probe timeout costMs=\(costMs)")
            self.healthProbeCommandSeq = nil
            self.healthProbeStartedAt = nil
            self.healthPingClockProbeStartedAt = nil
            self.healthProbeTimeoutWorkItem = nil
            self.healthProbeFailureCount += 1
            if self.healthProbeFailureCount >= 2 {
                self.setConnectionHealth(.stale, reason: "probe timeout x2")
                self.performHardReconnect(reason: "health probe timeout x2", manual: false)
            } else {
                self.setConnectionHealth(.suspect, reason: "probe timeout retry pending")
            }
        }
        healthProbeTimeoutWorkItem?.cancel()
        healthProbeTimeoutWorkItem = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Double(CONNECTION_HEALTH_PROBE_TIMEOUT_MS) / 1_000.0,
            execute: item
        )
    }

    private func markStatusNotifyReceived(type: String, now: Date = Date()) {
        let completesForegroundValidation = foregroundValidationPending &&
            appLifecycleState == "active"
        let highVolume = Self.isHighVolumeNotifyType(type)
        if !highVolume {
            log("[BLE-Health] notify received type=\(type)")
        }
        if let lastStatusNotifyAt {
            let gapMs = Int64(now.timeIntervalSince(lastStatusNotifyAt) * 1_000)
            if gapMs > connectionHealthMaxNotifyGapMs {
                connectionHealthMaxNotifyGapMs = gapMs
            }
        }
        lastStatusNotifyAt = now
        if type == "playbackState" {
            lastPlaybackStateAt = now
        }
        if let probeStartedAt = healthProbeStartedAt {
            let ageMs = Int64(now.timeIntervalSince(probeStartedAt) * 1_000)
            log("[BLE-Health] probe success ageMs=\(ageMs) type=\(type)")
            healthProbeCommandSeq = nil
            healthProbeStartedAt = nil
            healthProbeFailureCount = 0
            healthProbeTimeoutWorkItem?.cancel()
            healthProbeTimeoutWorkItem = nil
        }
        if lastNotifySubscribedAt != nil {
            subscribeNotifyTimeoutWorkItem?.cancel()
            subscribeNotifyTimeoutWorkItem = nil
        }
        if highVolume,
           connectionHealthState == ConnectionHealthState.healthy.rawValue {
            if completesForegroundValidation {
                completeForegroundLinkValidation(type: type)
            }
            return
        }
        setConnectionHealth(.healthy, reason: "notify type=\(type)")
        if completesForegroundValidation {
            completeForegroundLinkValidation(type: type)
        }
    }

    // Parse JSON once. Only materialize an additional UTF-8 string for
    // diagnostics which actually include the payload (also invalid JSON).
    static func statusLogText(_ data: Data, type: String?) -> String? {
        if let type, type == "albumArtChunk" || type == "trackInfoChunk" || isHighVolumeNotifyType(type) {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func isHighVolumeNotifyType(_ type: String) -> Bool {
        type == "albumArtBinaryChunk" ||
            type == "fullLyricsBinaryChunk" ||
            type == "fullLyricsChunk" ||
            type == "historyPayloadChunk" ||
            type == "lyricSecondaryPart" ||
            type == "mediaFieldDumpChunk" ||
            type == "logChunk" ||
            type == "currentWord" ||
            type == "link"
    }

    private func setAutoReconnectState(_ state: AutoReconnectState) {
        autoReconnectState = state.rawValue
        if state == .connected {
            finishConnectedRecoveryPresentation(
                reason: "transport recovery synchronized",
                refresh: false
            )
        }
        if state == .reconnectScheduled {
            if reconnectScheduledAt == nil {
                reconnectScheduledAt = Date()
            }
            scheduleReconnectStuckCheck()
        } else {
            reconnectStuckCheckWorkItem?.cancel()
            reconnectStuckCheckWorkItem = nil
            if state != .failed {
                reconnectScheduledAt = nil
                reconnectScheduledDelayMs = 0
            }
        }
        updateAutoReconnectDebugFields()
        refreshConnectionDisplayState(reason: "autoReconnectState \(state.rawValue)")
    }

    private func reconnectDelayMs(for attempt: Int) -> Int64 {
        switch attempt {
        case 0...1:
            return 500
        case 2:
            return 1_000
        case 3:
            return 2_000
        case 4:
            return 4_000
        default:
            return 8_000
        }
    }

    private func cancelPendingReconnect(reason: String) {
        if reconnectWorkItem != nil {
            log("[BLE-Reconnect] work item cancelled reason=\(reason)")
        }
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        reconnectStuckCheckWorkItem?.cancel()
        reconnectStuckCheckWorkItem = nil
        autoReconnectNextRetryAt = nil
        reconnectScheduledAt = nil
        reconnectScheduledDelayMs = 0
        updateAutoReconnectDebugFields()
        log("[BLE-Reconnect] pending schedule cleared reason=\(reason)")
    }

    private func scheduleReconnect(reason: String, immediate: Bool) {
        log("[BLE-Reconnect] schedule requested reason=\(reason) immediate=\(immediate)")
        guard autoReconnectEnabled else {
            log("[BLE-Reconnect] schedule skipped reason=disabled trigger=\(reason)")
            return
        }
        guard !systemAutoReconnectInProgress else {
            log("[BLE-Reconnect] schedule skipped reason=system auto reconnecting trigger=\(reason)")
            return
        }
        guard centralManager.state == .poweredOn else {
            setAutoReconnectState(.failed)
            log("[BLE-Reconnect] schedule skipped reason=bluetooth state=\(centralManager.state.rawValue)")
            return
        }
        guard sonyPeripheral?.state != .connected ||
            sonyCommandCharacteristic == nil ||
            !isConnectionHealthyOrSuspect else {
            setAutoReconnectState(.connected)
            log("[BLE-Reconnect] schedule skipped reason=already connected trigger=\(reason)")
            return
        }
        if reconnectWorkItem != nil {
            log("[BLE-Reconnect] schedule skipped reason=existing work item trigger=\(reason)")
            updateAutoReconnectDebugFields()
            return
        }
        if isActiveReconnectState {
            log("[BLE-Reconnect] schedule skipped reason=active reconnect state=\(autoReconnectState) trigger=\(reason)")
            return
        }
        if AutoReconnectState(rawValue: autoReconnectState) == .reconnectScheduled {
            log("[BLE-Reconnect] recover missing work item state=reconnectScheduled")
        }

        reconnectWorkItem?.cancel()
        autoReconnectAttempt += 1
        let delayMs = immediate ? 0 : reconnectDelayMs(for: autoReconnectAttempt)
        autoReconnectNextRetryAt = Date().addingTimeInterval(TimeInterval(delayMs) / 1_000)
        reconnectScheduledAt = Date()
        reconnectScheduledDelayMs = delayMs
        setAutoReconnectState(.reconnectScheduled)
        log("[BLE-Reconnect] scheduled attempt=\(autoReconnectAttempt) delayMs=\(delayMs) reason=\(reason)")

        let scheduledAttempt = autoReconnectAttempt
        var item: DispatchWorkItem!
        item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard !item.isCancelled else {
                self.log("[BLE-Reconnect] work item cancelled attempt=\(scheduledAttempt)")
                return
            }
            self.log("[BLE-Reconnect] work item fired attempt=\(scheduledAttempt)")
            self.startAutoReconnect(reason: reason)
        }
        reconnectWorkItem = item
        updateAutoReconnectDebugFields()
        DispatchQueue.main.asyncAfter(deadline: .now() + TimeInterval(delayMs) / 1_000, execute: item)
    }

    private func startAutoReconnect(reason: String) {
        guard autoReconnectEnabled else { return }
        reconnectWorkItem = nil
        autoReconnectNextRetryAt = nil
        reconnectScheduledAt = nil
        reconnectScheduledDelayMs = 0
        updateAutoReconnectDebugFields()
        reconnectStartedAtMs = currentTimeMs()
        autoReconnectCount += 1
        log("[BLE-Reconnect] start attempt=\(autoReconnectAttempt) reason=\(reason)")

        guard centralManager.state == .poweredOn else {
            setAutoReconnectState(.failed)
            log("[BLE-Reconnect] failed reason=bluetooth state=\(centralManager.state.rawValue)")
            return
        }
        guard sonyPeripheral?.state != .connected ||
            sonyCommandCharacteristic == nil ||
            !isConnectionHealthyOrSuspect else {
            setAutoReconnectState(.connected)
            syncAfterReconnect(reason: "auto already connected")
            return
        }
        if shouldUseScanFirstReconnect(reason: reason) {
            log("[BLE-Reconnect] foreground strategy=scanFirst")
            log("[BLE-Reconnect] start scan immediately")
            log("[BLE-Reconnect] retrieve also attempted=false")
            beginSonyScan(reason: "scan first \(reason)", isAutoReconnect: true, force: false)
            return
        }
        if connectLastSonyPeripheralIfAvailable() {
            return
        }
        beginSonyScan(reason: "auto fallback scan", isAutoReconnect: true, force: false)
    }

    private func shouldUseScanFirstReconnect(reason: String) -> Bool {
        reason == "central poweredOn" ||
            reason == "app foreground" ||
            reason.hasPrefix("enabled")
    }

    private func connectLastSonyPeripheralIfAvailable() -> Bool {
        let retrieveStartedAtMs = currentTimeMs()
        guard let identifierText = UserDefaults.standard.string(forKey: AUTO_RECONNECT_LAST_PERIPHERAL_KEY),
              let identifier = UUID(uuidString: identifierText) else {
            autoReconnectLastRetrieveCostMs = currentTimeMs() - retrieveStartedAtMs
            log("[BLE-Reconnect] retrieve last id=nil found=false")
            return false
        }
        let peripherals = centralManager.retrievePeripherals(withIdentifiers: [identifier])
        autoReconnectLastRetrieveCostMs = currentTimeMs() - retrieveStartedAtMs
        log("[BLE-Reconnect] retrieve last id=\(identifierText) found=\(!peripherals.isEmpty)")
        guard let peripheral = peripherals.first else {
            log("[BLE-Reconnect] fallback scan reason=retrieve empty")
            return false
        }
        currentConnectIsAutoReconnect = true
        log("[BLE-Reconnect] retrieve connect start id=\(peripheral.identifier.uuidString)")
        connectSonyPeripheral(peripheral, reason: "retrieved peripheral", isRetrieved: true)
        log("[BLE-Reconnect] connect retrieved peripheral")
        return true
    }

    private func connectSonyPeripheral(
        _ peripheral: CBPeripheral,
        reason: String,
        isRetrieved: Bool = false
    ) {
        guard !isConnectingToSony else {
            log("[BLE-Reconnect] connect skipped reason=connect in flight")
            return
        }
        isConnectingToSony = true
        updateAutoReconnectDebugFields()
        connectTimeoutWorkItem?.cancel()
        connectStartedAtMs = currentTimeMs()
        currentConnectIsRetrievedPeripheral = isRetrieved
        sonyPeripheral = peripheral
        connectedDeviceName = peripheral.name ?? connectedDeviceName
        peripheral.delegate = self
        setAutoReconnectState(.connecting)
        setStatus("正在连接 Sony")
        log(
            "[BLE-Reconnect] connect id=\(peripheral.identifier.uuidString) " +
                "reason=\(reason) attempt=\(connectionAttemptId.uuidString)"
        )
        systemAutoReconnectInProgress = false
        systemAutoReconnectStartedAt = nil
        let options: [String: Any] = autoReconnectEnabled
            ? [CBConnectPeripheralOptionEnableAutoReconnect: true]
            : [:]
        centralManager.connect(peripheral, options: options)
        let timeoutMs = isRetrieved ? FAST_RETRIEVE_CONNECT_TIMEOUT_MS : DEFAULT_CONNECT_TIMEOUT_MS
        let timeout = DispatchWorkItem { [weak self, weak peripheral] in
            guard let self,
                  let peripheral,
                  self.isConnectingToSony,
                  self.sonyPeripheral?.identifier == peripheral.identifier else { return }
            let costMs = self.currentTimeMs() - self.connectStartedAtMs
            self.autoReconnectLastConnectCostMs = costMs
            if isRetrieved {
                self.log("[BLE-Reconnect] retrieve connect fast timeout costMs=\(costMs)")
                self.log("[BLE-Reconnect] fallback scan reason=retrieve fast timeout")
            } else {
                self.log("[BLE-Reconnect] connect timeout id=\(peripheral.identifier.uuidString) costMs=\(costMs)")
            }
            self.isConnectingToSony = false
            self.updateAutoReconnectDebugFields()
            self.centralManager.cancelPeripheralConnection(peripheral)
            self.sonyPeripheral = nil
            self.setAutoReconnectState(.failed)
            self.beginSonyScan(
                reason: isRetrieved ? "retrieve fast timeout fallback" : "connect timeout fallback",
                isAutoReconnect: true,
                force: true
            )
        }
        connectTimeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + TimeInterval(timeoutMs) / 1_000, execute: timeout)
    }

    private func saveLastSonyPeripheral(_ peripheral: CBPeripheral) {
        let id = peripheral.identifier.uuidString
        UserDefaults.standard.set(id, forKey: AUTO_RECONNECT_LAST_PERIPHERAL_KEY)
        autoReconnectLastPeripheralId = id
        log("[BLE-Reconnect] saved last peripheral id=\(id)")
    }

    private func clearConnectionTransports(reason: String) {
        connectionTransportEpoch &+= 1
        invalidateProgressAnchor()
        capabilitiesServerSessionID = "-"
        lyricsConfirmedTrackID = ""
        lyricsConfirmedUptime = 0
        cancelFloatingLyricsPlaybackIntent()
        floatingPlaybackTargetPolicy.clear()
        syncFloatingPlaybackControlState()
        log("[BLE-Reconnect] clear characteristics reason=\(reason)")
        resetHistoryRequests(reason: reason)
        finishLyricDiagnosticRequest(error: lyricDiagnosticLoading ? "诊断暂不可用，请确认连接后重试" : nil)
        backgroundArtworkTask?.end()
        backgroundArtworkTask = nil
        resetClockSync(reason: reason)
        coreBluetoothRestoreTimeoutWorkItem?.cancel()
        coreBluetoothRestoreTimeoutWorkItem = nil
        sonyCommandCharacteristic = nil
        sonyStatusCharacteristic = nil
        firstConnectionReadyAtMs = 0
        commandWriteTimeoutWorkItem?.cancel()
        commandWriteTimeoutWorkItem = nil
        playbackStateRefreshWorkItem?.cancel()
        playbackStateRefreshWorkItem = nil
        consecutiveCommandWriteTimeouts = 0
        foregroundValidationTimeoutWorkItem?.cancel()
        foregroundValidationTimeoutWorkItem = nil
        foregroundInflightSettleWorkItem?.cancel()
        foregroundInflightSettleWorkItem = nil
        foregroundValidationPending = false
        foregroundValidationWaitingForInflight = false
        foregroundValidationCommandSeq = nil
        foregroundValidationStartedAt = nil
        coreBluetoothRestoreInProgress = false
        commandWriteInflight.removeAll()
        pendingCommandWrites.removeAll()
        realtimeHandoffCorrelation.reset()
        liveActivityControlInFlightSeq = nil
        liveActivityControlWriteStartedAtMs = 0
        // A disconnected seek remains a local edit. Only a new song, an
        // explicit finish, or an empty track may replace the user's thumb.
        resetVolumeInteraction()
        albumArtReceiver.resetForConnectionLoss(reason: reason)
        resetRemoteLogTransfer()
        resetMediaFieldDumpTransfer()
        resetTrackInfoTransfer()
        resetFullLyricsTransfer()
        invalidateLyricsIdentity()
        isRemoteLogTransferInProgress = false
        isMediaFieldDumpReceiving = false
        mediaFieldDumpProgressText = ""
        log("[BLE-Reconnect] cancel in-flight albumArt/secondary")
    }

    private func handleUnavailableTransport(reason: String) {
        // Also fence queued inbound work: cancellation alone cannot prevent a
        // pre-loss playback packet from creating a fresh display schedule.
        clearConnectionTransports(reason: reason)
        setConnectionHealth(.disconnected, reason: reason)
    }

    private func scheduleCoreBluetoothRestoreTimeout(for peripheral: CBPeripheral) {
        coreBluetoothRestoreTimeoutWorkItem?.cancel()
        let timeout = DispatchWorkItem { [weak self, weak peripheral] in
            guard let self,
                  let peripheral,
                  self.coreBluetoothRestoreInProgress,
                  self.sonyPeripheral?.identifier == peripheral.identifier,
                  self.sonyCommandCharacteristic == nil ||
                    self.sonyStatusCharacteristic == nil ||
                    self.lastNotifySubscribedAt == nil else {
                return
            }
            self.log("[BLE-Restore] timeout fallback scan")
            self.coreBluetoothRestoreInProgress = false
            self.clearConnectionTransports(reason: "CoreBluetooth restore timeout")
            self.setStatus("正在连接")
            self.setAutoReconnectState(.failed)
            self.beginSonyScan(
                reason: "restore timeout fallback",
                isAutoReconnect: true,
                force: true
            )
        }
        coreBluetoothRestoreTimeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Double(CORE_BLUETOOTH_RESTORE_TIMEOUT_MS) / 1_000,
            execute: timeout
        )
    }

    private func syncAfterReconnect(reason: String) {
        guard appLifecycleState == "active",
              sonyCharacteristicsReady,
              !foregroundValidationPending else {
            log(
                "[BLE-Reconnect] sync deferred reason=\(reason) " +
                    "appState=\(appLifecycleState) ready=\(sonyCharacteristicsReady) " +
                    "validating=\(foregroundValidationPending)"
            )
            return
        }
        let expectedAttemptId = connectionAttemptId
        let expectedLifecycleGeneration = lifecycleGeneration
        log("[BLE-Reconnect] sync playback state reason=\(reason)")
        sendGetPlaybackState()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self,
                  self.canRunDeferredConnectionSync(
                    attemptId: expectedAttemptId,
                    lifecycleGeneration: expectedLifecycleGeneration
                  ) else { return }
            self.log("[BLE-Reconnect] sync volume")
            self.sendGetVolume()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            guard let self,
                  self.canRunDeferredConnectionSync(
                    attemptId: expectedAttemptId,
                    lifecycleGeneration: expectedLifecycleGeneration
                  ) else { return }
            self.log("[BLE-Reconnect] defer full lyrics")
            self.requestFullLyricsIfNeeded(after: 0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self,
                  self.canRunDeferredConnectionSync(
                    attemptId: expectedAttemptId,
                    lifecycleGeneration: expectedLifecycleGeneration
                  ) else { return }
            self.log("[BLE-Reconnect] defer secondary")
        }
    }

    private func canRunDeferredConnectionSync(
        attemptId: UUID,
        lifecycleGeneration: UInt64
    ) -> Bool {
        appLifecycleState == "active" &&
            connectionAttemptId == attemptId &&
            self.lifecycleGeneration == lifecycleGeneration &&
            sonyCharacteristicsReady &&
            !foregroundValidationPending
    }

    private func startupLoadRemainingDelay() -> TimeInterval {
        guard firstConnectionReadyAtMs > 0 else { return 0 }
        let elapsedMs = currentTimeMs() - firstConnectionReadyAtMs
        return TimeInterval(max(0, 3_000 - elapsedMs)) / 1_000
    }

    private func startMainHeartbeatDiagnostics() {
        lastMainHeartbeatAtMs = currentTimeMs()
        scheduleMainHeartbeatDiagnostics()
    }

    private func scheduleMainHeartbeatDiagnostics() {
        mainHeartbeatWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let now = self.currentTimeMs()
            let gapMs = now - self.lastMainHeartbeatAtMs
            let currentAppState = self.appLifecycleState
            if gapMs > 2_000 {
                if currentAppState == "active", self.lastMainHeartbeatAppState == "active" {
                    self.ctrlLog("[CTRL-iOS] main stall detected gapMs=\(gapMs) appState=\(currentAppState) timeMs=\(now)")
                } else {
                    self.ctrlLog("[APP-LIFECYCLE] execution gap gapMs=\(gapMs) appState=\(currentAppState) previousAppState=\(self.lastMainHeartbeatAppState)")
                }
            }
            self.lastMainHeartbeatAtMs = now
            self.lastMainHeartbeatAppState = currentAppState
            self.scheduleMainHeartbeatDiagnostics()
        }
        mainHeartbeatWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    private func registerAppLifecycleDiagnostics() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
    }

    @objc private func appDidBecomeActive() {
        updateAppLifecycleState(.active, emitLog: true)
        backgroundArtworkTask?.end()
        backgroundArtworkTask = nil
        handleAppForegroundReconnectCheck()
    }

    @objc private func appWillResignActive() {
        updateAppLifecycleState(.inactive, emitLog: true)
        pauseConnectionWatchdogsForLifecycle(reason: "will resign active")
    }

    @objc private func appDidEnterBackground() {
        updateAppLifecycleState(.background, emitLog: true)
        if isPlaybackHistorySyncing || syncAfterHistoryLoad {
            resetHistoryRequests(reason: "background")
        }
        pauseConnectionWatchdogsForLifecycle(reason: "did enter background")
    }

    private func updateAppLifecycleState(
        _ state: UIApplication.State,
        emitLog: Bool
    ) {
        let value: String
        switch state {
        case .active:
            value = "active"
        case .inactive:
            value = "inactive"
        case .background:
            value = "background"
        @unknown default:
            value = "unknown"
        }
        if value != appLifecycleState {
            lifecycleGeneration &+= 1
        }
        if value == "background", appLifecycleState != "background" {
            backgroundEnteredAt = Date()
        }
        appLifecycleState = value
        updateProgressTimerState()
        if emitLog {
            ctrlLog("[APP-LIFECYCLE] \(value)")
        }
    }

    private func pauseConnectionWatchdogsForLifecycle(reason: String) {
        healthCheckWorkItem?.cancel()
        healthCheckWorkItem = nil
        healthProbeTimeoutWorkItem?.cancel()
        healthProbeTimeoutWorkItem = nil
        subscribeNotifyTimeoutWorkItem?.cancel()
        subscribeNotifyTimeoutWorkItem = nil
        commandWriteTimeoutWorkItem?.cancel()
        commandWriteTimeoutWorkItem = nil
        playbackStateRefreshWorkItem?.cancel()
        playbackStateRefreshWorkItem = nil
        foregroundValidationTimeoutWorkItem?.cancel()
        foregroundValidationTimeoutWorkItem = nil
        foregroundInflightSettleWorkItem?.cancel()
        foregroundInflightSettleWorkItem = nil
        foregroundValidationPending = false
        foregroundValidationWaitingForInflight = false
        foregroundValidationCommandSeq = nil
        foregroundValidationStartedAt = nil
        healthProbeCommandSeq = nil
        healthProbeStartedAt = nil
        healthPingClockProbeStartedAt = nil
        healthProbeFailureCount = 0
        consecutiveCommandWriteTimeouts = 0
        pauseClockSyncScheduling(reason: reason)
        updateConnectionHealthDebugFields()
        ctrlLog(
            "[APP-LIFECYCLE] BLE watchdogs paused reason=\(reason) " +
                "inflight=\(commandWriteInflight.count) pending=\(pendingCommandWrites.count)"
        )
    }

    private func handleAppForegroundReconnectCheck() {
        let connected = sonyPeripheral?.state == .connected
        let ready = connected && sonyCommandCharacteristic != nil && sonyStatusCharacteristic != nil
        let suspendedMs = backgroundEnteredAt.map {
            max(Int64(Date().timeIntervalSince($0) * 1_000), 0)
        } ?? 0
        backgroundEnteredAt = nil
        log(
            "[BLE-Reconnect] app foreground check connected=\(connected) " +
                "ready=\(ready) health=\(connectionHealthState) suspendedMs=\(suspendedMs)"
        )
        guard centralManager.state == .poweredOn else { return }
        if connected, coreBluetoothRestoreInProgress {
            log("[BLE-Reconnect] foreground restore skipped reason=CoreBluetooth restoration pending")
            return
        }
        if !connected {
            if systemAutoReconnectInProgress {
                let ageMs = systemAutoReconnectStartedAt.map {
                    Int64(Date().timeIntervalSince($0) * 1_000)
                } ?? 0
                if ageMs < DEFAULT_CONNECT_TIMEOUT_MS {
                    log(
                        "[BLE-Reconnect] foreground reconnect skipped " +
                            "reason=system auto reconnecting ageMs=\(ageMs)"
                    )
                    setStatus("正在连接 Sony")
                    setAutoReconnectState(.connecting)
                    return
                }
                log("[BLE-Reconnect] system auto reconnect expired ageMs=\(ageMs)")
                systemAutoReconnectInProgress = false
                systemAutoReconnectStartedAt = nil
                isConnectingToSony = false
                if let sonyPeripheral {
                    centralManager.cancelPeripheralConnection(sonyPeripheral)
                }
                self.sonyPeripheral = nil
            }
            if AutoReconnectState(rawValue: autoReconnectState) == .connecting,
               currentConnectIsRetrievedPeripheral,
               let sonyPeripheral {
                log("[BLE-Reconnect] foreground abandon retrieved connect")
                connectTimeoutWorkItem?.cancel()
                connectTimeoutWorkItem = nil
                isConnectingToSony = false
                centralManager.cancelPeripheralConnection(sonyPeripheral)
                self.sonyPeripheral = nil
                beginSonyScan(reason: "foreground abandon retrieve", isAutoReconnect: true, force: true)
                return
            }
            if AutoReconnectState(rawValue: autoReconnectState) == .scanning {
                log("[BLE-Reconnect] foreground strategy=restartActiveScan")
                beginSonyScan(reason: "foreground active scan", isAutoReconnect: true, force: true)
                return
            }
            log("[BLE-Reconnect] foreground reconnect reason=not connected")
            scheduleReconnect(reason: "app foreground", immediate: true)
        } else if !ready, let sonyPeripheral {
            if isReconnectInProgress {
                log("[BLE-Reconnect] foreground restore skipped reason=in progress state=\(autoReconnectState)")
                return
            }
            log("[BLE-Reconnect] foreground rediscover services reason=characteristic missing")
            setAutoReconnectState(.serviceDiscovering)
            sonyPeripheral.discoverServices([BLEUUIDs.service])
        } else {
            setConnectionHealth(.suspect, reason: "foreground validation pending")
            if commandWriteInflight.isEmpty {
                beginForegroundLinkValidation(reason: "foreground ready")
            } else {
                scheduleForegroundInflightSettle()
            }
        }
    }

    private func scheduleForegroundInflightSettle() {
        foregroundValidationWaitingForInflight = true
        foregroundInflightSettleWorkItem?.cancel()
        let expectedAttemptId = connectionAttemptId
        let expectedLifecycleGeneration = lifecycleGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.appLifecycleState == "active",
                  self.connectionAttemptId == expectedAttemptId,
                  self.lifecycleGeneration == expectedLifecycleGeneration,
                  self.foregroundValidationWaitingForInflight else { return }
            self.foregroundInflightSettleWorkItem = nil
            if self.commandWriteInflight.isEmpty {
                self.foregroundValidationWaitingForInflight = false
                self.beginForegroundLinkValidation(reason: "foreground inflight settled")
            } else {
                let command = self.commandWriteInflight.first?.cmd ?? "unknown"
                self.performHardReconnect(
                    reason: "foreground suspended write did not settle cmd=\(command)",
                    manual: false
                )
            }
        }
        foregroundInflightSettleWorkItem = item
        ctrlLog(
            "[BLE-Health] foreground waiting for suspended write " +
                "cmd=\(commandWriteInflight.first?.cmd ?? "unknown")"
        )
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Double(FOREGROUND_INFLIGHT_SETTLE_TIMEOUT_MS) / 1_000.0,
            execute: item
        )
    }

    private func beginForegroundLinkValidation(reason: String) {
        guard appLifecycleState == "active",
              sonyCharacteristicsReady,
              !foregroundValidationPending else { return }
        foregroundInflightSettleWorkItem?.cancel()
        foregroundInflightSettleWorkItem = nil
        foregroundValidationWaitingForInflight = false
        foregroundValidationPending = true
        foregroundValidationStartedAt = nil
        let seq = nextCommandSeq()
        foregroundValidationCommandSeq = seq
        let command = serverSupportsPing ? "PING" : "GET_PLAYBACK_STATE"
        ctrlLog(
            "[BLE-Health] foreground validation queued seq=\(seq) " +
                "cmd=\(command) reason=\(reason)"
        )
        sendCommand(cmd: command, seq: seq)
    }

    private func startForegroundValidationTimeout(seq: UInt64) {
        guard foregroundValidationPending,
              foregroundValidationCommandSeq == seq,
              foregroundValidationStartedAt == nil else { return }
        let startedAt = Date()
        foregroundValidationStartedAt = startedAt
        let expectedAttemptId = connectionAttemptId
        let expectedLifecycleGeneration = lifecycleGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.appLifecycleState == "active",
                  self.connectionAttemptId == expectedAttemptId,
                  self.lifecycleGeneration == expectedLifecycleGeneration,
                  self.foregroundValidationPending,
                  self.foregroundValidationCommandSeq == seq else { return }
            self.foregroundValidationTimeoutWorkItem = nil
            self.setConnectionHealth(.stale, reason: "foreground validation timeout")
            self.performHardReconnect(
                reason: "foreground link validation timeout seq=\(seq)",
                manual: false
            )
        }
        foregroundValidationTimeoutWorkItem?.cancel()
        foregroundValidationTimeoutWorkItem = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Double(FOREGROUND_LINK_VALIDATION_TIMEOUT_MS) / 1_000.0,
            execute: item
        )
    }

    private func completeForegroundLinkValidation(type: String) {
        guard foregroundValidationPending,
              appLifecycleState == "active" else { return }
        let costMs = foregroundValidationStartedAt.map {
            Int64(Date().timeIntervalSince($0) * 1_000)
        } ?? 0
        foregroundValidationTimeoutWorkItem?.cancel()
        foregroundValidationTimeoutWorkItem = nil
        foregroundValidationPending = false
        foregroundValidationCommandSeq = nil
        foregroundValidationStartedAt = nil
        ctrlLog(
            "[BLE-Health] foreground validation success type=\(type) costMs=\(costMs)"
        )
        startHealthMonitoring(reason: "foreground validated")
        syncAfterReconnect(reason: "foreground validated")
        scheduleClockSyncBootstrap(reason: "foreground validated")
    }

    func albumArtConsoleLog(_ message: String) {
        // AlbumArtReceiver already routes persistent diagnostics through
        // albumArtLog(_:); this hook is console-only to avoid duplicate disk I/O.
        print(message)
    }

    private var liveActivityBleReady: Bool {
        // Do not instantiate a lazy central just to report "not ready"
        // when there is no peripheral. Its first state callback is async.
        sonyPeripheral?.state == .connected &&
            sonyCommandCharacteristic != nil &&
            centralManager.state == .poweredOn &&
            connectionStatus == "已连接" &&
            isConnectionHealthyOrSuspect
    }

    private var isReconnectInProgress: Bool {
        reconnectWorkItem != nil || isActiveReconnectState
    }

    private var isActiveReconnectState: Bool {
        switch AutoReconnectState(rawValue: autoReconnectState) {
        case .scanning, .connecting, .serviceDiscovering, .subscribing, .syncing:
            return true
        default:
            return false
        }
    }

    private func updateAutoReconnectDebugFields() {
        autoReconnectWorkItemExists = reconnectWorkItem != nil
        if let reconnectScheduledAt {
            autoReconnectScheduledAgeMs = Int64(Date().timeIntervalSince(reconnectScheduledAt) * 1_000)
        } else {
            autoReconnectScheduledAgeMs = -1
        }
        autoReconnectScheduledDelayMs = reconnectScheduledDelayMs
        autoReconnectIsConnecting = isConnectingToSony
        autoReconnectIsScanning = AutoReconnectState(rawValue: autoReconnectState) == .scanning
    }

    private func scheduleReconnectStuckCheck() {
        reconnectStuckCheckWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.updateAutoReconnectDebugFields()
            guard AutoReconnectState(rawValue: self.autoReconnectState) == .reconnectScheduled,
                  self.reconnectWorkItem == nil else {
                return
            }
            let ageMs = self.reconnectScheduledAt.map {
                Int64(Date().timeIntervalSince($0) * 1_000)
            } ?? -1
            guard ageMs < 0 || ageMs > 2_000 else { return }
            self.log("[BLE-Reconnect] stuck scheduled detected no workItem ageMs=\(ageMs)")
            self.log("[BLE-Reconnect] recover stuck scheduled now")
            self.scheduleReconnect(reason: "recover stuck scheduled", immediate: true)
        }
        reconnectStuckCheckWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
    }

    private func recordLiveActivityControlResult(
        command: LiveActivityControlCommand,
        seq: UInt64,
        result: LiveActivityControlResult,
        startedAtMs: Int64,
        inFlight: Bool? = nil
    ) -> LiveActivityControlResult {
        liveActivityControlStatus.bridgeRegistered = LiveActivityCommandBridge.shared.isRegistered
        liveActivityControlStatus.bleReady = liveActivityBleReady
        liveActivityControlStatus.lastIntentSeq = seq
        liveActivityControlStatus.lastCommand = command
        liveActivityControlStatus.lastResult = result
        liveActivityControlStatus.lastCostMs = currentTimeMs() - startedAtMs
        if let inFlight {
            liveActivityControlStatus.inFlight = inFlight
        }
        if result != .sent {
            liveActivityControlStatus.droppedCount += 1
        }
        if result == .debounced {
            liveActivityControlStatus.debouncedCount += 1
        }
        return result
    }

    private func refreshLiveActivityControlStatus() {
        var next = liveActivityControlStatus
        next.bridgeRegistered = LiveActivityCommandBridge.shared.isRegistered
        next.bleReady = liveActivityBleReady
        next.inFlight = liveActivityControlInFlightSeq != nil
        if next != liveActivityControlStatus { liveActivityControlStatus = next }
    }

    private func liveActivityDebounceMs(for command: LiveActivityControlCommand) -> Int64 {
        switch command {
        case .playPause:
            return LIVE_ACTIVITY_PLAY_PAUSE_DEBOUNCE_MS
        case .previous, .next:
            return LIVE_ACTIVITY_TRACK_SKIP_DEBOUNCE_MS
        case .reconnect:
            return 2_000
        }
    }

    private func setMode(_ value: String) {
        DispatchQueue.main.async {
            self.mode = value
        }
    }

    private func setStatus(_ value: String) {
        DispatchQueue.main.async {
            self.connectionStatus = value
            self.refreshLiveActivityControlStatus()
            self.refreshConnectionDisplayState(reason: "status \(value)")
        }
    }
}

extension BLETestManager: LiveActivityBLECommandSending {
    func sendLiveActivityCommand(
        _ command: LiveActivityControlCommand,
        seq: UInt64,
        issuedAt: Date
    ) -> LiveActivityControlResult {
        let startedAtMs = currentTimeMs()
        let ageMs = Int64(Date().timeIntervalSince(issuedAt) * 1_000)
        ctrlLog(
            "[LA-CTRL] send check seq=\(seq) cmd=\(command.rawValue) " +
                "ageMs=\(ageMs)"
        )
        ctrlLog(
            "[LA-CTRL] connected=\(connectionStatus == "已连接") " +
                "centralState=\(centralManager.state.rawValue) health=\(connectionHealthState)"
        )
        ctrlLog(
            "[LA-CTRL] peripheralState=\(sonyPeripheral?.state.rawValue ?? -1) " +
                "characteristicReady=\(sonyCommandCharacteristic != nil)"
        )

        if command == .reconnect {
            guard centralManager.state == .poweredOn else {
                ctrlLog("[LA-CTRL] reconnect dropped seq=\(seq) reason=bluetoothUnavailable")
                return recordLiveActivityControlResult(
                    command: command,
                    seq: seq,
                    result: .bluetoothUnavailable,
                    startedAtMs: startedAtMs
                )
            }

            let nowMs = currentTimeMs()
            let debounceMs = liveActivityDebounceMs(for: command)
            let lastAcceptedAtMs = lastLiveActivityCommandAcceptedAtMs[command] ?? 0
            if nowMs - lastAcceptedAtMs < debounceMs {
                ctrlLog(
                    "[LA-CTRL] reconnect dropped seq=\(seq) " +
                        "reason=debounced debounceMs=\(debounceMs)"
                )
                return recordLiveActivityControlResult(
                    command: command,
                    seq: seq,
                    result: .debounced,
                    startedAtMs: startedAtMs
                )
            }

            lastLiveActivityCommandAcceptedAtMs[command] = nowMs
            ctrlLog("[LA-CTRL] reconnect requested seq=\(seq)")
            forceReconnect()
            return recordLiveActivityControlResult(
                command: command,
                seq: seq,
                result: .sent,
                startedAtMs: startedAtMs,
                inFlight: false
            )
        }

        guard ageMs <= LIVE_ACTIVITY_COMMAND_TTL_MS else {
            ctrlLog("[LA-CTRL] command dropped seq=\(seq) reason=expired")
            return recordLiveActivityControlResult(
                command: command,
                seq: seq,
                result: .expired,
                startedAtMs: startedAtMs
            )
        }
        guard centralManager.state == .poweredOn else {
            ctrlLog("[LA-CTRL] command dropped seq=\(seq) reason=bluetoothUnavailable")
            return recordLiveActivityControlResult(
                command: command,
                seq: seq,
                result: .bluetoothUnavailable,
                startedAtMs: startedAtMs
            )
        }
        guard connectionStatus == "已连接" else {
            let reason = isReconnectInProgress ? "reconnecting" : "disconnected"
            ctrlLog("[LA-CTRL] command dropped seq=\(seq) reason=\(reason)")
            return recordLiveActivityControlResult(
                command: command,
                seq: seq,
                result: .disconnected,
                startedAtMs: startedAtMs
            )
        }
        guard isConnectionHealthyOrSuspect else {
            ctrlLog(
                "[LA-CTRL] command dropped seq=\(seq) " +
                    "reason=unhealthy health=\(connectionHealthState)"
            )
            return recordLiveActivityControlResult(
                command: command,
                seq: seq,
                result: .disconnected,
                startedAtMs: startedAtMs
            )
        }
        guard sonyPeripheral?.state == .connected else {
            let reason = isReconnectInProgress ? "reconnecting" : "disconnected"
            ctrlLog("[LA-CTRL] command dropped seq=\(seq) reason=\(reason)")
            return recordLiveActivityControlResult(
                command: command,
                seq: seq,
                result: .disconnected,
                startedAtMs: startedAtMs
            )
        }
        guard sonyCommandCharacteristic != nil else {
            ctrlLog("[LA-CTRL] command dropped seq=\(seq) reason=characteristicNotReady")
            return recordLiveActivityControlResult(
                command: command,
                seq: seq,
                result: .characteristicNotReady,
                startedAtMs: startedAtMs
            )
        }

        let nowMs = currentTimeMs()
        let debounceMs = liveActivityDebounceMs(for: command)
        let lastAcceptedAtMs = lastLiveActivityCommandAcceptedAtMs[command] ?? 0
        if nowMs - lastAcceptedAtMs < debounceMs {
            ctrlLog(
                "[LA-CTRL] command dropped seq=\(seq) cmd=\(command.rawValue) " +
                    "reason=debounced debounceMs=\(debounceMs)"
            )
            return recordLiveActivityControlResult(
                command: command,
                seq: seq,
                result: .debounced,
                startedAtMs: startedAtMs
            )
        }
        if let inFlightSeq = liveActivityControlInFlightSeq {
            let inFlightAgeMs = nowMs - liveActivityControlWriteStartedAtMs
            if inFlightAgeMs < LIVE_ACTIVITY_WRITE_STALL_MS {
                ctrlLog(
                    "[LA-CTRL] command dropped seq=\(seq) reason=writeInFlight " +
                        "inFlightSeq=\(inFlightSeq)"
                )
                return recordLiveActivityControlResult(
                    command: command,
                    seq: seq,
                    result: .writeInFlight,
                    startedAtMs: startedAtMs,
                    inFlight: true
                )
            }
            ctrlLog(
                "[LA-CTRL] stale in-flight released seq=\(inFlightSeq) " +
                    "ageMs=\(inFlightAgeMs)"
            )
            liveActivityControlInFlightSeq = nil
            liveActivityControlWriteStartedAtMs = 0
        }

        lastLiveActivityCommandAcceptedAtMs[command] = nowMs
        liveActivityControlInFlightSeq = seq
        liveActivityControlWriteStartedAtMs = nowMs
        ctrlLog("[LA-CTRL] write requested seq=\(seq) cmd=\(command.rawValue)")
        let queued = sendCommand(
            cmd: command.rawValue,
            extra: ["source": "liveActivity"],
            seq: seq
        )
        if !queued {
            liveActivityControlInFlightSeq = nil
            liveActivityControlWriteStartedAtMs = 0
        }
        return recordLiveActivityControlResult(
            command: command,
            seq: seq,
            result: queued ? .sent : .failed,
            startedAtMs: startedAtMs,
            inFlight: queued
        )
    }
}

extension BLETestManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        log("[BLE] central state=\(central.state.rawValue)")
        switch central.state {
        case .poweredOn:
            bluetoothAvailability = .available
        case .poweredOff:
            bluetoothAvailability = .poweredOff
        case .unauthorized:
            bluetoothAvailability = .unauthorized
        case .unsupported:
            bluetoothAvailability = .unsupported
        case .resetting:
            bluetoothAvailability = .resetting
        case .unknown:
            bluetoothAvailability = .unknown
        @unknown default:
            bluetoothAvailability = .unknown
        }
        if central.state == .poweredOn, shouldScanWhenPoweredOn {
            beginSonyScan(reason: "poweredOn pending scan", isAutoReconnect: false, force: false)
        } else if central.state == .poweredOn, autoReconnectEnabled, sonyPeripheral?.state != .connected {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self,
                      self.centralManager.state == .poweredOn,
                      self.sonyPeripheral?.state != .connected else {
                    return
                }
                self.scheduleReconnect(reason: "central poweredOn", immediate: true)
            }
        } else if central.state != .poweredOn {
            stopHealthMonitoring(reason: "central not powered")
            handleUnavailableTransport(reason: "central state=\(central.state.rawValue)")
            setStatus("未连接")
            setAutoReconnectState(.failed)
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restoredPeripherals =
            dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        let lastIdentifier = UserDefaults.standard.string(
            forKey: AUTO_RECONNECT_LAST_PERIPHERAL_KEY
        )
        let candidate = restoredPeripherals.first {
            $0.identifier.uuidString == lastIdentifier
        } ?? restoredPeripherals.first {
            $0.state == .connected
        }

        guard let peripheral = candidate else {
            log("[BLE-Restore] no restorable Sony peripheral")
            return
        }

        coreBluetoothRestoreInProgress = true
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        scanTimeoutWorkItem?.cancel()
        scanTimeoutWorkItem = nil
        connectTimeoutWorkItem?.cancel()
        connectTimeoutWorkItem = nil
        central.stopScan()
        isConnectingToSony = false
        connectionAttemptId = UUID()
        connectionHealthAttemptId = connectionAttemptId.uuidString
        sonyPeripheral = peripheral
        peripheral.delegate = self
        connectedDeviceName = peripheral.name ?? "Sony"
        saveLastSonyPeripheral(peripheral)
        log(
            "[BLE-Restore] restored id=\(peripheral.identifier.uuidString) " +
                "state=\(peripheralStateText(peripheral))"
        )

        guard peripheral.state == .connected else {
            coreBluetoothRestoreInProgress = false
            connectSonyPeripheral(
                peripheral,
                reason: "CoreBluetooth restored peripheral",
                isRetrieved: true
            )
            return
        }

        setStatus("正在恢复服务")
        setConnectionHealth(.suspect, reason: "CoreBluetooth restoration pending")
        setAutoReconnectState(.serviceDiscovering)
        scheduleCoreBluetoothRestoreTimeout(for: peripheral)
        if let service = peripheral.services?.first(where: { $0.uuid == BLEUUIDs.service }) {
            let characteristics = service.characteristics ?? []
            sonyCommandCharacteristic = characteristics.first {
                $0.uuid == BLEUUIDs.command
            }
            sonyStatusCharacteristic = characteristics.first {
                $0.uuid == BLEUUIDs.status
            }
            if let status = sonyStatusCharacteristic,
               sonyCommandCharacteristic != nil {
                setAutoReconnectState(.subscribing)
                subscribeStartedAtMs = currentTimeMs()
                peripheral.setNotifyValue(true, for: status)
                if status.isNotifying {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self, weak peripheral] in
                        guard let self,
                              let peripheral,
                              self.lastNotifySubscribedAt == nil,
                              self.sonyPeripheral?.identifier == peripheral.identifier else {
                            return
                        }
                        self.log("[BLE-Restore] reuse restored notifying characteristic")
                        self.peripheral(
                            peripheral,
                            didUpdateNotificationStateFor: status,
                            error: nil
                        )
                    }
                }
                return
            }
            peripheral.discoverCharacteristics(
                [BLEUUIDs.command, BLEUUIDs.status],
                for: service
            )
        } else {
            peripheral.discoverServices([BLEUUIDs.service])
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
            ?? peripheral.name
            ?? "Unknown"
        log("[BLE] scan result name=\(name) rssi=\(RSSI)")
        log("[BLE-Reconnect] didDiscover name=\(name) id=\(peripheral.identifier.uuidString)")
        log("[BLE-iOS] didDiscover name=\(name) id=\(peripheral.identifier)")

        guard !isConnectingToSony else { return }
        guard sonyPeripheral == nil || sonyPeripheral?.state == .disconnected else {
            log("[BLE-Reconnect] ignore discover reason=active peripheral state=\(peripheralStateText(sonyPeripheral))")
            return
        }

        scanTimeoutWorkItem?.cancel()
        central.stopScan()
        autoReconnectLastScanCostMs = currentTimeMs() - scanStartedAtMs
        log("[BLE] connecting \(name) id=\(peripheral.identifier)")
        log("[BLE-iOS] connect peripheral=\(peripheral.identifier)")
        connectedDeviceName = name
        currentConnectIsAutoReconnect = currentScanIsAutoReconnect
        connectSonyPeripheral(
            peripheral,
            reason: currentScanIsAutoReconnect ? "auto scan" : "manual scan",
            isRetrieved: false
        )
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard sonyPeripheral?.identifier == peripheral.identifier else {
            log("[BLE-Reconnect] ignore stale didConnect id=\(peripheral.identifier.uuidString)")
            centralManager.cancelPeripheralConnection(peripheral)
            return
        }
        systemAutoReconnectInProgress = false
        systemAutoReconnectStartedAt = nil
        isConnectingToSony = false
        updateAutoReconnectDebugFields()
        connectTimeoutWorkItem?.cancel()
        connectTimeoutWorkItem = nil
        autoReconnectLastConnectCostMs = currentTimeMs() - connectStartedAtMs
        saveLastSonyPeripheral(peripheral)
        setAutoReconnectState(.serviceDiscovering)
        setStatus("正在恢复服务")
        lastNotifySubscribedAt = nil
        lastStatusNotifyAt = nil
        lastPlaybackStateAt = nil
        healthProbeCommandSeq = nil
        healthProbeStartedAt = nil
        healthPingClockProbeStartedAt = nil
        resetClockSync(reason: "didConnect")
        resetCurrentWordFence()
        reconnectStateSyncWindowUntilMs = 0
        reconnectStateSyncPlaybackLogged = false
        log("[BLE] connected")
        log("[BLE-iOS] didConnect")
        log("[Reconnect] connected")
        connectedDeviceName = peripheral.name ?? connectedDeviceName
        log("[BLE-Reconnect] restore services")
        let subscribeTimeout = DispatchWorkItem { [weak self, weak peripheral] in
            guard let self,
                  let peripheral,
                  self.sonyPeripheral?.identifier == peripheral.identifier,
                  self.sonyPeripheral?.state == .connected,
                  self.lastNotifySubscribedAt == nil else { return }
            self.performHardReconnect(reason: "didConnect notify subscribe timeout", manual: false)
        }
        subscribeNotifyTimeoutWorkItem?.cancel()
        subscribeNotifyTimeoutWorkItem = subscribeTimeout
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Double(CONNECTION_SUBSCRIBE_NOTIFY_TIMEOUT_MS) / 1_000.0,
            execute: subscribeTimeout
        )
        peripheral.discoverServices([BLEUUIDs.service])
    }

    func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        guard sonyPeripheral?.identifier == peripheral.identifier else {
            log("[BLE-Reconnect] ignore stale didFailToConnect id=\(peripheral.identifier.uuidString)")
            return
        }
        finishConnectedRecoveryPresentation(reason: "transport recovery connect failed")
        systemAutoReconnectInProgress = false
        systemAutoReconnectStartedAt = nil
        isConnectingToSony = false
        connectTimeoutWorkItem?.cancel()
        connectTimeoutWorkItem = nil
        setStatus("未连接")
        setAutoReconnectState(.failed)
        log("[BLE] connection failed error=\(error?.localizedDescription ?? "unknown")")
        log("[BLE-iOS] didFailToConnect error=\(error?.localizedDescription ?? "unknown")")
        log("[BLE-Reconnect] failed reason=connect error=\(error?.localizedDescription ?? "unknown")")
        sonyPeripheral = nil
        connectedDeviceName = "-"
        if currentConnectIsAutoReconnect || autoReconnectEnabled {
            scheduleReconnect(reason: "connect failed", immediate: false)
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        handlePeripheralDisconnect(
            peripheral,
            error: error,
            systemIsReconnecting: false
        )
    }

    @available(iOS 17.0, *)
    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        timestamp: CFAbsoluteTime,
        isReconnecting: Bool,
        error: Error?
    ) {
        handlePeripheralDisconnect(
            peripheral,
            error: error,
            systemIsReconnecting: isReconnecting
        )
    }

    private func handlePeripheralDisconnect(
        _ peripheral: CBPeripheral,
        error: Error?,
        systemIsReconnecting: Bool
    ) {
        guard sonyPeripheral?.identifier == peripheral.identifier else {
            log("[BLE-Reconnect] ignore stale didDisconnect id=\(peripheral.identifier.uuidString)")
            return
        }
        connectTimeoutWorkItem?.cancel()
        connectTimeoutWorkItem = nil
        let errorText = error?.localizedDescription ?? "none"
        autoReconnectLastDisconnectError = errorText
        self.systemAutoReconnectInProgress = systemIsReconnecting
        systemAutoReconnectStartedAt = systemIsReconnecting ? Date() : nil
        isConnectingToSony = systemIsReconnecting
        log(
            "[BLE] disconnected error=\(errorText) " +
                "systemReconnecting=\(systemIsReconnecting)"
        )
        log(
            "[BLE-iOS] didDisconnect error=\(errorText) " +
                "systemReconnecting=\(systemIsReconnecting)"
        )
        log(
            "[BLE-Reconnect] disconnected error=\(errorText) " +
                "systemReconnecting=\(systemIsReconnecting)"
        )
        reconnectStateSyncWindowUntilMs = 0
        reconnectStateSyncPlaybackLogged = false
        stopHealthMonitoring(reason: "didDisconnect")
        setConnectionHealth(.disconnected, reason: "didDisconnect")
        clearConnectionTransports(reason: "disconnect")

        if systemIsReconnecting {
            setStatus("正在连接 Sony")
            setAutoReconnectState(.connecting)
            connectedDeviceName = peripheral.name ?? connectedDeviceName
            log("[BLE-Reconnect] waiting for CoreBluetooth automatic reconnect")
            return
        }

        sonyPeripheral = nil
        connectedDeviceName = "-"
        setStatus(autoReconnectEnabled ? "正在连接" : "未连接")
        if !autoReconnectEnabled {
            setAutoReconnectState(.idle)
        }
        log("[BLE-Reconnect] update LiveActivity disconnected")
        updateLiveActivityDisconnected()
        if SystemReconnectPolicy.shouldScheduleManualReconnect(
            autoReconnectEnabled: autoReconnectEnabled,
            systemIsReconnecting: systemIsReconnecting
        ) {
            scheduleReconnect(reason: "disconnect", immediate: false)
        }
    }
}

extension BLETestManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard sonyPeripheral?.identifier == peripheral.identifier else {
            log("[BLE-Reconnect] ignore stale services id=\(peripheral.identifier.uuidString)")
            return
        }
        if let error {
            log("[BLE] service discovery failed error=\(error.localizedDescription)")
            performHardReconnect(reason: "service discovery failed", manual: false)
            return
        }

        guard let service = peripheral.services?.first(where: { $0.uuid == BLEUUIDs.service }) else {
            log("[BLE] target service not found")
            log("[BLE-Reconnect] fallback scan reason=service not found")
            UserDefaults.standard.removeObject(forKey: AUTO_RECONNECT_LAST_PERIPHERAL_KEY)
            autoReconnectLastPeripheralId = "-"
            isConnectingToSony = false
            centralManager.cancelPeripheralConnection(peripheral)
            sonyPeripheral = nil
            beginSonyScan(reason: "service missing fallback", isAutoReconnect: true, force: true)
            return
        }

        log("[BLE] service discovered \(service.uuid.uuidString)")
        peripheral.discoverCharacteristics([BLEUUIDs.command, BLEUUIDs.status], for: service)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard sonyPeripheral?.identifier == peripheral.identifier else {
            log("[BLE-Reconnect] ignore stale characteristics id=\(peripheral.identifier.uuidString)")
            return
        }
        if let error {
            log("[BLE] characteristic discovery failed error=\(error.localizedDescription)")
            performHardReconnect(reason: "characteristic discovery failed", manual: false)
            return
        }

        for characteristic in service.characteristics ?? [] {
            if characteristic.uuid == BLEUUIDs.command {
                sonyCommandCharacteristic = characteristic
                log("[BLE] command characteristic found")
            } else if characteristic.uuid == BLEUUIDs.status {
                sonyStatusCharacteristic = characteristic
                setAutoReconnectState(.subscribing)
                subscribeStartedAtMs = currentTimeMs()
                peripheral.setNotifyValue(true, for: characteristic)
                log("[BLE] status characteristic found")
            }
        }

        if sonyCommandCharacteristic != nil {
            setStatus("连接中")
        }
        if sonyCommandCharacteristic == nil || sonyStatusCharacteristic == nil {
            log("[BLE-Reconnect] characteristic missing command=\(sonyCommandCharacteristic != nil) status=\(sonyStatusCharacteristic != nil)")
            performHardReconnect(reason: "characteristic missing", manual: false)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard sonyPeripheral?.identifier == peripheral.identifier else {
            log("[BLE-Reconnect] ignore stale didWrite id=\(peripheral.identifier.uuidString)")
            return
        }
        commandWriteTimeoutWorkItem?.cancel()
        commandWriteTimeoutWorkItem = nil
        let completed = commandWriteInflight.isEmpty ? nil : commandWriteInflight.removeFirst()
        let didWriteMs = currentTimeMs()
        let didWriteMonoMs = monotonicTimeMs()
        if let completed {
            let costMs = didWriteMs - completed.writeCalledAtMs
            let handoff = realtimeHandoffCorrelation.commandContext(
                sequence: Int64(completed.seq)
            )
            RealtimeTraceStore.shared.record(
                stage: "commandWriteCallback",
                monoMs: didWriteMonoMs,
                commandSeq: Int64(completed.seq),
                commandType: completed.cmd,
                processingMs: max(didWriteMonoMs - completed.writeCalledMonoMs, 0),
                result: error == nil ? "success" : "failure",
                reason: error == nil ? nil : "core_bluetooth_error",
                handoffId: handoff?.handoffId,
                triggerType: handoff?.triggerType.rawValue
            )
            let errorText = error?.localizedDescription ?? "nil"
            ctrlLog(
                "[CTRL-iOS] didWrite seq=\(completed.seq) cmd=\(completed.cmd) " +
                    "timeMs=\(didWriteMs) costMs=\(costMs) error=\(errorText)"
            )
            if completed.seq == liveActivityControlInFlightSeq {
                liveActivityControlInFlightSeq = nil
                liveActivityControlWriteStartedAtMs = 0
                liveActivityControlStatus.inFlight = false
                ctrlLog(
                    "[LA-CTRL] write callback seq=\(completed.seq) " +
                        "costMs=\(costMs) error=\(errorText)"
                )
                refreshLiveActivityControlStatus()
            }
            if completed.cmd == "SET_VOLUME" {
                handleVolumeWriteCompletion(seq: completed.seq, error: error, costMs: costMs)
            } else {
                flushPendingVolumeIfPossible()
            }
        } else {
            let errorText = error?.localizedDescription ?? "nil"
            ctrlLog(
                "[CTRL-iOS] didWrite seq=unknown cmd=unknown " +
                    "timeMs=\(didWriteMs) costMs=unknown error=\(errorText)"
            )
        }

        if error == nil, completed != nil {
            consecutiveCommandWriteTimeouts = 0
        }
        if let error {
            if completed?.cmd == "SET_VOLUME" {
                log("[iOS][BLE] write SET_VOLUME failed: \(error.localizedDescription)")
            } else {
                log(
                    "[Command] \(completed?.cmd ?? "unknown") failed " +
                        "error=\(error.localizedDescription)"
                )
            }
            performHardReconnect(reason: "didWrite error \(error.localizedDescription)", manual: false)
        } else if completed?.cmd == "SET_VOLUME" {
            lastSuccessfulWriteAt = Date()
            log("[iOS][BLE] write SET_VOLUME success")
        } else {
            lastSuccessfulWriteAt = Date()
            log("[Command] \(completed?.cmd ?? "unknown") success")
        }
        if error == nil {
            if foregroundValidationWaitingForInflight,
               appLifecycleState == "active" {
                foregroundValidationWaitingForInflight = false
                foregroundInflightSettleWorkItem?.cancel()
                foregroundInflightSettleWorkItem = nil
                beginForegroundLinkValidation(reason: "suspended write callback received")
            } else {
                flushCommandWriteQueue()
            }
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard sonyPeripheral?.identifier == peripheral.identifier else {
            log("[BLE-Reconnect] ignore stale notify state id=\(peripheral.identifier.uuidString)")
            return
        }
        guard characteristic.uuid == BLEUUIDs.status else { return }
        coreBluetoothRestoreInProgress = false
        coreBluetoothRestoreTimeoutWorkItem?.cancel()
        coreBluetoothRestoreTimeoutWorkItem = nil

        if let error {
            finishConnectedRecoveryPresentation(reason: "notify subscribe failed")
            setStatus("未连接")
            log("[BLE] status notify subscription failed: \(error.localizedDescription)")
            log("[BLE-Reconnect] failed reason=notify subscribe error=\(error.localizedDescription)")
            performHardReconnect(reason: "notify subscribe error", manual: false)
        } else {
            setStatus(characteristic.isNotifying ? "已连接" : "连接中")
            log("[BLE] status notify subscribed")
            log("[BLE-Reconnect] notify subscribed")
            log("[Reconnect] subscribed")
            guard characteristic.isNotifying else {
                performHardReconnect(reason: "notify disabled", manual: false)
                return
            }
            subscribeNotifyTimeoutWorkItem?.cancel()
            subscribeNotifyTimeoutWorkItem = nil
            lastNotifySubscribedAt = Date()
            reconnectStateSyncWindowUntilMs = currentTimeMs() + 5_000
            reconnectStateSyncPlaybackLogged = false
            connectionReadyAt = Date()
            autoReconnectLastSubscribeCostMs = currentTimeMs() - subscribeStartedAtMs
            setAutoReconnectState(.syncing)
            autoReconnectLastCostMs = reconnectStartedAtMs > 0 ? currentTimeMs() - reconnectStartedAtMs : 0
            log("[BLE-Reconnect] success reset attempts costMs=\(autoReconnectLastCostMs)")
            autoReconnectAttempt = 0
            autoReconnectNextRetryAt = nil
            firstConnectionReadyAtMs = currentTimeMs()
            setConnectionHealth(.suspect, reason: "notify subscribed waiting status")
            startHealthMonitoring(reason: "notify subscribed")
            serverProtocolVersion = 1
            serverSupportsAlbumArtBinary = false
            serverSupportsFullLyricsZlib = false
            serverSupportsLyricWindow = false
            serverSupportsPing = false
            serverSupportsClockSyncV1 = false
            serverSupportsTransferRetry = false
            negotiatedV3Features = []
            serverSessionId = "-"
            capabilitiesServerSessionID = "-"
            eventSequenceDiagnostics.reset()
            lastMediaLoadStateKeyByResource.removeAll()
            resetClockSync(reason: "notify subscribed")
            requestedLyricWindowTrackIDs.removeAll()
            let expectedAttemptId = connectionAttemptId
            let expectedLifecycleGeneration = lifecycleGeneration
            let subscribeTimeout = DispatchWorkItem { [weak self] in
                guard let self,
                      self.appLifecycleState == "active",
                      self.connectionAttemptId == expectedAttemptId,
                      self.lifecycleGeneration == expectedLifecycleGeneration,
                      let lastNotifySubscribedAt = self.lastNotifySubscribedAt,
                      self.lastStatusNotifyAt == nil ||
                          self.lastStatusNotifyAt! < lastNotifySubscribedAt else {
                    return
                }
                self.performHardReconnect(reason: "notify subscribed no status", manual: false)
            }
            subscribeNotifyTimeoutWorkItem = subscribeTimeout
            DispatchQueue.main.asyncAfter(
                deadline: .now() + Double(CONNECTION_SUBSCRIBE_NOTIFY_TIMEOUT_MS) / 1_000.0,
                execute: subscribeTimeout
            )
            let requestedProtocolVersion = preferences.forceProtocolV2 ? 2 : 3
            log(
                "[BLE-Reconnect] send CLIENT_CAPABILITIES " +
                    "protocolVersion=\(requestedProtocolVersion) f3=\(requestedProtocolVersion >= 3 ? BLEProtocolV3Features.all.rawValue : 0)"
            )
            var capabilities: [String: Any] = [
                "protocolVersion": requestedProtocolVersion,
                "albumArtBinary": true,
                "fullLyricsZlib": true,
                "lyricWindow": true,
                "ping": true,
                "clockSyncV1": true,
                "transferRetry": true
            ]
            if requestedProtocolVersion >= 3 {
                capabilities["f3"] = BLEProtocolV3Features.all.rawValue
            }
            sendCommand(
                cmd: "CLIENT_CAPABILITIES",
                extra: capabilities
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self,
                      self.canRunDeferredConnectionSync(
                        attemptId: expectedAttemptId,
                        lifecycleGeneration: expectedLifecycleGeneration
                      ) else { return }
                self.log("[BLE-Reconnect] sync playback state")
                self.sendGetPlaybackState()
            }
            // Let the interactive lyric window finish before the non-critical
            // initial volume snapshot uses the ATT command/notify path.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self,
                      self.canRunDeferredConnectionSync(
                        attemptId: expectedAttemptId,
                        lifecycleGeneration: expectedLifecycleGeneration
                      ) else { return }
                self.log("[BLE-Reconnect] sync volume")
                self.sendGetVolume()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                guard let self,
                      self.canRunDeferredConnectionSync(
                        attemptId: expectedAttemptId,
                        lifecycleGeneration: expectedLifecycleGeneration
                      ) else { return }
                self.log("[BLE-Reconnect] defer full lyrics")
                self.requestFullLyricsIfNeeded(after: 0)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self,
                      self.connectionAttemptId == expectedAttemptId,
                      self.lifecycleGeneration == expectedLifecycleGeneration,
                      self.sonyCharacteristicsReady else { return }
                self.setAutoReconnectState(.connected)
            }
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard sonyPeripheral?.identifier == peripheral.identifier else {
            log("[BLE-Reconnect] ignore stale notify value id=\(peripheral.identifier.uuidString)")
            return
        }
        guard characteristic.uuid == BLEUUIDs.status else { return }

        if let error {
            log("[BLE] status notify receive failed: \(error.localizedDescription)")
            return
        }

        guard let data = characteristic.value else {
            log("[Status] empty notify")
            return
        }
        let notifyReceivedMonoMs = monotonicTimeMs()
        let pendingHandoff = realtimeHandoffCorrelation.contextForInbound(
            monoMs: notifyReceivedMonoMs
        )
        if data.first != 0xA1, data.first != 0xA2 {
            RealtimeTraceStore.shared.record(
                stage: "statusNotifyReceived",
                payloadType: "statusJSON",
                result: "received"
            )
        }
        let peripheralID = peripheral.identifier
        let transportEpoch = connectionTransportEpoch
        inboundPipeline.submit { [weak self] in
            guard let self else { return }
            if data.first == 0xA1 {
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.sonyPeripheral?.identifier == peripheralID,
                          self.connectionTransportEpoch == transportEpoch else { return }
                    self.markStatusNotifyReceived(type: "albumArtBinaryChunk")
                    self.albumArtReceiver.handleBinaryChunk(data)
                }
                return
            }
            if data.first == 0xA2 {
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.sonyPeripheral?.identifier == peripheralID,
                          self.connectionTransportEpoch == transportEpoch else { return }
                    self.markStatusNotifyReceived(type: "fullLyricsBinaryChunk")
                    self.handleFullLyricsBinaryChunk(data)
                }
                return
            }
            let decodeStartedMonoMs = self.monotonicTimeMs()
            RealtimeTraceStore.shared.record(
                stage: "playbackDecodeStart",
                monoMs: decodeStartedMonoMs,
                payloadType: "statusJSON",
                result: "started"
            )
            let decodeState = AppPerformanceLog.protocolSignposter.beginInterval("Status JSON Decode")
            let objectBox = BLEProtocolV3Parser.jsonObject(from: data).map(BLEStatusObjectBox.init)
            let type = objectBox?.value["type"] as? String
            let text = Self.statusLogText(data, type: type)
            AppPerformanceLog.protocolSignposter.endInterval("Status JSON Decode", decodeState)
            let decodeEndedMonoMs = self.monotonicTimeMs()
            if type == "playbackState" {
                RealtimeTraceStore.shared.record(
                    stage: "playbackNotifyReceived",
                    monoMs: notifyReceivedMonoMs,
                    trackId: pendingHandoff?.trackId,
                    generation: pendingHandoff?.generation,
                    payloadType: "playbackState",
                    result: "received",
                    handoffId: pendingHandoff?.handoffId,
                    triggerType: pendingHandoff?.triggerType.rawValue
                )
            }
            RealtimeTraceStore.shared.record(
                stage: "playbackDecodeEnd",
                monoMs: decodeEndedMonoMs,
                trackId: objectBox?.value["trackId"] as? String,
                generation: Self.optionalInt64Value(objectBox?.value["generation"]),
                payloadType: type ?? "invalidJSON",
                processingMs: max(decodeEndedMonoMs - decodeStartedMonoMs, 0),
                result: objectBox == nil ? "failure" : "success",
                reason: objectBox == nil ? "json_decode_failed" : nil,
                handoffId: pendingHandoff?.handoffId,
                triggerType: pendingHandoff?.triggerType.rawValue
            )
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.sonyPeripheral?.identifier == peripheralID,
                      self.connectionTransportEpoch == transportEpoch else { return }
                guard let object = objectBox?.value, let type else {
                    if let text {
                        self.log("[BLE] status notify received: \(text)")
                    } else {
                        self.log("[Status] invalid UTF-8")
                    }
                    self.log("[Status] JSON parse failed")
                    return
                }
                if type == "albumArtChunk" || type == "trackInfoChunk" {
                    self.log("[BLE] status notify received type=\(type)")
                } else if !Self.isHighVolumeNotifyType(type) {
                    self.log("[BLE] status notify received: \(text ?? type)")
                }
                self.parseStatus(object, type: type)
            }
        }
    }

    private func parseStatus(_ object: [String: Any], type: String, recordTransportActivity: Bool = true) {
        let transportEpoch = connectionTransportEpoch
        let apply: () -> Void = {
            guard self.connectionTransportEpoch == transportEpoch else { return }
            if type == "commandError", let sid = object["sid"] as? String,
               self.capabilitiesServerSessionID != "-", sid != self.capabilitiesServerSessionID {
                self.log("[Lyrics-PiP] commandError ignored from old server session")
                return
            }
            if recordTransportActivity { self.markStatusNotifyReceived(type: type) }
            self.observeV3StatusMetadata(object, type: type)
            switch type {
            case "link":
                // Sony's per-client keepalive already refreshed connection
                // health above. It intentionally carries no media payload.
                break

            case "clientCapabilitiesAck":
                let ack = BLEProtocolV3Parser.capabilitiesAck(from: object)
                self.serverProtocolVersion = ack.protocolVersion
                self.serverSupportsAlbumArtBinary = ack.v2Features.contains(.albumArtBinary)
                self.serverSupportsFullLyricsZlib = ack.v2Features.contains(.fullLyricsZlib)
                self.serverSupportsLyricWindow = ack.v2Features.contains(.lyricWindow)
                self.serverSupportsPing = ack.v2Features.contains(.ping)
                self.serverSupportsClockSyncV1 = ack.v2Features.contains(.clockSyncV1)
                self.serverSupportsTransferRetry = ack.v2Features.contains(.transferRetry)
                self.negotiatedV3Features = ack.v3Features.intersection(.all)
                self.capabilitiesServerSessionID = ack.sessionId ?? "-"
                if let sessionId = ack.sessionId {
                    self.serverSessionId = sessionId
                    self.eventSequenceDiagnostics.reset(sessionId: sessionId)
                }
                self.log(
                    "[BLE-iOS] capabilities ack protocolVersion=\(self.serverProtocolVersion) " +
                        "albumArtBinary=\(self.serverSupportsAlbumArtBinary) " +
                        "fullLyricsZlib=\(self.serverSupportsFullLyricsZlib) " +
                        "lyricWindow=\(self.serverSupportsLyricWindow) " +
                        "ping=\(self.serverSupportsPing) " +
                        "clockSyncV1=\(self.serverSupportsClockSyncV1) " +
                        "transferRetry=\(self.serverSupportsTransferRetry) " +
                        "f3=\(self.negotiatedV3Features.rawValue) sid=\(self.serverSessionId)"
                )
                if self.serverSupportsClockSyncV1 {
                    self.scheduleClockSyncBootstrap(reason: "capability ack")
                }
                if self.serverSupportsLyricWindow, !self.currentTrackID.isEmpty {
                    self.requestLyricWindow(trackID: self.currentTrackID)
                }

            case "commandError":
                self.handleStructuredCommandError(object)

            case "mediaLoadState":
                self.handleNegotiatedMediaLoadState(object)

            case "pong":
                let handledClockSync = self.handleClockSyncPong(object)
                if let startedAt = self.healthPingClockProbeStartedAt {
                    let receivedAt = Date()
                    let rttMs = Int64(receivedAt.timeIntervalSince(startedAt) * 1_000)
                    let midpointMs = Int64(
                        (startedAt.timeIntervalSince1970 +
                            receivedAt.timeIntervalSince1970) * 500
                    )
                    let sonyTimeMs = Self.int64Value(object["time"])
                    if sonyTimeMs > 0 {
                        self.sonyClockOffsetMs = sonyTimeMs - midpointMs
                    }
                    self.healthPingClockProbeStartedAt = nil
                    self.log(
                        "[BLE-Health] pong seq=\(object["seq"] ?? "") " +
                            "rttMs=\(rttMs) " +
                            "clockOffsetMs=\(self.sonyClockOffsetMs ?? 0)"
                    )
                } else if !handledClockSync {
                    self.log("[BLE-Health] pong seq=\(object["seq"] ?? "")")
                }

            case "playbackState":
                guard let incomingIsPlaying = object["playing"] as? Bool,
                      let remotePositionMs = Self.optionalInt64Value(object["position"]),
                      remotePositionMs >= 0 else { break }
                let incomingDurationMs = Self.int64Value(object["duration"])
                let resolution = self.resolveRemotePlaybackAnchor(
                    object: object, remotePositionMs: remotePositionMs,
                    isPlaying: incomingIsPlaying, durationMs: incomingDurationMs
                )
                guard let calibratedPositionMs = self.calibratedRemotePosition(
                    from: resolution, remotePositionMs: remotePositionMs, source: "playbackState"
                ) else { break }
                let oldLyric = self.lyric
                let oldIsPlaying = self.isPlaying
                let oldPositionMs = self.positionMs
                let hadConfirmedClock = self.lyricsConfirmedTrackID == self.currentTrackID &&
                    self.lyricsConfirmedGeneration == self.currentTrackGeneration && self.lyricsConfirmedUptime > 0
                let predictedPosition = self.basePlaybackPositionMs + (oldIsPlaying
                    ? Int64(Double(max(self.progressTimeMs() - self.playbackAnchorElapsedMs, 0)) * max(self.remotePlaybackSpeed, 0))
                    : 0)
                let reconnectSyncWindow = self.isInReconnectStateSyncWindow()
                self.isPlaying = incomingIsPlaying
                self.durationMs = incomingDurationMs
                let parsedSpeed = Self.doubleValue(object["speed"])
                self.remotePlaybackSpeed = parsedSpeed.isFinite && parsedSpeed > 0
                    ? parsedSpeed
                    : 1.0
                self.updateLightweightLyricDiagnostic(from: object)
                if let lyric = object["lyric"] as? String {
                    let lyricHandoff = self.realtimeHandoffCorrelation.context(
                        for: self.currentTrackID
                    )
                    RealtimeTraceStore.shared.record(
                        stage: "lyricCurrentLineReceived",
                        trackId: self.currentTrackID,
                        generation: self.currentTrackGeneration,
                        payloadType: type,
                        result: lyric.trimmingCharacters(
                            in: .whitespacesAndNewlines
                        ).isEmpty ? "empty" : "received",
                        handoffId: lyricHandoff?.handoffId,
                        triggerType: lyricHandoff?.triggerType.rawValue,
                        positionAnchorMs: Self.optionalInt64Value(object["sampleMono"]),
                        failureReason: lyric.trimmingCharacters(
                            in: .whitespacesAndNewlines
                        ).isEmpty ? "NO_LINE_AT_POSITION" : nil
                    )
                    if self.lyric != lyric { self.lyric = lyric }
                    let lyricEmpty = lyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    if !lyricEmpty {
                        RealtimeTraceStore.shared.record(
                            stage: "lyricCurrentLineAccepted",
                            trackId: self.currentTrackID,
                            generation: self.currentTrackGeneration,
                            payloadType: type,
                            result: "accepted",
                            handoffId: lyricHandoff?.handoffId,
                            triggerType: lyricHandoff?.triggerType.rawValue,
                            positionAnchorMs: Self.optionalInt64Value(object["sampleMono"])
                        )
                    }
                    if !self.currentTrackID.isEmpty {
                        let nowMs = self.currentTimeMs()
                        var details =
                            "[LyricTrace-iOS] id=\(self.currentTrackID) " +
                            "stage=playbackStateLyric lyricEmpty=\(lyricEmpty)"
                        if !lyricEmpty,
                           self.lyricTraceFirstPlaybackLyricAtMs[self.currentTrackID] == nil {
                            self.lyricTraceFirstPlaybackLyricAtMs[self.currentTrackID] = nowMs
                            if let trackAt = self.lyricTraceTrackInfoAtMs[self.currentTrackID] {
                                details += " sinceTrackInfoMs=\(nowMs - trackAt)"
                            }
                        }
                        self.log(details)
                    }
                    let scheduledDelayedRetry = self.retryFullLyricsIfLyricsBecameAvailable(
                        oldLyric: oldLyric,
                        newLyric: lyric
                    )
                    if !scheduledDelayedRetry,
                       !lyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       self.fullLyrics.isEmpty {
                        if reconnectSyncWindow,
                           !self.currentTrackID.isEmpty,
                           !self.reconnectStateSyncRequestedFullLyricsTrackIDs.contains(
                            self.currentTrackID
                           ) {
                            self.reconnectStateSyncRequestedFullLyricsTrackIDs.insert(
                                self.currentTrackID
                            )
                            self.log(
                                "[Reconnect] request fullLyrics " +
                                    "reason=lyricsReadyWithoutLocalLyrics " +
                                    "trackId=\(self.currentTrackID)"
                            )
                        }
                        self.requestFullLyricsIfNeeded(after: 0.1)
                    }
                }
                if !self.isSeeking {
                    self.playhead = Playhead(calibratedPositionMs)
                    self.basePlaybackPositionMs = calibratedPositionMs
                    self.playbackAnchorElapsedMs = self.progressTimeMs()
                    self.progressAnchorTransportEpoch = transportEpoch
                    self.confirmLyricsPresentationClock()
                    self.lyricsPlaybackConfirmationRevision &+= 1
                    MainActor.assumeIsolated { self.reconcileFloatingLyricsPlayback() }
                }
                self.updateProgressTimerState()
                self.log(
                    "[iOS][Status] playbackState " +
                        "position=\(self.positionMs) duration=\(self.durationMs)"
                )
                if reconnectSyncWindow, !self.reconnectStateSyncPlaybackLogged {
                    self.reconnectStateSyncPlaybackLogged = true
                    self.log("[Reconnect] state sync received")
                    self.log(
                        "[Reconnect] playbackState accepted " +
                            "position=\(self.positionMs) duration=\(self.durationMs)"
                    )
                }
                if self.appLifecycleState != "active",
                   oldLyric != self.lyric,
                   !self.lyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.log(
                        "[BLE-BG] playbackState received appState=\(self.appLifecycleState) " +
                            "position=\(self.positionMs) lyric=\(self.lyric)"
                    )
                }
                let remoteSeek = hadConfirmedClock &&
                    (abs(self.positionMs - predictedPosition) > 1_500 || self.positionMs < oldPositionMs - 400)
                if remoteSeek {
                    self.updateLiveActivity(force: true, reason: "seek")
                    _ = self.updateLiveActivityForCurrentLyricIfNeeded(reason: "seek")
                } else if oldIsPlaying != self.isPlaying {
                    self.updateLiveActivity(force: false, reason: "playState")
                    _ = self.updateLiveActivityForCurrentLyricIfNeeded(reason: "playState")
                } else if self.updateLiveActivityForCurrentLyricIfNeeded(reason: "playbackState") {
                    // Lyric line updates are semantic Live Activity updates and are
                    // intentionally independent of progress calibration.
                } else if self.shouldRequestLiveActivityProgressUpdate(
                    oldPositionMs: oldPositionMs
                ) {
                    self.updateLiveActivity(force: false, reason: "playbackState")
                }
                self.scheduleLastNowPlayingSnapshotSave(reason: "playbackState")
                let playbackHandoff = self.realtimeHandoffCorrelation.context(
                    for: self.currentTrackID
                )
                RealtimeTraceStore.shared.record(
                    stage: "playbackStatePublished",
                    trackId: self.currentTrackID,
                    generation: self.currentTrackGeneration,
                    payloadType: type,
                    result: "published",
                    reason: "\(self.isPlaying ? "playing" : "paused")_\(self.appLifecycleState)",
                    handoffId: playbackHandoff?.handoffId,
                    triggerType: playbackHandoff?.triggerType.rawValue,
                    positionAnchorMs: Self.optionalInt64Value(object["sampleMono"])
                )
                if oldLyric != self.lyric {
                    RealtimeTraceStore.shared.record(
                        stage: "currentLyricPublished",
                        trackId: self.currentTrackID,
                        generation: self.currentTrackGeneration,
                        payloadType: type,
                        result: "published"
                    )
                    RealtimeTraceStore.shared.record(
                        stage: "lyricCurrentLinePublished",
                        trackId: self.currentTrackID,
                        generation: self.currentTrackGeneration,
                        payloadType: type,
                        result: self.lyric.trimmingCharacters(
                            in: .whitespacesAndNewlines
                        ).isEmpty ? "empty" : "published",
                        handoffId: playbackHandoff?.handoffId,
                        triggerType: playbackHandoff?.triggerType.rawValue,
                        positionAnchorMs: Self.optionalInt64Value(object["sampleMono"]),
                        failureReason: self.lyric.trimmingCharacters(
                            in: .whitespacesAndNewlines
                        ).isEmpty ? "NO_LINE_AT_POSITION" : nil
                    )
                }

            case "currentWord":
                self.handleCurrentWord(object)

            case "trackInfo":
                self.applyTrackInfo(object)

            case "trackInfoStart":
                let size = Self.intValue(object["size"])
                let chunks = Self.intValue(object["chunks"])
                guard size > 0, chunks > 0 else {
                    self.resetTrackInfoTransfer()
                    self.log("[TrackInfo] invalid start")
                    return
                }
                self.resetTrackInfoTransfer()
                self.trackInfoExpectedSize = size
                self.trackInfoExpectedChunks = chunks
                self.log("[TrackInfo] start chunks=\(chunks) size=\(size)")

            case "trackInfoChunk":
                let index = Self.intValue(object["index"])
                guard self.trackInfoExpectedChunks > 0,
                      index >= 0,
                      index < self.trackInfoExpectedChunks,
                      let base64 = object["data"] as? String,
                      let chunk = Data(base64Encoded: base64) else {
                    self.log("[TrackInfo] invalid chunk index=\(index)")
                    return
                }
                self.trackInfoChunks[index] = chunk

            case "trackInfoEnd":
                self.finishTrackInfoTransfer()

            case "fullLyricsStart":
                self.handleFullLyricsStart(object)

            case "fullLyricsChunk":
                self.handleFullLyricsChunk(object)

            case "fullLyricsEnd":
                self.handleFullLyricsEnd(object)

            case "fullLyricsUnavailable":
                self.handleFullLyricsUnavailable(object)

            case "fullLyricsCacheMetadata":
                self.handleFullLyricsCacheMetadata(object)

            case "fullLyricsNotModified":
                self.handleFullLyricsNotModified(object)

            case "fullLyricsBinaryStart":
                self.handleFullLyricsBinaryStart(object)

            case "fullLyricsBinaryEnd":
                self.handleFullLyricsBinaryEnd(object)

            case "fullLyricsBinaryError":
                self.handleFullLyricsBinaryError(object)

            case "lyricWindowStart":
                self.handleLyricWindowStart(object)

            case "lyricWindowChunk":
                self.handleLyricWindowChunk(object)

            case "lyricWindowEnd":
                self.handleLyricWindowEnd(object)

            case "lyricWindowUnavailable":
                self.lyricWindowTransfer = nil

            case "lyricDiagnostic":
                self.handleLyricDiagnostic(object)

            case "lyricDiagnosticUnavailable":
                self.handleLyricDiagnosticUnavailable(object)

            case "lyricSecondaryStart":
                self.handleLyricSecondaryStart(object)

            case "lyricSecondaryPart":
                self.handleLyricSecondaryPart(object)

            case "lyricSecondaryEnd":
                self.handleLyricSecondaryEnd(object)

            case "lyricSecondaryUnavailable":
                self.handleLyricSecondaryUnavailable(object, isError: false)

            case "lyricSecondaryError":
                self.handleLyricSecondaryUnavailable(object, isError: true)

            case "volumeState":
                self.receiveVolume(object)

            case "albumArtOffer":
                let id = object["id"] as? String ?? ""
                self.beginBackgroundArtworkTask(id: id)
                self.albumArtReceiver.handleOffer(id: id)

            case "albumArtStart":
                let id = object["id"] as? String ?? ""
                let quality = object["quality"] as? String ?? ""
                let size = Self.intValue(object["size"])
                let chunks = Self.intValue(object["chunks"])
                self.albumArtReceiver.handleLegacyStart(id: id, quality: quality, size: size, chunks: chunks)

            case "albumArtBinaryStart":
                let id = object["id"] as? String ?? ""
                let quality = object["quality"] as? String ?? ""
                let size = Self.intValue(object["size"])
                let chunks = Self.intValue(object["chunks"])
                self.albumArtReceiver.handleBinaryStart(
                    id: id,
                    quality: quality,
                    size: size,
                    chunks: chunks,
                    transferId: object["transferId"] as? String,
                    crc32: object["crc32"] as? String,
                    generation: Self.optionalInt64Value(object["generation"])
                )

            case "albumArtChunk":
                let id = object["id"] as? String ?? ""
                let quality = object["quality"] as? String
                let index = Self.intValue(object["index"])
                let base64 = object["data"] as? String
                self.albumArtReceiver.handleLegacyChunk(id: id, quality: quality, index: index, base64: base64)

            case "albumArtEnd":
                let id = object["id"] as? String ?? ""
                let quality = object["quality"] as? String
                self.albumArtReceiver.handleLegacyEnd(id: id, quality: quality)

            case "albumArtBinaryEnd":
                let id = object["id"] as? String ?? ""
                let quality = object["quality"] as? String
                self.albumArtReceiver.handleBinaryEnd(
                    id: id,
                    quality: quality,
                    transferId: object["transferId"] as? String,
                    crc32: object["crc32"] as? String,
                    generation: Self.optionalInt64Value(object["generation"])
                )

            case "albumArtBinaryError":
                let message = object["message"] as? String ?? "unknown"
                self.albumArtReceiver.handleBinaryError(message: message)

            case "albumArtUnavailable":
                let id = object["id"] as? String ?? ""
                let quality = object["quality"] as? String ?? "preview"
                let reason = object["reason"] as? String ?? "unknown"
                let bestBytes = Self.intValue(object["bestBytes"])
                let bestChunks = Self.intValue(object["bestChunks"])
                let minCandidateScale = Self.intValue(object["minCandidateScale"])
                self.albumArtReceiver.handleUnavailable(
                    id: id,
                    quality: quality,
                    reason: reason,
                    bestBytes: bestBytes,
                    bestChunks: bestChunks,
                    minCandidateScale: minCandidateScale
                )

            case "logStart":
                let chunks = Self.intValue(object["chunks"])
                let totalLines = Self.intValue(object["totalLines"])
                guard chunks > 0 else {
                    self.resetRemoteLogTransfer()
                    self.isRemoteLogTransferInProgress = false
                    self.log("[RemoteLog] decode failed")
                    return
                }
                self.resetRemoteLogTransfer()
                self.remoteLogExpectedChunks = chunks
                self.remoteLogExpectedLines = totalLines
                self.remoteLogText = ""
                self.remoteLogCopyStatus = ""
                self.isRemoteLogTransferInProgress = true
                self.log("[RemoteLog] start chunks=\(chunks)")

            case "logChunk":
                let index = Self.intValue(object["index"])
                guard self.remoteLogExpectedChunks > 0,
                      index >= 0,
                      index < self.remoteLogExpectedChunks,
                      let base64 = object["data"] as? String,
                      let chunk = Data(base64Encoded: base64) else {
                    self.isRemoteLogTransferInProgress = false
                    self.log("[RemoteLog] decode failed")
                    return
                }
                self.remoteLogChunks[index] = chunk
                self.log("[RemoteLog] chunk index=\(index)")

            case "logEnd":
                if object["empty"] as? Bool == true {
                    self.resetRemoteLogTransfer()
                    self.remoteLogText = "Sony 暂无日志"
                    self.remoteLogCopyStatus = ""
                    self.isRemoteLogTransferInProgress = false
                    self.log("[RemoteLog] decode success lines=0")
                } else {
                    self.finishRemoteLogTransfer()
                }

            case "mediaFieldDumpStart":
                let size = Self.intValue(object["size"])
                let chunks = Self.intValue(object["chunks"])
                guard size > 0, chunks > 0 else {
                    self.failMediaFieldDump("invalid start")
                    return
                }
                self.resetMediaFieldDumpTransfer()
                self.mediaFieldDumpExpectedSize = size
                self.mediaFieldDumpExpectedChunks = chunks
                self.mediaFieldDumpText = ""
                self.mediaFieldDumpCopyStatus = ""
                self.isMediaFieldDumpReceiving = true
                self.mediaFieldDumpProgressText = "Media dump receiving..."
                self.log("[MediaDump] start chunks=\(chunks)")

            case "mediaFieldDumpChunk":
                let index = Self.intValue(object["index"])
                guard self.mediaFieldDumpExpectedChunks > 0,
                      index >= 0,
                      index < self.mediaFieldDumpExpectedChunks,
                      let base64 = object["data"] as? String,
                      let chunk = Data(base64Encoded: base64) else {
                    self.failMediaFieldDump("invalid chunk index=\(index)")
                    return
                }
                self.mediaFieldDumpChunks[index] = chunk
                self.mediaFieldDumpProgressText =
                    "Receiving chunk \(self.mediaFieldDumpChunks.count) / " +
                    "\(self.mediaFieldDumpExpectedChunks)"
                self.log("[MediaDump] chunk index=\(index)")

            case "mediaFieldDumpEnd":
                self.log("[MediaDump] end")
                self.finishMediaFieldDumpTransfer()

            case "mediaFieldDumpError":
                let message = object["message"] as? String ?? "unknown error"
                self.mediaFieldDumpText = "Media field dump failed: \(message)"
                self.failMediaFieldDump(message)

            case "playHistoryPage", "playHistorySince", "playStats":
                self.handleHistoryPayload(object)

            case "historyPayloadStart":
                self.handleHistoryPayloadStart(object)

            case "historyPayloadChunk":
                self.handleHistoryPayloadChunk(object)

            case "historyPayloadEnd":
                self.handleHistoryPayloadEnd(object)

            case "playHistoryError":
                let requestId = object["requestId"] as? String ?? ""
                guard let kind = self.pendingHistoryRequests[requestId] else { return }
                if let response = object["responseType"] as? String {
                    switch kind {
                    case .since: guard response == "playHistorySince" else { return }
                    case .head, .page: guard response == "playHistoryPage" else { return }
                    case .stats: guard response == "playStats" else { return }
                    }
                }
                let message = object["message"] as? String ?? "unknown"
                self.failHistoryRequest(requestId, reason: message)

            default:
                self.log("[Status] unsupported type=\(type)")
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private func observeV3StatusMetadata(_ object: [String: Any], type: String) {
        guard negotiatedV3Features.contains(.statusMetaV1),
              let metadata = BLEProtocolV3Parser.statusMetadata(from: object) else {
            return
        }

        let previousSession = serverSessionId
        let observation = eventSequenceDiagnostics.observe(metadata)
        if previousSession != metadata.sessionId { serverSessionId = metadata.sessionId }
        switch observation {
        case .first, .inOrder:
            break
        case .newSession:
            log(
                "[BLE-V3] session changed previous=\(previousSession) " +
                    "current=\(metadata.sessionId) type=\(type)"
            )
        case .duplicate:
            log("[BLE-V3] duplicate event sid=\(metadata.sessionId) es=\(metadata.eventSequence) type=\(type)")
        case let .gap(missing):
            log(
                "[BLE-V3] event gap sid=\(metadata.sessionId) " +
                    "es=\(metadata.eventSequence) missing=\(missing) type=\(type)"
            )
        case .outOfOrder:
            log(
                "[BLE-V3] out-of-order event sid=\(metadata.sessionId) " +
                    "es=\(metadata.eventSequence) last=\(lastServerEventSequence) type=\(type)"
            )
        }
    }

    private func handleStructuredCommandError(_ object: [String: Any]) {
        guard negotiatedV3Features.contains(.structuredErrorV1) else {
            log("[BLE-V3] commandError ignored because capability was not negotiated")
            return
        }
        guard let payload = BLEProtocolV3Parser.commandError(from: object) else {
            log("[BLE-V3] malformed commandError ignored")
            return
        }
        guard isCurrentV3MediaPayload(
            trackId: payload.trackId,
            generation: payload.generation
        ) else {
            log(
                "[BLE-V3] stale commandError ignored cmd=\(payload.command) " +
                    "trackId=\(payload.trackId ?? "-") generation=\(payload.generation ?? -1)"
            )
            return
        }

        let correlatedCommand: String = {
            guard let sequence = payload.sequence else { return payload.command }
            if let command = commandWriteInflight.first(where: { $0.seq == sequence })?.cmd {
                return command
            }
            if let command = pendingCommandWrites.first(where: { $0.seq == sequence })?.cmd {
                return command
            }
            return payload.command
        }()
        let retryText = payload.retryable
            ? "，可重试\(payload.retryAfterMs.map { "（\($0)ms 后）" } ?? "")"
            : ""
        lastCommandErrorSummary = "\(correlatedCommand)：\(payload.code)\(retryText)"
        if floatingPlaybackTargetPolicy.receiveCommandError(
            payload, connectionEpoch: connectionTransportEpoch, serverSessionID: serverSessionId
        ) {
            syncFloatingPlaybackControlState()
        }
        if let sequence = payload.sequence {
            if let requestId = historyRequestSequences.first(where: { $0.value == sequence })?.key {
                failHistoryRequest(requestId, reason: payload.code)
            }
            if lyricDiagnosticRequestSequence == sequence {
                finishLyricDiagnosticRequest(error: "诊断暂不可用，请确认连接后重试")
            }
        }
        log(
            "[BLE-V3] commandError seq=\(payload.sequence.map { String($0) } ?? "-") " +
                "cmd=\(correlatedCommand) domain=\(payload.domain.rawValue) " +
                "code=\(payload.code) retryable=\(payload.retryable) " +
                "retryAfterMs=\(payload.retryAfterMs ?? -1)"
        )

        switch payload.domain {
        case .lyrics:
            mediaLoadingState.lyric = .failed(reason: payload.code)
        case .artwork:
            mediaLoadingState.artwork = .failed(reason: payload.code)
        case .protocol, .history, .connection, .unknown:
            break
        }
    }

    private func handleNegotiatedMediaLoadState(_ object: [String: Any]) {
        guard negotiatedV3Features.contains(.mediaLoadStateV1) else {
            log("[BLE-V3] mediaLoadState ignored because capability was not negotiated")
            return
        }
        guard let payload = BLEProtocolV3Parser.mediaLoadState(from: object) else {
            log("[BLE-V3] malformed mediaLoadState ignored")
            return
        }
        guard isCurrentV3MediaPayload(
            trackId: payload.trackId,
            generation: payload.generation
        ) else {
            log(
                "[BLE-V3] stale mediaLoadState ignored resource=\(payload.resource.rawValue) " +
                    "trackId=\(payload.trackId) generation=\(payload.generation ?? -1)"
            )
            return
        }
        guard lastMediaLoadStateKeyByResource[payload.resource] != payload.deduplicationKey else {
            log("[BLE-V3] duplicate mediaLoadState ignored key=\(payload.deduplicationKey)")
            return
        }
        lastMediaLoadStateKeyByResource[payload.resource] = payload.deduplicationKey

        switch payload.resource {
        case .lyrics:
            switch payload.stage {
            case .waiting, .preparing:
                mediaLoadingState.lyric = .waitingQqQrc
            case .transferring:
                if fullLyrics.isEmpty {
                    mediaLoadingState.lyric = .fullLyrics(received: 0, expected: 0)
                }
            case .ready:
                let lineCount = fullLyrics.count
                mediaLoadingState.lyric = lineCount > 0
                    ? .ready(lineCount: lineCount)
                    : .windowReady(lineCount: 0)
            case .unavailable, .failed:
                mediaLoadingState.lyric = .failed(reason: payload.reason)
            }
        case .artwork:
            switch payload.stage {
            case .waiting, .preparing, .transferring:
                if artworkDisplayQuality == .placeholder {
                    mediaLoadingState.artwork = .preview(received: 0, expected: 0)
                }
            case .ready:
                mediaLoadingState.artwork = artworkDisplayQuality == .hq
                    ? .hqReady
                    : .previewReady
            case .unavailable, .failed:
                mediaLoadingState.artwork = .failed(reason: payload.reason)
            }
        }
        log(
            "[BLE-V3] mediaLoadState resource=\(payload.resource.rawValue) " +
                "stage=\(payload.stage.rawValue) reason=\(payload.reason) " +
                "trackId=\(payload.trackId) generation=\(payload.generation ?? -1)"
        )
    }

    private func isCurrentV3MediaPayload(trackId: String?, generation: Int64?) -> Bool {
        if let trackId, !trackId.isEmpty,
           !isSameTrackId(incoming: trackId, current: currentTrackID) {
            return false
        }
        if let generation, generation > 0,
           currentTrackGeneration > 0,
           generation != currentTrackGeneration {
            return false
        }
        return true
    }

    private func handleHistoryPayloadStart(_ object: [String: Any]) {
        let requestId = object["requestId"] as? String ?? ""
        let responseType = object["responseType"] as? String ?? ""
        let size = Self.intValue(object["size"])
        let chunks = Self.intValue(object["chunks"])
        guard pendingHistoryRequests[requestId] != nil else { return }
        if let old = historyPayloads[requestId] {
            if old.responseType != responseType || old.expectedSize != size || old.expectedChunks != chunks {
                failHistoryRequest(requestId, reason: "历史分包头冲突")
            }
            return
        }
        guard !responseType.isEmpty, (1...1_048_576).contains(size), (1...65_536).contains(chunks) else {
            log("[HistorySync] invalid payload start")
            failHistoryRequest(requestId, reason: "无效的历史分包信息")
            return
        }
        historyPayloads[requestId] = HistoryPayloadAssembly(
            responseType: responseType,
            expectedSize: size,
            expectedChunks: chunks
        )
        log("[HistorySync] payload start requestId=\(requestId) chunks=\(chunks)")
    }

    private func handleHistoryPayloadChunk(_ object: [String: Any]) {
        let requestId = object["requestId"] as? String ?? ""
        let index = Self.intValue(object["index"])
        guard var assembly = historyPayloads[requestId],
              index >= 0,
              index < assembly.expectedChunks,
              let base64 = object["data"] as? String,
              let chunk = Data(base64Encoded: base64) else {
            log("[HistorySync] invalid payload chunk requestId=\(requestId) index=\(index)")
            failHistoryRequest(requestId, reason: "无效的历史分包")
            return
        }
        if let previous = assembly.chunks[index] {
            if previous != chunk { failHistoryRequest(requestId, reason: "历史分包内容冲突") }
            return
        }
        guard !chunk.isEmpty, assembly.receivedBytes + chunk.count <= assembly.expectedSize else {
            failHistoryRequest(requestId, reason: "历史分包长度异常")
            return
        }
        assembly.receivedBytes += chunk.count
        assembly.chunks[index] = chunk
        historyPayloads[requestId] = assembly
    }

    private func handleHistoryPayloadEnd(_ object: [String: Any]) {
        let requestId = object["requestId"] as? String ?? ""
        guard let assembly = historyPayloads.removeValue(forKey: requestId),
              object["responseType"] == nil || object["responseType"] as? String == assembly.responseType,
              assembly.chunks.count == assembly.expectedChunks else {
            log("[HistorySync] payload end missing chunks requestId=\(requestId)")
            failHistoryRequest(requestId, reason: "历史分包不完整，请重试")
            return
        }
        let token = historyTransferToken
        protocolDecodeQueue.async { [weak self] in
            guard let self else { return }
            let signpost = AppPerformanceLog.protocolSignposter.beginInterval("History Payload Decode")
            var data = Data()
            data.reserveCapacity(assembly.expectedSize)
            for index in 0..<assembly.expectedChunks {
                guard let chunk = assembly.chunks[index] else {
                    AppPerformanceLog.protocolSignposter.endInterval("History Payload Decode", signpost)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.historyTransferToken == token else { return }
                        self.failHistoryRequest(requestId, reason: "历史分包不完整，请重试")
                    }
                    return
                }
                data.append(chunk)
            }
            let decoded = data.count == assembly.expectedSize
                ? (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
                : nil
            AppPerformanceLog.protocolSignposter.endInterval("History Payload Decode", signpost)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.historyTransferToken == token,
                      self.pendingHistoryRequests[requestId] != nil else { return }
                guard let decoded,
                      decoded["requestId"] as? String == requestId,
                      decoded["type"] as? String == assembly.responseType else {
                    self.log("[HistorySync] payload decode failed requestId=\(requestId)")
                    self.failHistoryRequest(requestId, reason: "历史数据解析失败，请重试")
                    return
                }
                self.log("[HistorySync] payload decoded requestId=\(requestId) bytes=\(data.count)")
                self.handleHistoryPayload(decoded)
            }
        }
    }

    private func handleHistoryPayload(_ object: [String: Any]) {
        let type = object["type"] as? String ?? ""
        let requestId = object["requestId"] as? String ?? ""
        guard let kind = pendingHistoryRequests[requestId] else { return }
        let expectedType: String
        switch kind {
        case .since: expectedType = "playHistorySince"
        case .head, .page: expectedType = "playHistoryPage"
        case .stats: expectedType = "playStats"
        }
        guard type == expectedType else {
            failHistoryRequest(requestId, reason: "历史响应类型不匹配")
            return
        }
        let token = historyTransferToken
        switch type {
        case "playHistoryPage", "playHistorySince":
            let sessions = decodeHistorySessions(object["items"] as? [[String: Any]] ?? [])
            historyLoadRevision &+= 1
            if case .head = kind {
                let ids = sessions.map(\.sessionId)
                let next = object["nextBeforeSessionId"]
                guard let items = object["items"] as? [[String: Any]], items.count == ids.count,
                      ids.count <= 20, zip(ids, ids.dropFirst()).allSatisfy({ $0 > $1 }),
                      let more = object["hasMore"] as? Bool,
                      ids.isEmpty ? (!more && (next == nil || next is NSNull))
                                  : Self.int64Value(next) == ids.last else {
                    failHistoryRequest(requestId, reason: "历史预览游标异常")
                    return
                }
                _ = removeHistoryRequest(requestId)
                latestPreview = sessions
                coldCommitted = []
                playbackHistorySessions = sessions
                if historyTransferToken == token {
                    requestPlaybackHistorySince(afterSessionId: lastSyncedHistorySessionId)
                }
                return
            }
            if case .page = kind {
                guard let before = olderHistoryCursor,
                      let items = object["items"] as? [[String: Any]],
                      items.count == sessions.count,
                      sessions.allSatisfy({ $0.sessionId < before }),
                      Set(sessions.map(\.sessionId)).count == sessions.count,
                      !(object["hasMore"] as? Bool == true && sessions.isEmpty) else {
                    failHistoryRequest(requestId, reason: "历史分页游标未推进")
                    return
                }
                let next = sessions.map(\.sessionId).min()
                if let supplied = object["nextBeforeSessionId"], !(supplied is NSNull),
                   Self.int64Value(supplied) != next {
                    failHistoryRequest(requestId, reason: "历史分页游标不匹配")
                    return
                }
                // Keep an independent, bounded browsing window. The disk cache retains recent rows.
                let older = sessions.sorted { $0.sessionId > $1.sessionId }
                playbackHistorySessions = Array((playbackHistorySessions + older).suffix(PlaybackHistoryStore.maxSessions))
                olderHistoryCursor = next ?? before
                hasOlderHistory = (object["hasMore"] as? Bool ?? !older.isEmpty) && !older.isEmpty
                _ = removeHistoryRequest(requestId)
                isLoadingMoreHistory = false
                playbackHistoryStatus = older.isEmpty ? "没有更多历史" : "已加载更多"
                return
            }
            let last = Self.int64Value(object["lastSessionId"])
            let more = object["hasMore"] as? Bool == true
            guard let items = object["items"] as? [[String: Any]], items.count == sessions.count,
                  sessions.count <= 20, Set(sessions.map { $0.sessionId }).count == sessions.count,
                  sessions.allSatisfy({ $0.sessionId > historySinceCursor }),
                  last == (sessions.map(\.sessionId).max() ?? historySinceCursor),
                  !more || last > historySinceCursor else {
                failHistoryRequest(requestId, reason: "历史同步游标异常")
                return
            }
            // Keep the durable cursor at the previous checkpoint until the batch is on disk.
            for row in sessions where row.endedAt == nil {
                earliestOpenSession = min(earliestOpenSession ?? row.sessionId, row.sessionId)
            }
            pendingHistoryBatch.append(contentsOf: sessions)
            if more && pendingHistoryBatch.count < 200 {
                _ = removeHistoryRequest(requestId)
                requestPlaybackHistorySince(afterSessionId: last)
                return
            }
            _ = removeHistoryRequest(requestId)
            commitHistoryBatch(next: last, finalPage: !more) { [weak self] ok, count in
                guard let self, self.historyTransferToken == token else { return }
                guard ok else {
                    self.isPlaybackHistorySyncing = false
                    self.refreshStatsAfterHistorySync = false
                    return
                }
                if more {
                    self.requestPlaybackHistorySince(afterSessionId: last)
                } else {
                    self.isPlaybackHistorySyncing = false
                    self.playbackHistoryStatus = count == 0 ? "已是最新" : "同步完成"
                    if self.refreshStatsAfterHistorySync {
                        self.refreshStatsAfterHistorySync = false
                        self.refreshPlaybackStats()
                    }
                }
            }

        case "playStats":
            guard let stats = decodePlaybackStats(object) else {
                failHistoryRequest(requestId, reason: "统计解析失败")
                return
            }
            playbackStats[stats.range] = stats
            PlaybackHistoryStore.shared.saveStats(stats)
            _ = removeHistoryRequest(requestId)
            playbackHistoryStatus = "统计已更新"
            log("[HistorySync] stats updated range=\(stats.range)")
            requestNextPlaybackStats()

        default:
            log("[HistorySync] unsupported payload type=\(type)")
        }
    }

    // Only complete pages enter this buffer. The durable cursor can trail the wire
    // cursor while an open session is still accumulating playback time.
    private func commitHistoryBatch(next: Int64? = nil, finalPage: Bool = false, completion: ((Bool, Int) -> Void)? = nil) {
        guard !historyCommitPending, next != nil || !pendingHistoryBatch.isEmpty else { return }
        let rows = pendingHistoryBatch
        pendingHistoryBatch.removeAll()
        let end = next ?? historySinceCursor
        let checkpoint = min(end, earliestOpenSession.map { $0 - 1 } ?? end)
        historyCommitPending = true
        let finish: ([PlaybackHistorySession]?) -> Void = { [weak self] merged in
            DispatchQueue.main.async {
                guard let self else { return }
                self.historyCommitPending = false
                guard self.historyPhase != .clearing else { return }
                if let merged {
                    self.lastSyncedHistorySessionId = checkpoint
                    if self.olderHistoryCursor != nil {
                        // Keep the user's older-page anchor. Reopening history loads the new head.
                        let current = Dictionary(uniqueKeysWithValues: merged.map { ($0.sessionId, $0) })
                        self.playbackHistorySessions = self.playbackHistorySessions.map { current[$0.sessionId] ?? $0 }
                    } else if self.coldCommitted != nil && !finalPage {
                        self.coldCommitted = merged
                        let ids = Set(merged.map(\.sessionId))
                        let extra = self.latestPreview.filter { !ids.contains($0.sessionId) }
                        self.playbackHistorySessions = Array((merged + extra)
                            .sorted { $0.sessionId > $1.sessionId }.prefix(PlaybackHistoryStore.maxSessions))
                    } else {
                        self.coldCommitted = nil
                        self.latestPreview.removeAll()
                        self.playbackHistorySessions = merged
                    }
                    if self.olderHistoryCursor == nil { self.hasOlderHistory = true }
                } else {
                    self.discardHistoryPreview()
                    self.playbackHistoryStatus = "历史缓存写入失败，请重试"
                }
                completion?(merged != nil, rows.count)
                self.resumeHistoryIfNeeded()
            }
        }
        PlaybackHistoryStore.shared.mergeSessions(rows, checkpoint: checkpoint,
            onFailure: { finish(nil) }, completion: { finish($0) })
    }

    private func decodeHistorySessions(_ items: [[String: Any]]) -> [PlaybackHistorySession] {
        items.compactMap { item in
            let sessionId = Self.int64Value(item["sessionId"])
            guard sessionId > 0 else { return nil }
            return PlaybackHistorySession(
                sessionId: sessionId,
                trackKey: item["trackKey"] as? String ?? "",
                title: item["title"] as? String ?? "",
                artist: item["artist"] as? String ?? "",
                album: item["album"] as? String ?? "",
                artworkId: item["artworkId"] as? String,
                startedAt: Self.int64Value(item["startedAt"]),
                endedAt: Self.optionalInt64Value(item["endedAt"]),
                listenedMs: Self.int64Value(item["listenedMs"]),
                durationMs: Self.int64Value(item["durationMs"]),
                completed: item["completed"] as? Bool ?? false,
                skipped: item["skipped"] as? Bool ?? false,
                countedPlay: item["countedPlay"] as? Bool ?? false
            )
        }
    }

    private func decodePlaybackStats(_ object: [String: Any]) -> PlaybackStatsSnapshot? {
        guard let range = object["range"] as? String else { return nil }
        return PlaybackStatsSnapshot(
            range: range,
            rangeStart: Self.int64Value(object["rangeStart"]),
            rangeEnd: Self.int64Value(object["rangeEnd"]),
            totalListenMs: Self.int64Value(object["totalListenMs"]),
            playCount: Self.intValue(object["playCount"]),
            uniqueTrackCount: Self.intValue(object["uniqueTrackCount"]),
            completedCount: Self.intValue(object["completedCount"]),
            skippedCount: Self.intValue(object["skippedCount"]),
            completionRate: Self.doubleValue(object["completionRate"]),
            skipRate: Self.doubleValue(object["skipRate"]),
            topTracks: decodeTopTracks(object["topTracks"] as? [[String: Any]] ?? []),
            topArtists: decodeTopArtists(object["topArtists"] as? [[String: Any]] ?? []),
            dailyTrend: decodeDailyTrend(object["dailyTrend"] as? [[String: Any]] ?? [])
        )
    }

    private func applyTrackInfo(_ object: [String: Any]) {
        let newTitle = object["title"] as? String ?? "-"
        let newArtist = object["artist"] as? String ?? "-"
        let newAlbum = object["album"] as? String ?? "-"
        let trackID = object["trackId"] as? String ?? ""
        let generation = Self.optionalInt64Value(object["generation"]) ?? 0

        // An empty trackId is Sony's explicit "QQ Music has no active media
        // session" response. Never retain the preceding track here: doing so
        // makes subsequent lyric/art requests target an already-stale ID.
        guard !trackID.isEmpty else {
            clearNowPlayingForNoActiveTrack()
            return
        }

        let generationDecision = TrackIdentityGenerationPolicy.decision(
            currentTrackId: currentTrackID,
            currentGeneration: currentTrackGeneration,
            currentSessionId: currentTrackGenerationSessionId,
            incomingTrackId: trackID,
            incomingGeneration: generation,
            incomingSessionId: serverSessionId
        )
        switch generationDecision {
        case .rejectStale, .rejectConflict:
            let reason = generationDecision == .rejectStale
                ? "stale_generation"
                : "generation_track_conflict"
            RealtimeTraceStore.shared.record(
                stage: "trackIdentityRejected",
                trackId: trackID,
                generation: generation,
                payloadType: "trackInfo",
                result: "rejected",
                reason: reason
            )
            log(
                "[TrackInfo] rejected reason=\(reason) " +
                    "incomingGeneration=\(generation) currentGeneration=\(currentTrackGeneration)"
            )
            return
        case .accept, .acceptSessionReset:
            break
        }

        let trackChanged = newTitle != title ||
            newArtist != artist ||
            newAlbum != album ||
            (!trackID.isEmpty && trackID != currentTrackID) ||
            (generation > 0 && currentTrackGeneration > 0 && generation != currentTrackGeneration)
        if trackChanged {
            lastLiveActivityLyricTrackID = ""
            lastLiveActivityLyricLineIndex = Int.min
            lastLiveActivityLyricText = ""
            lastLiveActivityLyricsKey = nil
            lyricsConfirmedTrackID = ""
            cancelFloatingLyricsPlaybackIntent()
            floatingPlaybackTargetPolicy.clear()
            syncFloatingPlaybackControlState()
            playbackStateRefreshWorkItem?.cancel()
            playbackStateRefreshWorkItem = nil
            resetCurrentWordFence()
            setCurrentWord(line: -1, word: -1, text: "")
            if isSeeking { playhead = Playhead(positionMs) }
            fullLyricsTrackId = ""
            isFullLyricsCurrent = false
            currentLyricsCacheRecord = nil
            fullLyricsCacheValidationRetryTrackIDs.removeAll()
            fullLyricsBinaryFallbackTrackIDs.removeAll()
            fullLyricsBinaryRetryCounts.removeAll()
            resetFullLyricsTransfer()
            lyricWindowTransfer = nil
            requestedLyricWindowTrackIDs.removeAll()
            fullLyricsUnavailableTrackIDs.removeAll()
            fullLyricsDelayedRetryTrackIDs.removeAll()
            fullLyricsOptionalRefreshTrackIDs.removeAll()
            invalidateLyricsIdentity()
            lyricDiagnostic = nil
            finishLyricDiagnosticRequest()
            lyricDiagnosticLastUpdatedAt = nil
            mediaLoadingState.lyric = .waitingQqQrc
            mediaLoadingState.artwork = .preview(received: 0, expected: 0)
            log("[Lyrics-iOS] keep previous lyrics until new chunks")
        }
        title = newTitle
        artist = newArtist
        album = newAlbum
        if !trackID.isEmpty {
            currentTrackID = trackID
            currentTrackGeneration = generation
            if !serverSessionId.isEmpty, serverSessionId != "-" {
                currentTrackGenerationSessionId = serverSessionId
            }
            let acceptedMonoMs = monotonicTimeMs()
            let handoff = trackChanged
                ? realtimeHandoffCorrelation.acceptTrack(
                    trackId: trackID,
                    generation: generation,
                    monoMs: acceptedMonoMs
                )
                : realtimeHandoffCorrelation.context(for: trackID)
            RealtimeTraceStore.shared.record(
                stage: "trackIdentityAccepted",
                monoMs: acceptedMonoMs,
                trackId: trackID,
                generation: generation,
                payloadType: "trackInfo",
                result: trackChanged ? "changed" : "refreshed",
                handoffId: handoff?.handoffId,
                triggerType: handoff?.triggerType.rawValue
            )
            isShowingLastNowPlayingSnapshot = false
            // A restored LastNowPlayingSnapshot can make the first authoritative
            // trackInfo look like a same-track refresh. The snapshot contains
            // display lyrics but not the cache-validation descriptor, so load
            // the exact cache entry whenever that descriptor source is absent.
            if trackChanged || currentFullLyricsCacheEntry?.trackId != trackID {
                restoreFullLyricsCacheIfAvailable(
                    trackID: trackID,
                    title: newTitle,
                    artist: newArtist
                )
            }
            let nowMs = currentTimeMs()
            lyricTraceTrackInfoAtMs[trackID] = nowMs
            log(
                "[LyricTrace-iOS] id=\(trackID) stage=trackInfoReceived " +
                    "title=\(newTitle.prefix(32)) artist=\(newArtist.prefix(32)) t=\(nowMs)"
            )
            albumArtReceiver.handleIdentity(id: trackID)
            if serverSupportsLyricWindow {
                requestLyricWindow(trackID: trackID)
            }
            requestFullLyricsIfNeeded(after: isInStartupLoadWindow() ? 0.9 : 0.25)
        }
        log("[TrackInfo] updated title=\(title) artist=\(artist)")
        updateLiveActivity(
            force: trackChanged,
            reason: trackChanged ? "trackInfo" : "trackInfoRefresh"
        )
        scheduleLastNowPlayingSnapshotSave(reason: "trackInfo", force: true)
    }

    private func clearNowPlayingForNoActiveTrack() {
        let hadTrack = !currentTrackID.isEmpty ||
            title != "-" ||
            artist != "-" ||
            album != "-" ||
            !fullLyrics.isEmpty ||
            albumArtReceiver.currentAlbumArtID.isEmpty == false
        guard hadTrack else { return }

        resetFullLyricsTransfer()
        currentLyricsCacheRecord = nil
        fullLyricsCacheValidationRetryTrackIDs.removeAll()
        fullLyricsBinaryFallbackTrackIDs.removeAll()
        fullLyricsBinaryRetryCounts.removeAll()
        fullLyricsBinaryTransfer = nil
        lyricWindowTransfer = nil
        requestedLyricWindowTrackIDs.removeAll()
        fullLyricsUnavailableTrackIDs.removeAll()
        fullLyricsDelayedRetryTrackIDs.removeAll()
        fullLyricsOptionalRefreshTrackIDs.removeAll()
        invalidateLyricsIdentity()
        lyricTraceFullLyricsRequestAtMs.removeAll()
        lyricTraceFullLyricsStartAtMs.removeAll()
        lyricTraceFirstPlaybackLyricAtMs.removeAll()

        currentTrackID = ""
        currentTrackGeneration = 0
        currentTrackGenerationSessionId = ""
        title = "-"
        artist = "-"
        album = "-"
        setCurrentWord(line: -1, word: -1, text: "")
        fullLyrics = []
        fullLyricsTrackId = ""
        isFullLyricsCurrent = false
        lyricDiagnostic = nil
        finishLyricDiagnosticRequest()
        lyricDiagnosticLastUpdatedAt = nil
        isPlaying = false
        updateProgressTimerState()
        playhead = Playhead(0)
        durationMs = 0
        basePlaybackPositionMs = 0
        resetCurrentWordFence()
        isShowingLastNowPlayingSnapshot = false
        mediaLoadingState = MediaLoadingState()
        LastNowPlayingSnapshotStore.shared.clear()
        albumArtReceiver.clearCurrentIdentity(reason: "no active QQ track")
        log("[TrackInfo] cleared stale now-playing state reason=no active QQ track")
        updateLiveActivity(force: true, reason: "noActiveTrack")
    }

    private func updateLiveActivity(force: Bool, reason: String,
                                    presentation suppliedPresentation: LyricsPresentationSnapshot? = nil) {
        if reason == "seek" || reason == "playState" { lyricsTimelineRevision &+= 1 }
        let presentation = suppliedPresentation ?? makeLyricsPresentationSnapshot()
        if preferences.floatingLyricsEnabled {
            Task { @MainActor [weak self] in
                guard let self, self.preferences.floatingLyricsEnabled else { return }
                LyricsPictureInPictureController.shared.update(self.makeLyricsPresentationSnapshot())
            }
        }
        if force {
            pendingLiveActivityUpdateWorkItem?.cancel()
            pendingLiveActivityUpdateWorkItem = nil
        } else {
            let minimumInterval = minimumLiveActivityUpdateInterval
            let elapsed = Date().timeIntervalSince(lastLiveActivityRequestAt)
            if elapsed < minimumInterval {
                pendingLiveActivityUpdateWorkItem?.cancel()
                let workItem = DispatchWorkItem { [weak self] in
                    self?.pendingLiveActivityUpdateWorkItem = nil
                    self?.updateLiveActivity(force: false, reason: "coalesced:\(reason)")
                }
                pendingLiveActivityUpdateWorkItem = workItem
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + max(0.05, minimumInterval - elapsed),
                    execute: workItem
                )
                return
            }
        }
        let snapshotTitle = title
        let snapshotArtist = artist
        let snapshotIsPlaying = isPlaying
        let snapshotPositionMs = displayPositionMs
        let snapshotDurationMs = durationMs
        let snapshotTrackID = currentTrackID
        let snapshotArtworkKey = currentLiveArtworkKey
        let snapshotArtworkRevision = currentLiveArtworkRevision
        let snapshotConnectionState = liveActivityConnectionState
        let snapshotGeneration = currentTrackGeneration
        lastLiveActivityRequestAt = Date()
        lastLiveActivityRequestTrackID = snapshotTrackID
        let backgroundTask = BoundedBackgroundTask(name: "Live Activity publication")

        Task { @MainActor in
            defer { backgroundTask.end() }
            guard self.currentTrackID == snapshotTrackID,
                  self.currentTrackGeneration == snapshotGeneration,
                  self.lyricsPresentationRevision == presentation.revision else { return }
            (self.liveActivityPublisher ?? LiveActivityManager.shared).update(
                title: snapshotTitle,
                artist: snapshotArtist,
                lyric: presentation.displayText,
                lyricLineIndex: presentation.lineIndex,
                isPlaying: snapshotIsPlaying,
                positionMs: snapshotPositionMs,
                durationMs: snapshotDurationMs,
                trackId: snapshotTrackID,
                artworkKey: snapshotArtworkKey,
                artworkRevision: snapshotArtworkRevision,
                connectionState: snapshotConnectionState,
                appState: self.appLifecycleState,
                reason: reason,
                force: force,
                logger: { [weak self] message in
                    self?.log(message)
                }
            )
        }
    }

    private var minimumLiveActivityUpdateInterval: TimeInterval {
        switch preferences.playbackPerformanceMode {
        case .smooth:
            return 0.4
        case .automatic:
            return appLifecycleState == "active" ? 0.8 : 1.8
        case .powerSaving:
            return appLifecycleState == "active" ? 2.0 : 4.0
        }
    }

    private func updateLiveActivityForCurrentLyricIfNeeded(reason: String) -> Bool {
        let presentation = makeLyricsPresentationSnapshot()
        guard presentation.key != lastLiveActivityLyricsKey else {
            if reason == "currentWord" { logLiveActivityCurrentWordSkipped() }
            return false
        }
        let resolved = resolveCurrentLyric(
            positionMs: displayPositionMs,
            fullLyrics: fullLyrics,
            playbackStateLyric: lyric
        )
        lastLiveActivityLyricTrackID = resolved.trackId
        lastLiveActivityLyricLineIndex = resolved.lineIndex
        lastLiveActivityLyricText = resolved.text
        lastLiveActivityLyricsKey = presentation.key
        log(
            "[Lyrics-Live] presentation changed trackId=\(presentation.trackID) " +
                "appState=\(appLifecycleState) status=\(presentation.status.rawValue) " +
                "index=\(presentation.lineIndex) text=\(presentation.displayText)"
        )
        log(
            "[Lyrics-Live] source=\(resolved.source) " +
                "rawPositionMs=\(displayPositionMs) " +
                "effectivePositionMs=\(karaokePositionMs(rawPositionMs: displayPositionMs)) " +
                "reason=\(reason)"
        )
        updateLiveActivity(force: false, reason: "lyricChanged", presentation: presentation)
        return true
    }

    private func logLiveActivityCurrentWordSkipped() {
        let nowMs = currentTimeMs()
        guard nowMs - lastLiveActivityCurrentWordSkipLogAtMs >= 5_000 else { return }
        lastLiveActivityCurrentWordSkipLogAtMs = nowMs
        let resolved = resolveCurrentLyric(
            positionMs: displayPositionMs, fullLyrics: fullLyrics, playbackStateLyric: lyric
        )
        let throttleMs = appLifecycleState == "active" ? 1_000 : 1_800
        log(
            "[LiveActivityPerf] currentWord same-line skipped " +
                "trackId=\(resolved.trackId) lineIndex=\(resolved.lineIndex) " +
                "appState=\(appLifecycleState) throttleMs=\(throttleMs)"
        )
    }

    private func shouldRequestLiveActivityProgressUpdate(oldPositionMs: Int64) -> Bool {
        let now = Date()
        if currentTrackID != lastLiveActivityRequestTrackID {
            return true
        }

        let secondsSinceLastRequest = now.timeIntervalSince(lastLiveActivityRequestAt)
        let sonyJumpMs = abs(positionMs - oldPositionMs)
        if sonyJumpMs > 2_500, secondsSinceLastRequest >= 3 {
            log("[LiveActivityPerf] progress request reason=drift sonyJumpMs=\(sonyJumpMs)")
            return true
        }

        let progressInterval: TimeInterval
        switch preferences.playbackPerformanceMode {
        case .smooth:
            progressInterval = 10
        case .automatic:
            progressInterval = 15
        case .powerSaving:
            progressInterval = 30
        }
        if secondsSinceLastRequest >= progressInterval {
            log("[LiveActivityPerf] progress request reason=interval")
            return true
        }

        return false
    }

    private var liveActivityConnectionState: String {
        switch connectionDisplayState {
        case ConnectionDisplayState.connected.rawValue:
            return "connected"
        case ConnectionDisplayState.reconnecting.rawValue:
            return "reconnecting"
        default:
            return "disconnected"
        }
    }

    private func currentLyricIndex(lines: [LyricLine], positionMs: Int64) -> Int? {
        guard !lines.isEmpty else { return nil }
        if positionMs < lines[0].timeMs {
            return 0
        }

        var low = 0
        var high = lines.count - 1
        var result = 0
        while low <= high {
            let mid = (low + high) / 2
            if lines[mid].timeMs <= positionMs {
                result = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return result
    }

    private func updateLiveActivityDisconnected() {
        cancelFloatingLyricsPlaybackIntent()
        floatingPlaybackTargetPolicy.clear()
        syncFloatingPlaybackControlState()
        if preferences.floatingLyricsEnabled {
            Task { @MainActor [weak self] in
                guard let self else { return }
                LyricsPictureInPictureController.shared.update(self.makeLyricsPresentationSnapshot())
            }
        }
        let snapshotTitle = title
        let snapshotArtist = artist
        let snapshotPositionMs = displayPositionMs
        let snapshotDurationMs = durationMs
        let snapshotTrackID = currentTrackID
        let snapshotArtworkKey = currentLiveArtworkKey
        let snapshotArtworkRevision = currentLiveArtworkRevision

        Task { @MainActor in
            (self.liveActivityPublisher ?? LiveActivityManager.shared).update(
                title: snapshotTitle,
                artist: snapshotArtist,
                lyric: "连接已断开",
                lyricLineIndex: -1,
                isPlaying: false,
                positionMs: snapshotPositionMs,
                durationMs: snapshotDurationMs,
                trackId: snapshotTrackID,
                artworkKey: snapshotArtworkKey,
                artworkRevision: snapshotArtworkRevision,
                connectionState: "disconnected",
                appState: self.appLifecycleState,
                reason: "disconnect",
                force: true,
                logger: { [weak self] message in
                    self?.log(message)
                }
            )
        }
    }

    private func requestFullLyricsIfNeeded(
        force: Bool = false,
        after delay: TimeInterval = 0
    ) {
        let trackID = currentTrackID
        guard !trackID.isEmpty else { return }
        let nowMs = currentTimeMs()
        if !force,
           completedFullLyricsTrackIDs.contains(trackID) {
            return
        }
        if isFullLyricsReceiving,
           fullLyricsReceivingTrackID == trackID {
            log(
                "[FullLyrics] request skipped reason=receiving " +
                    "trackId=\(trackID) force=\(force)"
            )
            return
        }
        if requestedFullLyricsTrackIDs.contains(trackID) {
            let previousMs = fullLyricsRequestCreatedAtMs[trackID] ??
                lyricTraceFullLyricsRequestAtMs[trackID] ??
                nowMs
            let ageMs = nowMs - previousMs
            if !force || ageMs < FULL_LYRICS_REQUEST_DEDUP_WINDOW_MS {
                log(
                    "[FullLyrics] request skipped reason=dedup " +
                        "trackId=\(trackID) force=\(force) ageMs=\(ageMs)"
                )
                return
            }
        }
        requestedFullLyricsTrackIDs.insert(trackID)
        let token = UUID()
        fullLyricsRequestToken = token
        requestedValidationDescriptor = nil
        pendingFullLyricsDescriptor = nil
        fullLyricsRequestCreatedAtMs[trackID] = nowMs
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.fullLyricsRequestToken == token, self.currentTrackID == trackID,
                  self.requestedFullLyricsTrackIDs.contains(trackID), !self.isFullLyricsReceiving else { return }
            let nowMs = self.currentTimeMs()
            self.lyricTraceFullLyricsRequestAtMs[trackID] = nowMs
            var detail =
                "[LyricTrace-iOS] id=\(trackID) stage=requestFullLyrics " +
                "positionMs=\(self.displayPositionMs)"
            if let trackAt = self.lyricTraceTrackInfoAtMs[trackID] {
                detail += " sinceTrackInfoMs=\(nowMs - trackAt)"
            }
            self.log(detail)
            self.log("[LyricsPerf] request fullLyrics trackId=\(trackID)")
            let validationDescriptor: FullLyricsCacheValidationDescriptor?
            if !force,
               let entry = self.currentFullLyricsCacheEntry,
               entry.trackId == trackID,
               self.negotiatedV3Features.contains(.mediaCacheValidationV1) {
                validationDescriptor = self.currentLyricsCacheRecord?.descriptor
            } else {
                validationDescriptor = nil
            }
            var extra: [String: Any]
            if let descriptor = validationDescriptor {
                extra = [
                    "id": trackID,
                    "p": self.displayPositionMs,
                    "w": true
                ]
                descriptor.requestFields.forEach { extra[$0.key] = $0.value }
                if self.serverSupportsFullLyricsZlib,
                   !self.fullLyricsBinaryFallbackTrackIDs.contains(trackID) {
                    extra["f"] = "z"
                }
                RealtimeTraceStore.shared.record(
                    stage: "cacheValidationRequest",
                    trackId: trackID,
                    generation: self.currentTrackGeneration,
                    payloadType: "fullLyrics",
                    result: "sent"
                )
                self.log(
                    "[FullLyricsCacheValidation] request trackId=\(trackID) " +
                        "lines=\(descriptor.lineCount)"
                )
            } else {
                extra = [
                    "trackId": trackID,
                    "positionMs": self.displayPositionMs,
                    "includeWordsAroundCurrent": true
                ]
                if self.serverSupportsFullLyricsZlib,
                   !self.fullLyricsBinaryFallbackTrackIDs.contains(trackID) {
                    extra["format"] = "zlib-json-v1"
                }
            }
            self.requestedValidationDescriptor = validationDescriptor
            if !self.sendCommand(cmd: "GET_FULL_LYRICS", extra: extra) {
                self.requestedValidationDescriptor = nil
            }
            if self.requestedFullLyricsTrackIDs.contains(trackID) && !self.isFullLyricsReceiving {
                self.scheduleFullLyricsRequestStartTimeout(trackID: trackID)
            }
        }
    }

    private func scheduleFullLyricsRequestStartTimeout(trackID: String) {
        fullLyricsRequestStartTimeouts[trackID]?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self,
                  self.currentTrackID == trackID,
                  self.requestedFullLyricsTrackIDs.contains(trackID),
                  !self.isFullLyricsReceiving else {
                return
            }
            self.fullLyricsRequestStartTimeouts.removeValue(forKey: trackID)
            self.requestedFullLyricsTrackIDs.remove(trackID)
            self.requestedValidationDescriptor = nil
            self.pendingFullLyricsDescriptor = nil
            let attempts = (self.fullLyricsRequestStartRetryCounts[trackID] ?? 0) + 1
            self.fullLyricsRequestStartRetryCounts[trackID] = attempts
            guard attempts <= FULL_LYRICS_REQUEST_START_MAX_RETRIES else {
                self.log("[FullLyrics] request start timeout trackId=\(trackID), giving up")
                return
            }
            self.log("[FullLyrics] request start timeout trackId=\(trackID), retry=\(attempts)")
            self.requestFullLyricsIfNeeded(force: true, after: 0.5)
        }
        fullLyricsRequestStartTimeouts[trackID] = timeout
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .milliseconds(Int(FULL_LYRICS_REQUEST_START_TIMEOUT_MS)),
            execute: timeout
        )
    }

    private func retryFullLyricsIfLyricsBecameAvailable(
        oldLyric: String,
        newLyric: String
    ) -> Bool {
        let trackID = currentTrackID
        guard !trackID.isEmpty else { return false }
        guard fullLyrics.isEmpty else { return false }
        guard fullLyricsUnavailableTrackIDs.contains(trackID) else { return false }
        let oldText = oldLyric.trimmingCharacters(in: .whitespacesAndNewlines)
        let newText = newLyric.trimmingCharacters(in: .whitespacesAndNewlines)
        guard oldText.isEmpty, !newText.isEmpty else { return false }
        guard !fullLyricsDelayedRetryTrackIDs.contains(trackID) else {
            log("[Lyrics-iOS] retry skipped reason=already retried trackId=\(trackID)")
            return false
        }
        fullLyricsDelayedRetryTrackIDs.insert(trackID)
        log("[Lyrics-iOS] delayed lyrics became available trackId=\(trackID)")
        if serverSupportsLyricWindow {
            // The first window request commonly arrives before QQ Music has
            // finished writing its QRC file. Re-issue it as soon as the live
            // lyric proves the runtime index is ready, ahead of the bulk body.
            requestedLyricWindowTrackIDs.remove(trackID)
            requestLyricWindow(trackID: trackID)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            guard self.currentTrackID == trackID,
                  self.fullLyrics.isEmpty else { return }
            self.log("[Lyrics-iOS] retry GET_FULL_LYRICS trackId=\(trackID)")
            self.requestFullLyricsIfNeeded(force: true)
        }
        return true
    }

    private func requestLyricWindow(trackID: String) {
        guard serverProtocolVersion >= 2,
              serverSupportsLyricWindow,
              trackID == currentTrackID,
              !trackID.isEmpty,
              !requestedLyricWindowTrackIDs.contains(trackID) else { return }
        requestedLyricWindowTrackIDs.insert(trackID)
        sendCommand(
            cmd: "GET_LYRIC_WINDOW",
            extra: [
                "trackId": trackID,
                "positionMs": displayPositionMs
            ]
        )
        log("[LyricWindow-iOS] requested trackId=\(trackID)")
    }

    private func handleLyricWindowStart(_ object: [String: Any]) {
        let trackID = object["trackId"] as? String ?? ""
        let transferID = object["transferId"] as? String ?? ""
        let count = Self.intValue(object["count"])
        guard trackID == currentTrackID,
              !transferID.isEmpty,
              count > 0,
              count <= 5 else { return }
        lyricWindowTransfer = LyricWindowTransfer(
            trackId: trackID,
            transferId: transferID,
            generation: Self.int64Value(object["generation"]),
            expectedCount: count
        )
        RealtimeTraceStore.shared.record(
            stage: "lyricWindowStartReceived",
            trackId: trackID,
            generation: Self.optionalInt64Value(object["generation"]),
            transferId: transferID,
            payloadType: "lyricWindow",
            chunkCount: count,
            result: "accepted"
        )
    }

    private func handleLyricWindowChunk(_ object: [String: Any]) {
        guard var transfer = lyricWindowTransfer,
              transfer.trackId == currentTrackID,
              object["trackId"] as? String == transfer.trackId,
              object["transferId"] as? String == transfer.transferId else { return }
        let index = Self.intValue(object["index"])
        guard index >= 0 else { return }
        transfer.chunks[index] = LyricLine(
            index: index,
            timeMs: Self.int64Value(object["timeMs"]),
            durationMs: Self.int64Value(object["durationMs"]),
            text: object["text"] as? String ?? "",
            translation: nil,
            romanization: nil,
            words: []
        )
        lyricWindowTransfer = transfer
    }

    private func handleLyricWindowEnd(_ object: [String: Any]) {
        guard let transfer = lyricWindowTransfer,
              transfer.trackId == currentTrackID,
              object["trackId"] as? String == transfer.trackId,
              object["transferId"] as? String == transfer.transferId,
              Self.int64Value(object["generation"]) == transfer.generation else {
            lyricWindowTransfer = nil
            return
        }
        lyricWindowTransfer = nil
        guard !completedFullLyricsTrackIDs.contains(transfer.trackId),
              transfer.generation == 0 || currentTrackGeneration == 0 ||
              transfer.generation == currentTrackGeneration else { return }
        guard transfer.chunks.count == transfer.expectedCount else {
            log(
                "[LyricWindow-iOS] incomplete received=\(transfer.chunks.count) " +
                    "expected=\(transfer.expectedCount)"
            )
            return
        }
        publishFullLyrics(
            lines: Array(transfer.chunks.values),
            trackID: transfer.trackId,
            isFinal: false
        )
        RealtimeTraceStore.shared.record(
            stage: "lyricWindowEndReceived",
            trackId: transfer.trackId,
            generation: transfer.generation,
            transferId: transfer.transferId,
            payloadType: "lyricWindow",
            chunkCount: transfer.expectedCount,
            result: "success"
        )
        RealtimeTraceStore.shared.record(
            stage: "lyricWindowPublished",
            trackId: transfer.trackId,
            generation: transfer.generation,
            transferId: transfer.transferId,
            payloadType: "lyricWindow",
            result: "published"
        )
        mediaLoadingState.lyric = .windowReady(lineCount: transfer.chunks.count)
        log("[LyricWindow-iOS] published lines=\(transfer.chunks.count)")
    }

    private func handleFullLyricsBinaryStart(_ object: [String: Any]) {
        let trackID = object["trackId"] as? String ?? object["id"] as? String ?? ""
        guard !trackID.isEmpty, trackID == currentTrackID else {
            log(
                "[FullLyricsV2-iOS] ignored stale start trackId=\(trackID) " +
                    "current=\(currentTrackID)"
            )
            return
        }
        let transferID = object["transferId"] as? String ?? object["tid"] as? String ?? ""
        let expectedSize = Self.intValue(object["size"] ?? object["s"])
        let uncompressedSize = Self.intValue(object["uncompressedSize"] ?? object["u"])
        let chunks = Self.intValue(object["chunks"] ?? object["c"])
        let count = Self.intValue(object["count"] ?? object["n"])
        let crcText = object["crc32"] as? String ?? object["crc"] as? String ?? ""
        guard !transferID.isEmpty,
              expectedSize > 0,
              expectedSize <= 24 * 1024,
              uncompressedSize > 0,
              uncompressedSize <= 512 * 1024,
              chunks > 0,
              chunks <= 0xffff,
              count > 0,
              let crc = UInt32(crcText, radix: 16) else {
            fallbackFromFullLyricsBinary(trackID: trackID, reason: "invalid start")
            return
        }
        fullLyricsRequestStartTimeouts.removeValue(forKey: trackID)?.cancel()
        fullLyricsRequestStartRetryCounts.removeValue(forKey: trackID)
        fullLyricsTimeoutWorkItem?.cancel()
        requestedValidationDescriptor = nil
        if completedFullLyricsTrackIDs.remove(trackID) != nil { resetSecondaryDocument() }
        fullLyricsReceivingTrackID = trackID
        fullLyricsExpectedCount = count
        fullLyricsChunks.removeAll()
        fullLyricsBinaryTransfer = FullLyricsBinaryTransfer(
            trackId: trackID,
            transferId: transferID,
            generation: Self.int64Value(object["generation"] ?? object["g"]),
            expectedSize: expectedSize,
            uncompressedSize: uncompressedSize,
            expectedChunks: chunks,
            expectedLineCount: count,
            expectedCRC32: crc
        )
        RealtimeTraceStore.shared.record(
            stage: "fullLyricsStartReceived",
            trackId: trackID,
            generation: Self.optionalInt64Value(object["generation"] ?? object["g"]),
            transferId: transferID,
            payloadType: "fullLyricsBinary",
            chunkCount: chunks,
            result: "accepted"
        )
        isFullLyricsReceiving = true
        mediaLoadingState.lyric = .fullLyrics(
            received: 0,
            expected: fullLyricsExpectedCount
        )
        scheduleFullLyricsBinaryTimeout(trackID: trackID, transferID: transferID)
        log(
            "[FullLyricsV2-iOS] start transferId=\(transferID) " +
                "size=\(expectedSize) chunks=\(chunks) lines=\(count)"
        )
    }

    private func handleFullLyricsBinaryChunk(_ data: Data) {
        guard let chunk = BLEBinaryChunkCodec.decode(data, expectedMagic: 0xA2),
              chunk.kindCode == 1,
              let expected = fullLyricsBinaryTransfer?.expectedChunks,
              fullLyricsBinaryTransfer?.trackId == currentTrackID else { return }
        let index = chunk.index
        let total = chunk.total
        guard total == expected,
              index >= 0,
              index < expected else {
            log("[FullLyricsV2-iOS] rejected header index=\(index) total=\(total)")
            return
        }
        fullLyricsBinaryTransfer?.chunks[index] = chunk.payload
        if index == 0 || index == total - 1 || index % 10 == 0 {
            let received = fullLyricsBinaryTransfer?.chunks.count ?? 0
            log(
                "[FullLyricsV2-iOS] chunk=\(index) " +
                    "received=\(received)/\(total)"
            )
            mediaLoadingState.lyric = .fullLyrics(
                received: received,
                expected: total
            )
        }
    }

    private func handleFullLyricsBinaryEnd(_ object: [String: Any]) {
        guard let transfer = fullLyricsBinaryTransfer,
              transfer.trackId == currentTrackID,
              (object["trackId"] as? String ?? object["id"] as? String) == transfer.trackId,
              (object["transferId"] as? String ?? object["tid"] as? String) == transfer.transferId,
              Self.int64Value(object["generation"] ?? object["g"]) == transfer.generation,
              fullLyricsBinaryDecodingTransferID != transfer.transferId else {
            return
        }
        fullLyricsTimeoutWorkItem?.cancel()
        let missing = BLEBinaryChunkCodec.missingIndexes(
            chunks: transfer.chunks,
            expectedCount: transfer.expectedChunks
        )
        if !missing.isEmpty {
            requestFullLyricsBinaryRetry(
                transfer: transfer,
                missing: missing,
                retryAll: missing.count > 32,
                reason: "missing chunks"
            )
            return
        }
        fullLyricsBinaryDecodingTransferID = transfer.transferId
        protocolDecodeQueue.async {
            let result = Self.decodeFullLyricsBinaryTransfer(transfer)
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.currentTrackID == transfer.trackId,
                      self.fullLyricsBinaryTransfer?.transferId == transfer.transferId,
                      self.fullLyricsBinaryDecodingTransferID == transfer.transferId else {
                    return
                }
                self.fullLyricsBinaryDecodingTransferID = nil
                switch result {
                case let .success(lines, compressedSize):
                    self.fullLyricsBinaryRetryCounts.removeValue(forKey: transfer.transferId)
                    self.publishFullLyrics(
                        lines: lines,
                        trackID: transfer.trackId,
                        isFinal: true
                    )
                    RealtimeTraceStore.shared.record(
                        stage: "fullLyricsEndReceived",
                        trackId: transfer.trackId,
                        generation: transfer.generation,
                        transferId: transfer.transferId,
                        payloadType: "fullLyricsBinary",
                        chunkCount: transfer.expectedChunks,
                        result: "success"
                    )
                    self.fullLyricsUnavailableTrackIDs.remove(transfer.trackId)
                    self.log(
                        "[FullLyricsV2-iOS] complete transferId=\(transfer.transferId) " +
                            "compressed=\(compressedSize) lines=\(lines.count)"
                    )
                    self.resetFullLyricsTransfer()
                case let .failure(reason):
                    self.requestFullLyricsBinaryRetry(
                        transfer: transfer,
                        missing: [],
                        retryAll: true,
                        reason: reason
                    )
                }
            }
        }
    }

    private static func decodeFullLyricsBinaryTransfer(
        _ transfer: FullLyricsBinaryTransfer
    ) -> FullLyricsBinaryDecodeResult {
        guard let compressed = BLEBinaryChunkCodec.reassemble(
            chunks: transfer.chunks,
            expectedCount: transfer.expectedChunks
        ) else {
            return .failure(reason: "reassemble failed")
        }
        guard compressed.count == transfer.expectedSize else {
            return .failure(reason: "size mismatch")
        }
        guard crc32(compressed) == transfer.expectedCRC32 else {
            return .failure(reason: "crc mismatch")
        }
        guard let raw = zlibDecompress(
                compressed,
                expectedSize: transfer.uncompressedSize
              ),
              let payload = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              payload["trackId"] as? String == transfer.trackId,
              int64Value(payload["generation"]) == transfer.generation,
              let lineObjects = payload["lines"] as? [[String: Any]] else {
            return .failure(reason: "decode failed")
        }
        let lines = lineObjects.compactMap(decodeLyricLine)
        guard lines.count == transfer.expectedLineCount else {
            return .failure(reason: "line count mismatch")
        }
        return .success(lines: lines, compressedSize: compressed.count)
    }

    private func requestFullLyricsBinaryRetry(
        transfer: FullLyricsBinaryTransfer,
        missing: [Int],
        retryAll: Bool,
        reason: String
    ) {
        let retryCount = fullLyricsBinaryRetryCounts[transfer.transferId] ?? 0
        guard serverSupportsTransferRetry, retryCount < 1 else {
            fallbackFromFullLyricsBinary(trackID: transfer.trackId, reason: reason)
            return
        }
        fullLyricsBinaryRetryCounts[transfer.transferId] = retryCount + 1
        sendCommand(
            cmd: "RETRY_TRANSFER",
            extra: [
                "trackId": transfer.trackId,
                "transferId": transfer.transferId,
                "missing": missing,
                "retryAll": retryAll
            ]
        )
        scheduleFullLyricsBinaryTimeout(
            trackID: transfer.trackId,
            transferID: transfer.transferId
        )
        log(
            "[FullLyricsV2-iOS] retry reason=\(reason) " +
                "retryAll=\(retryAll) missing=\(missing.count)"
        )
    }

    private func scheduleFullLyricsBinaryTimeout(trackID: String, transferID: String) {
        fullLyricsTimeoutWorkItem?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self,
                  self.currentTrackID == trackID,
                  self.fullLyricsBinaryTransfer?.transferId == transferID else { return }
            self.fallbackFromFullLyricsBinary(trackID: trackID, reason: "timeout")
        }
        fullLyricsTimeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: timeout)
    }

    private func handleFullLyricsBinaryError(_ object: [String: Any]) {
        let trackID = fullLyricsBinaryTransfer?.trackId ?? currentTrackID
        fallbackFromFullLyricsBinary(
            trackID: trackID,
            reason: object["reason"] as? String ?? "server error"
        )
    }

    private func fallbackFromFullLyricsBinary(trackID: String, reason: String) {
        guard !trackID.isEmpty, trackID == currentTrackID else {
            resetFullLyricsTransfer()
            return
        }
        fullLyricsBinaryFallbackTrackIDs.insert(trackID)
        requestedFullLyricsTrackIDs.remove(trackID)
        resetFullLyricsTransfer()
        log("[FullLyricsV2-iOS] fallback legacy reason=\(reason) trackId=\(trackID)")
        requestFullLyricsIfNeeded(force: true, after: 0.1)
    }

    private static func decodeLyricLine(_ object: [String: Any]) -> LyricLine? {
        let index = intValue(object["index"])
        guard index >= 0 else { return nil }
        return LyricLine(
            index: index,
            timeMs: int64Value(object["timeMs"]),
            durationMs: int64Value(object["durationMs"]),
            text: object["text"] as? String ?? "",
            translation: object["translation"] as? String,
            romanization: object["romanization"] as? String,
            words: parseLyricWords(object["words"])
        )
    }

    static func zlibDecompress(_ input: Data, expectedSize: Int) -> Data? {
        guard !input.isEmpty, expectedSize > 0 else { return nil }
        var output = Data(count: expectedSize)
        var decodedSize = UInt(expectedSize)
        let status = output.withUnsafeMutableBytes { outputBuffer in
            input.withUnsafeBytes { inputBuffer in
                guard let outputBase = outputBuffer.bindMemory(to: UInt8.self).baseAddress,
                      let inputBase = inputBuffer.bindMemory(to: UInt8.self).baseAddress else {
                    return Int32(-1)
                }
                return zlibUncompress(
                    outputBase,
                    &decodedSize,
                    inputBase,
                    UInt(input.count)
                )
            }
        }
        guard status == 0, decodedSize == UInt(expectedSize) else { return nil }
        return output
    }

    static func crc32(_ data: Data) -> UInt32 {
        BLEBinaryChunkCodec.crc32(data)
    }

    private func handleFullLyricsStart(_ object: [String: Any]) {
        let trackID = object["trackId"] as? String ?? ""
        guard !trackID.isEmpty, trackID == currentTrackID else {
            log("[FullLyrics] stale start ignored trackId=\(trackID)")
            return
        }
        fullLyricsUnavailableTrackIDs.remove(trackID)
        fullLyricsRequestStartTimeouts.removeValue(forKey: trackID)?.cancel()
        fullLyricsRequestStartRetryCounts.removeValue(forKey: trackID)
        fullLyricsTimeoutWorkItem?.cancel()
        requestedValidationDescriptor = nil
        if completedFullLyricsTrackIDs.remove(trackID) != nil { resetSecondaryDocument() }
        fullLyricsReceivingTrackID = trackID
        fullLyricsExpectedCount = Self.intValue(object["count"])
        fullLyricsChunks.removeAll()
        isFullLyricsReceiving = true
        lastFullLyricsPartialPublishAtMs = 0
        let nowMs = currentTimeMs()
        lyricTraceFullLyricsStartAtMs[trackID] = nowMs
        var traceDetail =
            "[LyricTrace-iOS] id=\(trackID) stage=fullLyricsStart " +
            "count=\(fullLyricsExpectedCount)"
        if let requestAt = lyricTraceFullLyricsRequestAtMs[trackID] {
            traceDetail += " sinceRequestMs=\(nowMs - requestAt)"
        }
        log(traceDetail)
        log("[FullLyrics] start trackId=\(trackID) count=\(fullLyricsExpectedCount)")
        log("[LyricsPerf] receive start count=\(fullLyricsExpectedCount)")

        let timeout = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.isFullLyricsReceiving,
                  self.fullLyricsReceivingTrackID == trackID else { return }
            self.resetFullLyricsTransfer()
            self.requestedFullLyricsTrackIDs.remove(trackID)
            self.log("[FullLyrics] timeout discard trackId=\(trackID)")
        }
        fullLyricsTimeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: timeout)
    }

    private func handleFullLyricsChunk(_ object: [String: Any]) {
        let trackID = object["trackId"] as? String ?? ""
        guard isFullLyricsReceiving,
              trackID == fullLyricsReceivingTrackID,
              trackID == currentTrackID else {
            return
        }
        let index = Self.intValue(object["index"])
        guard index >= 0, index < fullLyricsExpectedCount else { return }
        let words = Self.parseLyricWords(object["words"])
        fullLyricsChunks[index] = LyricLine(
            index: index,
            timeMs: Self.int64Value(object["timeMs"]),
            durationMs: Self.int64Value(object["durationMs"]),
            text: object["text"] as? String ?? "",
            translation: sanitizedSecondaryText(object["translation"] as? String),
            romanization: sanitizedSecondaryText(object["romanization"] as? String),
            words: words
        )
        if index == 0 || index == fullLyricsExpectedCount - 1 || index % 10 == 0 {
            log(
                "[Lyrics-iOS] chunk index=\(index) " +
                    "received=\(fullLyricsChunks.count)/\(fullLyricsExpectedCount) " +
                    "words=\(words.count)"
            )
            mediaLoadingState.lyric = .fullLyrics(
                received: fullLyricsChunks.count,
                expected: fullLyricsExpectedCount
            )
        }
        publishPartialFullLyricsIfNeeded(trackID: trackID)
    }

    private func handleFullLyricsEnd(_ object: [String: Any]) {
        let trackID = object["trackId"] as? String ?? ""
        guard isFullLyricsReceiving,
              trackID == fullLyricsReceivingTrackID,
              trackID == currentTrackID else {
            log("[FullLyrics] stale end ignored trackId=\(trackID)")
            return
        }
        fullLyricsTimeoutWorkItem?.cancel()
        let lines = (0..<fullLyricsExpectedCount).compactMap {
            fullLyricsChunks[$0]
        }
        if lines.count == fullLyricsExpectedCount {
            let nowMs = currentTimeMs()
            var traceDetail =
                "[LyricTrace-iOS] id=\(trackID) stage=fullLyricsFinal " +
                "lines=\(lines.count)"
            if let requestAt = lyricTraceFullLyricsRequestAtMs[trackID] {
                traceDetail += " sinceRequestMs=\(nowMs - requestAt)"
            }
            if let startAt = lyricTraceFullLyricsStartAtMs[trackID] {
                traceDetail += " receiveCostMs=\(nowMs - startAt)"
            }
            log(traceDetail)
            publishFullLyrics(
                lines: lines,
                trackID: trackID,
                isFinal: true
            )
            fullLyricsUnavailableTrackIDs.remove(trackID)
        } else {
            requestedFullLyricsTrackIDs.remove(trackID)
            log(
                "[FullLyrics] incomplete received=\(lines.count) " +
                    "expected=\(fullLyricsExpectedCount)"
            )
        }
        resetFullLyricsTransfer()
    }

    private func updateLightweightLyricDiagnostic(from object: [String: Any]) {
        let status = object["lyricStatus"] as? String ?? ""
        let reason = object["lyricReason"] as? String ?? ""
        let suggestion = object["lyricSuggestion"] as? String ?? ""
        guard !status.isEmpty || !reason.isEmpty else { return }
        let trackID = currentTrackID
        guard !trackID.isEmpty else { return }
        let diagnostic = LyricDiagnostic.lightweight(
            trackId: trackID,
            title: title,
            artist: artist,
            status: normalizedLyricDiagnosticStatus(status),
            reason: reason,
            suggestion: suggestion
        )
        lyricDiagnostic = diagnostic
        lyricDiagnosticLastUpdatedAt = Date()
        if diagnostic.status == "waiting_qqmusic_cache" ||
            diagnostic.status == "loading" ||
            diagnostic.status == "retry_pending" {
            mediaLoadingState.lyric = .waitingQqQrc
        }
        if lyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           fullLyrics.isEmpty {
            requestLyricDiagnosticIfNeeded()
        }
    }

    private func requestLyricDiagnosticIfNeeded() {
        requestLyricDiagnostic(manual: false)
    }

    private func handleLyricDiagnostic(_ object: [String: Any]) {
        let trackID = object["trackId"] as? String ?? ""
        guard trackID == currentTrackID else {
            log("[LyricsDiag-iOS] discarded stale trackId=\(trackID)")
            return
        }
        lyricDiagnostic = parseLyricDiagnostic(object)
        finishLyricDiagnosticRequest()
        lyricDiagnosticLastUpdatedAt = Date()
        if let diagnostic = lyricDiagnostic {
            if diagnostic.status == "waiting_qqmusic_cache" ||
                diagnostic.status == "loading" ||
                diagnostic.status == "retry_pending" {
                mediaLoadingState.lyric = .waitingQqQrc
            } else if diagnostic.status != "loaded",
                      fullLyrics.isEmpty {
                mediaLoadingState.lyric = .failed(reason: diagnostic.reason)
            }
        }
        log(
            "[LyricsDiag-iOS] received status=\(lyricDiagnostic?.status ?? "") " +
                "reason=\(lyricDiagnostic?.reason ?? "")"
        )
    }

    private func handleLyricDiagnosticUnavailable(_ object: [String: Any]) {
        finishLyricDiagnosticRequest(error: "诊断暂不可用，请确认连接后重试")
        let reason = object["reason"] as? String ?? "unavailable"
        log("[LyricsDiag-iOS] unavailable reason=\(reason)")
    }

    private func parseLyricDiagnostic(_ object: [String: Any]) -> LyricDiagnostic {
        LyricDiagnostic(
            trackId: object["trackId"] as? String ?? "",
            songKey: object["songKey"] as? String ?? "",
            title: object["title"] as? String ?? title,
            artist: object["artist"] as? String ?? artist,
            status: normalizedLyricDiagnosticStatus(object["status"] as? String ?? ""),
            source: object["source"] as? String ?? "",
            reason: object["reason"] as? String ?? "",
            lines: Self.intValue(object["lines"]),
            lastAttemptAt: Self.int64Value(object["lastAttemptAt"]),
            nextRetryAt: Self.int64Value(object["nextRetryAt"]),
            retryCount: Self.intValue(object["retryCount"]),
            cooldownUntil: Self.int64Value(object["cooldownUntil"]),
            fuzzyIndexReady: object["fuzzyIndexReady"] as? Bool ?? false,
            qrcIndexLoaded: object["qrcIndexLoaded"] as? Bool ?? false,
            maintenanceBusy: object["maintenanceBusy"] as? Bool ?? false,
            waitingQqMusicCache: object["waitingQqMusicCache"] as? Bool ?? false,
            suggestion: object["suggestion"] as? String ?? "",
            recoveryState: object["recoveryState"] as? String ?? "unknown",
            recoveryRetryCount: Self.intValue(object["recoveryRetryCount"]),
            recoveryExpiresAt: Self.int64Value(object["recoveryExpiresAt"]),
            lastRecoveryReason: object["lastRecoveryReason"] as? String ?? "",
            recentQrcCandidateCount: Self.intValue(object["recentQrcCandidateCount"])
        )
    }

    private func normalizedLyricDiagnosticStatus(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch trimmed {
        case "waiting qqmusic lyric cache":
            return "waiting_qqmusic_cache"
        case "maintenance busy":
            return "maintenance_busy"
        case "cooldown retry pending", "lyrics retry pending":
            return "retry_pending"
        case "no safe qrc candidate":
            return "no_safe_candidate"
        case "no parsed lyrics", "no lyrics final":
            return "no_lyrics_final"
        default:
            return trimmed.replacingOccurrences(of: " ", with: "_")
        }
    }

    private func handleFullLyricsCacheMetadata(_ object: [String: Any]) {
        let trackID = object["trackId"] as? String ?? object["id"] as? String ?? ""
        let generation = Self.int64Value(object["generation"] ?? object["g"])
        guard trackID == currentTrackID,
              generation == currentTrackGeneration,
              negotiatedV3Features.contains(.mediaCacheValidationV1),
              requestedFullLyricsTrackIDs.contains(trackID),
              let descriptor = FullLyricsCacheValidationDescriptor(
                object: object,
                trackId: trackID,
                currentTrackId: currentTrackID,
                generation: generation,
                currentGeneration: currentTrackGeneration
              ) else {
            log(
                "[FullLyricsCacheValidation] metadata rejected trackId=\(trackID) " +
                    "generation=\(generation)"
            )
            return
        }
        pendingFullLyricsDescriptor = descriptor
        requestedValidationDescriptor = nil
        log(
            "[FullLyricsCacheValidation] metadata accepted trackId=\(trackID) " +
                "lines=\(descriptor.lineCount) pendingFullTransfer=true"
        )
    }

    private func handleFullLyricsNotModified(_ object: [String: Any]) {
        let trackID = object["trackId"] as? String ?? object["id"] as? String ?? ""
        let generation = Self.int64Value(object["generation"] ?? object["g"])
        guard trackID == currentTrackID,
              generation == currentTrackGeneration else {
            RealtimeTraceStore.shared.record(
                stage: "cacheValidationMiss",
                trackId: trackID,
                generation: generation,
                payloadType: "fullLyrics",
                result: "rejected",
                reason: "stale_identity_or_generation"
            )
            log(
                "[FullLyricsCacheValidation] stale not-modified ignored " +
                    "trackId=\(trackID) generation=\(generation)"
            )
            return
        }
        guard let requested = requestedValidationDescriptor,
              negotiatedV3Features.contains(.mediaCacheValidationV1),
              requestedFullLyricsTrackIDs.contains(trackID), !isFullLyricsReceiving else { return }
        requestedValidationDescriptor = nil
        guard let descriptor = FullLyricsCacheValidationDescriptor(
                object: object,
                trackId: trackID,
                currentTrackId: currentTrackID,
                generation: generation,
                currentGeneration: currentTrackGeneration
              ),
              let entry = currentFullLyricsCacheEntry,
              entry.trackId == trackID, entry.matches(title: title, artist: artist),
              requested == descriptor, currentLyricsCacheRecord?.descriptor == descriptor,
              fullLyricsTrackId == trackID,
              !fullLyrics.isEmpty else {
            rejectFullLyricsCacheValidation(trackID: trackID, reason: "local_cache_mismatch")
            return
        }

        // A window may have landed while verification was in flight. Bind
        // publication and reuse to the exact immutable entry we validated.
        resetSecondaryDocument()
        pendingFullLyricsDescriptor = nil
        currentFullLyricsCacheDescriptor = descriptor
        fullLyrics = entry.lines.map(Self.lyricLine(from:))
        isFullLyricsCurrent = true
        fullLyricsRequestStartTimeouts.removeValue(forKey: trackID)?.cancel()
        fullLyricsRequestStartRetryCounts.removeValue(forKey: trackID)
        requestedFullLyricsTrackIDs.remove(trackID)
        completedFullLyricsTrackIDs.insert(trackID)
        fullLyricsUnavailableTrackIDs.remove(trackID)
        mediaLoadingState.lyric = .ready(lineCount: fullLyrics.count)
        RealtimeTraceStore.shared.record(
            stage: "cacheValidationHit",
            trackId: trackID,
            generation: generation,
            payloadType: "fullLyrics",
            result: "hit"
        )
        RealtimeTraceStore.shared.record(
            stage: "cachedLyricsPublished",
            trackId: trackID,
            generation: generation,
            payloadType: "fullLyrics",
            result: "published"
        )
        RealtimeTraceStore.shared.record(
            stage: "fullLyricsTransferSkipped",
            trackId: trackID,
            generation: generation,
            payloadType: "fullLyrics",
            result: "skipped",
            reason: "cache_validation_hit"
        )
        applySecondaryDescriptor(descriptor, reusePositive: entry.canReuseValidatedSecondary)
        fulfillSecondaryDemand()
        scheduleLastNowPlayingSnapshotSave(reason: "fullLyrics cache validated", force: true)
        log(
            "[FullLyricsCacheValidation] hit published trackId=\(trackID) " +
                "lines=\(fullLyrics.count)"
        )
    }

    private func applySecondaryDescriptor(_ descriptor: FullLyricsCacheValidationDescriptor, reusePositive: Bool) {
        guard descriptor.schemaVersion == 1, descriptor.lineCount == fullLyrics.count else { return }
        for mode in LyricSecondaryMode.allCases {
            let count = mode == .translation ? descriptor.translationLineCount : descriptor.romanizationLineCount
            guard count == 0 || reusePositive else { continue }
            if count == 0 {
                mergeLyricSecondary([:], mode: mode, trackID: currentTrackID)
                setLyricSecondaryState(.unavailable, mode: mode)
            } else {
                verifiedSecondaryModes.insert(mode)
                setLyricSecondaryState(.ready, mode: mode)
            }
            completedLyricSecondaryKeys.insert(lyricSecondaryKey(trackID: currentTrackID, mode: mode))
            log("[Lyrics-iOS] secondary skipped mode=\(mode.rawValue) items=\(count) reason=validated_descriptor")
        }
    }

    private func rejectFullLyricsCacheValidation(trackID: String, reason: String) {
        RealtimeTraceStore.shared.record(
            stage: "cacheValidationMiss",
            trackId: trackID,
            generation: currentTrackGeneration,
            payloadType: "fullLyrics",
            result: "rejected",
            reason: reason
        )
        fullLyricsRequestStartTimeouts.removeValue(forKey: trackID)?.cancel()
        requestedFullLyricsTrackIDs.remove(trackID)
        requestedValidationDescriptor = nil
        pendingFullLyricsDescriptor = nil
        currentLyricsCacheRecord = nil
        lyricsCacheRevision = UUID()
        lyricsCacheStore.remove(trackId: trackID)
        guard !fullLyricsCacheValidationRetryTrackIDs.contains(trackID) else {
            log(
                "[FullLyricsCacheValidation] fallback suppressed reason=retry_limit " +
                    "trackId=\(trackID)"
            )
            return
        }
        fullLyricsCacheValidationRetryTrackIDs.insert(trackID)
        log("[FullLyricsCacheValidation] rejected reason=\(reason) trackId=\(trackID)")
        requestFullLyricsIfNeeded(force: true, after: 0.1)
    }

    private func handleFullLyricsUnavailable(_ object: [String: Any]) {
        let trackID = object["trackId"] as? String ?? ""
        guard trackID == currentTrackID else { return }
        requestedFullLyricsTrackIDs.remove(trackID)
        requestedValidationDescriptor = nil
        pendingFullLyricsDescriptor = nil
        fullLyricsUnavailableTrackIDs.insert(trackID)
        resetFullLyricsTransfer()
        if fullLyricsTrackId != trackID {
            fullLyrics = []
            fullLyricsTrackId = ""
            isFullLyricsCurrent = false
        }
        let reason = object["reason"] as? String ?? ""
        let status = normalizedLyricDiagnosticStatus(object["lyricStatus"] as? String ?? "")
        let suggestion = object["lyricSuggestion"] as? String ?? ""
        lyricDiagnostic = LyricDiagnostic.lightweight(
            trackId: trackID,
            title: title,
            artist: artist,
            status: status.isEmpty ? "no_lyrics_final" : status,
            reason: reason,
            suggestion: suggestion
        )
        lyricDiagnosticLastUpdatedAt = Date()
        requestLyricDiagnosticIfNeeded()
        mediaLoadingState.lyric = .failed(
            reason: reason.isEmpty ? status : reason
        )
        log("[FullLyrics] unavailable reason=\(reason)")
    }

    private func handleLyricSecondaryStart(_ object: [String: Any]) {
        let trackID = object["trackId"] as? String ?? ""
        let transferID = object["transferId"] as? String ?? ""
        let modeRaw = object["mode"] as? String ?? ""
        guard trackID == currentTrackID,
              fullLyricsTrackId == trackID,
              let mode = LyricSecondaryMode(rawValue: modeRaw),
              let request = activeLyricSecondaryRequest,
              request.trackId == trackID,
              request.mode == mode,
              request.connectionAttemptId == connectionAttemptId,
              lyricSecondaryTransfer == nil, !recentSecondaryIDs.contains(transferID),
              !transferID.isEmpty else {
            log("[Lyrics-iOS] secondary discarded stale trackId=\(trackID)")
            return
        }
        let itemCount = Self.intValue(object["itemCount"])
        recentSecondaryIDs.append(transferID)
        if recentSecondaryIDs.count > 64 { recentSecondaryIDs.removeFirst() }
        guard secondaryDeadline.progress(at: monotonicTimeMs()) else {
            handleLyricSecondaryFailure(trackID: trackID, mode: request.mode,
                                        reason: "expired start", explicitlyUnavailable: false)
            return
        }
        guard itemCount > 0, itemCount <= fullLyrics.count,
              object["lineCount"] == nil || Self.intValue(object["lineCount"]) == fullLyrics.count else {
            handleLyricSecondaryFailure(
                trackID: trackID,
                mode: mode,
                reason: "invalid line or item count",
                explicitlyUnavailable: false
            )
            return
        }
        lyricSecondaryStartTimeoutWorkItem?.cancel()
        lyricSecondaryStartTimeoutWorkItem = nil
        lyricSecondaryTransfer = LyricSecondaryTransfer(transferId: transferID, itemCount: itemCount, request: request)
        secondaryProgressRevision &+= 1
        setLyricSecondaryState(.receiving(completed: 0, total: itemCount), mode: mode)
        scheduleLyricSecondaryIdleTimeout(for: request)
        log(
            "[Lyrics-iOS] secondary start mode=\(mode.rawValue) " +
                "items=\(itemCount) transfer=\(transferID) firstMs=\(monotonicTimeMs() - secondaryDeadline.started)"
        )
    }

    private func handleLyricSecondaryPart(_ object: [String: Any]) {
        let trackID = object["trackId"] as? String ?? ""
        let transferID = object["transferId"] as? String ?? ""
        let modeRaw = object["mode"] as? String ?? ""
        guard trackID == currentTrackID,
              let transfer = lyricSecondaryTransfer,
              let request = activeLyricSecondaryRequest,
              transfer.trackId == trackID,
              transfer.transferId == transferID,
              transfer.mode.rawValue == modeRaw,
              transfer.requestToken == request.token,
              transfer.connectionAttemptId == connectionAttemptId else {
            return
        }
        func invalid() {
            handleLyricSecondaryFailure(trackID: trackID, mode: request.mode,
                                        reason: "invalid secondary part", explicitlyUnavailable: false)
        }
        guard let lineIndex = object["lineIndex"] as? Int, fullLyrics.indices.contains(lineIndex),
              transfer.lines[lineIndex] != nil || transfer.lines.count < transfer.itemCount,
              let partIndex = object["partIndex"] as? Int, partIndex >= 0,
              let partCount = object["partCount"] as? Int, partIndex < partCount,
              let text = object["text"] as? String else { return invalid() }
        let lineParts = transfer.lines[lineIndex] ?? LyricSecondaryLineParts(partCount: partCount)
        guard lineParts.partCount == partCount else { return invalid() }
        if let old = lineParts.parts[partIndex] {
            if !old.utf8.elementsEqual(text.utf8) { invalid() }
            return
        }
        guard secondaryDeadline.progress(at: monotonicTimeMs()) else {
            handleLyricSecondaryFailure(trackID: trackID, mode: request.mode,
                                        reason: "expired part", explicitlyUnavailable: false)
            return
        }
        lineParts.parts[partIndex] = text
        if lineParts.parts.count == 1 { transfer.lines[lineIndex] = lineParts }
        secondaryProgressRevision &+= 1
        guard lineParts.parts.count == partCount else { return }
        // Unique indexes in 0..<partCount with matching cardinality imply
        // completeness. Join once, keeping the raw parts for duplicate checks.
        if partCount == 1 {
            transfer.completed[lineIndex] = text
        } else {
            var joined = ""
            for index in 0..<partCount {
                guard let piece = lineParts.parts[index] else { return invalid() }
                joined += piece
            }
            transfer.completed[lineIndex] = joined
        }
        let count = transfer.completed.count
        if count * 10 / transfer.itemCount != (count - 1) * 10 / transfer.itemCount {
            setLyricSecondaryState(.receiving(completed: count, total: transfer.itemCount), mode: transfer.mode)
        }
    }

    private func handleLyricSecondaryEnd(_ object: [String: Any]) {
        let trackID = object["trackId"] as? String ?? ""
        let transferID = object["transferId"] as? String ?? ""
        let modeRaw = object["mode"] as? String ?? ""
        guard trackID == currentTrackID,
              let transfer = lyricSecondaryTransfer,
              let request = activeLyricSecondaryRequest,
              transfer.trackId == trackID,
              transfer.transferId == transferID,
              transfer.mode.rawValue == modeRaw,
              transfer.requestToken == request.token,
              transfer.connectionAttemptId == connectionAttemptId else {
            log("[Lyrics-iOS] secondary end discarded stale trackId=\(trackID)")
            return
        }

        guard secondaryDeadline.valid(at: monotonicTimeMs()) else {
            handleLyricSecondaryFailure(trackID: trackID, mode: request.mode,
                                        reason: "expired end", explicitlyUnavailable: false)
            return
        }
        let assembled = transfer.completed
        let itemMissing = transfer.itemCount - assembled.count
        log(
            "[Lyrics-iOS] secondary end mode=\(transfer.mode.rawValue) " +
                "completed=\(assembled.count) missing=\(itemMissing)"
        )
        guard itemMissing == 0, assembled.count == transfer.itemCount else {
            log(
                "[Lyrics-iOS] secondary incomplete mode=\(transfer.mode.rawValue) " +
                    "missingLines=\(itemMissing)"
            )
            handleLyricSecondaryFailure(
                trackID: transfer.trackId,
                mode: transfer.mode,
                reason: "missing \(itemMissing) lines",
                explicitlyUnavailable: false
            )
            return
        }
        let count = mergeLyricSecondary(
            assembled,
            mode: transfer.mode,
            trackID: transfer.trackId
        )
        completedLyricSecondaryKeys.insert(
            lyricSecondaryKey(trackID: transfer.trackId, mode: transfer.mode)
        )
        lyricSecondaryRetryCounts.removeValue(
            forKey: lyricSecondaryKey(trackID: transfer.trackId, mode: transfer.mode)
        )
        cancelLyricSecondaryTimeouts()
        activeLyricSecondaryRequest = nil
        lyricSecondaryTransfer = nil
        let displayKey = lyricSecondaryKey(trackID: trackID, mode: transfer.mode)
        requestedLyricSecondaryKeys.remove(displayKey)
        if count > 0 {
            verifiedSecondaryModes.insert(transfer.mode)
            pendingSecondaryDisplay[displayKey] = (transferID, secondaryDeadline.started)
            setLyricSecondaryState(.ready, mode: transfer.mode)
        } else {
            setLyricSecondaryState(.unavailable, mode: transfer.mode)
        }
        saveFullLyricsCacheIfCurrent(reason: "secondary \(transfer.mode.rawValue)")
        log(
            "[Lyrics-iOS] secondary publish mode=\(transfer.mode.rawValue) " +
                "lines=\(assembled.count) transfer=\(transferID) retry=\(request.retryCount) " +
                "requestToPublishMs=\(monotonicTimeMs() - secondaryDeadline.started)"
        )
        requestNextLyricSecondaryIfPossible()
    }

    private func handleLyricSecondaryUnavailable(
        _ object: [String: Any],
        isError: Bool
    ) {
        let trackID = object["trackId"] as? String ?? currentTrackID
        let modeRaw = object["mode"] as? String ?? ""
        guard trackID == currentTrackID,
              lyricSecondaryTransfer == nil || isError,
              let mode = LyricSecondaryMode(rawValue: modeRaw),
              let request = activeLyricSecondaryRequest,
              request.trackId == trackID,
              request.mode == mode,
              request.connectionAttemptId == connectionAttemptId else {
            log("[Lyrics-iOS] secondary unavailable discarded stale trackId=\(trackID)")
            return
        }
        let reason = object["reason"] as? String ?? object["message"] as? String ??
            (isError ? "remote error" : "not available")
        log(
            "[Lyrics-iOS] secondary \(isError ? "error" : "unavailable") " +
                "mode=\(modeRaw) reason=\(reason)"
        )
        handleLyricSecondaryFailure(
            trackID: trackID,
            mode: mode,
            reason: reason,
            explicitlyUnavailable: !isError && (reason.isEmpty || reason == "not available"),
            retryable: isError || ["busy", "lyrics loading", "prepare failed", "read timeout",
                                   "MTU changed", "repack failed"].contains(reason)
        )
    }

    @discardableResult
    private func mergeLyricSecondary(
        _ values: [Int: String],
        mode: LyricSecondaryMode,
        trackID: String
    ) -> Int {
        guard trackID == currentTrackID, fullLyricsTrackId == trackID else { return 0 }
        var count = 0
        var changed = false
        var result = fullLyrics
        for index in result.indices {
            let line = result[index]
            let value = sanitizedSecondaryText(values[line.index])
            if value != nil { count += 1 }
            let old = mode == .translation ? line.translation : line.romanization
            guard old != value else { continue }
            // A complete response replaces this language, including lines
            // which are now absent. Never certify old text by line count.
            result[index] = LyricLine(
                index: line.index, timeMs: line.timeMs, durationMs: line.durationMs, text: line.text,
                translation: mode == .translation ? value : line.translation,
                romanization: mode == .romanization ? value : line.romanization,
                words: line.words
            )
            changed = true
        }
        if changed { fullLyrics = result }
        return count
    }

    private func resetSecondaryDocument() {
        lyricsCacheRevision = UUID()
        cancelLyricSecondaryTimeouts()
        lyricSecondaryDeferredRequestWorkItem?.cancel()
        lyricSecondaryDeferredRequestWorkItem = nil
        activeLyricSecondaryRequest = nil
        lyricSecondaryTransfer = nil
        pendingLyricSecondaryModes.removeAll()
        scheduledSecondaryRetries.removeAll()
        requestedLyricSecondaryKeys.removeAll()
        completedLyricSecondaryKeys.removeAll()
        verifiedSecondaryModes.removeAll()
        pendingSecondaryDisplay.removeAll()
        lyricSecondaryRetryCounts.removeAll()
        lyricSecondaryFailureCooldownUntilMs.removeAll()
        setLyricSecondaryState(.idle, mode: .translation)
        setLyricSecondaryState(.idle, mode: .romanization)
    }

    private func invalidateLyricsIdentity() {
        lyricsIdentityToken = UUID()
        fullLyricsRequestToken = UUID()
        requestedValidationDescriptor = nil
        pendingFullLyricsDescriptor = nil
        currentFullLyricsCacheDescriptor = nil
        fullLyricsRequestStartTimeouts.values.forEach { $0.cancel() }
        fullLyricsRequestStartTimeouts.removeAll()
        fullLyricsRequestStartRetryCounts.removeAll()
        requestedFullLyricsTrackIDs.removeAll()
        completedFullLyricsTrackIDs.removeAll()
        resetSecondaryDocument()
    }

    private func resetFullLyricsTransfer() {
        fullLyricsTimeoutWorkItem?.cancel()
        fullLyricsTimeoutWorkItem = nil
        fullLyricsReceivingTrackID = ""
        fullLyricsExpectedCount = 0
        fullLyricsChunks.removeAll()
        fullLyricsBinaryTransfer = nil
        fullLyricsBinaryDecodingTransferID = nil
        isFullLyricsReceiving = false
        lastFullLyricsPartialPublishAtMs = 0
    }

    private func publishPartialFullLyricsIfNeeded(trackID: String) {
        guard trackID == currentTrackID,
              fullLyricsChunks.count >= 3 else {
            return
        }
        let nowMs = currentTimeMs()
        guard nowMs - lastFullLyricsPartialPublishAtMs >= 250 else {
            return
        }
        lastFullLyricsPartialPublishAtMs = nowMs
        publishFullLyrics(
            lines: Array(fullLyricsChunks.values),
            trackID: trackID,
            isFinal: false
        )
    }

    private func publishFullLyrics(
        lines: [LyricLine],
        trackID: String,
        isFinal: Bool
    ) {
        guard currentTrackID == trackID, !lines.isEmpty else { return }
        // Ignore a window arriving after a complete, verified document.
        if !isFinal && completedFullLyricsTrackIDs.contains(trackID) { return }
        let existingByIndex: [Int: LyricLine]
        if fullLyricsTrackId == trackID {
            existingByIndex = Dictionary(fullLyrics.lazy.map { ($0.index, $0) }, uniquingKeysWith: { _, last in last })
        } else {
            existingByIndex = [:]
        }
        let incomingLines = lines
            .map { line in
                guard let existing = existingByIndex[line.index],
                      existing.timeMs == line.timeMs,
                      existing.text == line.text else { return line }
                return LyricLine(
                    index: line.index,
                    timeMs: line.timeMs,
                    durationMs: line.durationMs,
                    text: line.text,
                    translation: sanitizedSecondaryText(line.translation) ??
                        sanitizedSecondaryText(existing.translation),
                    romanization: sanitizedSecondaryText(line.romanization) ??
                        sanitizedSecondaryText(existing.romanization),
                    words: line.words
                )
            }
            .sorted { $0.index < $1.index }
        let sortedLines: [LyricLine]
        if !isFinal,
           !existingByIndex.isEmpty,
           existingByIndex.count > incomingLines.count {
            var merged = existingByIndex
            for line in incomingLines {
                merged[line.index] = line
            }
            sortedLines = merged.values.sorted { $0.index < $1.index }
        } else {
            sortedLines = incomingLines
        }
        if isFinal {
            resetSecondaryDocument()
            requestedFullLyricsTrackIDs.remove(trackID)
            requestedValidationDescriptor = nil
            currentFullLyricsCacheDescriptor = nil
            if let pending = pendingFullLyricsDescriptor,
               pending.schemaVersion == 1, pending.lineCount == sortedLines.count,
               sortedLines.enumerated().allSatisfy({ $0.offset == $0.element.index }),
               pending.translationLineCount > 0 || !lines.contains(where: { sanitizedSecondaryText($0.translation) != nil }),
               pending.romanizationLineCount > 0 || !lines.contains(where: { sanitizedSecondaryText($0.romanization) != nil }) {
                currentFullLyricsCacheDescriptor = pending
            }
            pendingFullLyricsDescriptor = nil
        }
        fullLyrics = sortedLines
        fullLyricsTrackId = trackID
        isFullLyricsCurrent = true
        RealtimeTraceStore.shared.record(
            stage: "fullLyricsPublished",
            trackId: trackID,
            generation: currentTrackGeneration,
            payloadType: isFinal ? "fullLyricsFinal" : "fullLyricsPartial",
            result: "published"
        )
        let nowMs = currentTimeMs()
        var traceDetail =
            "[LyricTrace-iOS] id=\(trackID) stage=uiPublished " +
            "lines=\(sortedLines.count) final=\(isFinal)"
        if let trackAt = lyricTraceTrackInfoAtMs[trackID] {
            traceDetail += " sinceTrackInfoMs=\(nowMs - trackAt)"
        }
        if let requestAt = lyricTraceFullLyricsRequestAtMs[trackID] {
            traceDetail += " sinceRequestMs=\(nowMs - requestAt)"
        }
        log(traceDetail)
        if isFinal, let descriptor = currentFullLyricsCacheDescriptor {
            applySecondaryDescriptor(descriptor, reusePositive: false)
        }
        let transCount = fullLyrics.lazy.filter { sanitizedSecondaryText($0.translation) != nil }.count
        let romaCount = fullLyrics.lazy.filter { sanitizedSecondaryText($0.romanization) != nil }.count
        if isFinal {
            let wordsCount = sortedLines.reduce(0) { $0 + $1.words.count }
            completedFullLyricsTrackIDs.insert(trackID)
            mediaLoadingState.lyric = .ready(lineCount: sortedLines.count)
            if transCount > 0 {
                translationLyricsState = .ready
            }
            if romaCount > 0 {
                romanizationLyricsState = .ready
            }
            saveFullLyricsCacheIfCurrent(reason: "fullLyrics")
            fulfillSecondaryDemand()
            log(
                "[FullLyrics] end count=\(fullLyrics.count) " +
                    "transCount=\(transCount) romaCount=\(romaCount)"
            )
            log(
                "[LyricsPerf] final publish lines=\(sortedLines.count) " +
                    "words=\(wordsCount) transCount=\(transCount) romaCount=\(romaCount)"
            )
        } else {
            fulfillSecondaryDemand()
            if case .fullLyrics = mediaLoadingState.lyric {
                mediaLoadingState.lyric = .fullLyrics(
                    received: sortedLines.count,
                    expected: max(fullLyricsExpectedCount, sortedLines.count)
                )
            } else {
                mediaLoadingState.lyric = .windowReady(lineCount: sortedLines.count)
            }
            log(
                "[LyricsPerf] partial publish lines=\(sortedLines.count) " +
                    "receiving=\(isFullLyricsReceiving) " +
                    "transCount=\(transCount) romaCount=\(romaCount)"
            )
        }
        scheduleLastNowPlayingSnapshotSave(
            reason: isFinal ? "fullLyrics" : "lyricWindow",
            force: isFinal
        )
    }

    private func restoreFullLyricsCacheIfAvailable(
        trackID: String,
        title: String,
        artist: String
    ) {
        let identity = lyricsIdentityToken
        let revision = lyricsCacheRevision
        lyricsCacheStore.loadRecord(
            trackId: trackID,
            title: title,
            artist: artist
        ) { [weak self] record in
            guard let self, let record,
                  self.lyricsIdentityToken == identity, self.lyricsCacheRevision == revision,
                  record.entry.matches(title: self.title, artist: self.artist),
                  self.currentTrackID == trackID, !self.isFullLyricsReceiving,
                  !self.completedFullLyricsTrackIDs.contains(trackID) else {
                return
            }
            let entry = record.entry
            let lines = entry.lines.map(Self.lyricLine(from:))
            guard !lines.isEmpty else { return }
            self.currentLyricsCacheRecord = record
            self.fullLyrics = lines.sorted { $0.index < $1.index }
            self.fullLyricsTrackId = trackID
            self.isFullLyricsCurrent = true
            self.mediaLoadingState.lyric = .windowReady(lineCount: lines.count)
            if lines.contains(where: { sanitizedSecondaryText($0.translation) != nil }) {
                self.translationLyricsState = .ready
            }
            if lines.contains(where: { sanitizedSecondaryText($0.romanization) != nil }) {
                self.romanizationLyricsState = .ready
            }
            self.log(
                "[FullLyricsCache] hit trackId=\(trackID) lines=\(lines.count) " +
                    "ageMs=\(Int64(Date().timeIntervalSince(entry.savedAt) * 1_000))"
            )
            RealtimeTraceStore.shared.record(
                stage: "cachedLyricsPublished",
                trackId: trackID,
                generation: self.currentTrackGeneration,
                payloadType: "fullLyrics",
                result: "published"
            )
        }
    }

    private func saveFullLyricsCacheIfCurrent(reason: String) {
        guard !currentTrackID.isEmpty,
              fullLyricsTrackId == currentTrackID,
              !fullLyrics.isEmpty,
              !isShowingLastNowPlayingSnapshot else {
            return
        }
        // Copy only the immutable array reference on the main thread. The
        // cache queue converts words, checks coverage and computes the local
        // digest. A newer document may replace this one before that finishes.
        let snapshot = fullLyrics
        let track = currentTrackID
        let identity = lyricsIdentityToken
        let revision = UUID()
        lyricsCacheRevision = revision
        currentLyricsCacheRecord = nil
        let savedAt = Date()
        let candidate = currentFullLyricsCacheDescriptor.flatMap { source -> FullLyricsCacheValidationDescriptor? in
            guard source.translationLineCount == 0 || verifiedSecondaryModes.contains(.translation),
                  source.romanizationLineCount == 0 || verifiedSecondaryModes.contains(.romanization)
            else { return nil }
            return source
        }
        lyricsCacheStore.save(preparing: { [title, artist, album] in
            FullLyricsCacheStore.Record(trackId: track, title: title, artist: artist, album: album,
                lines: snapshot.map(Self.cacheLine(from:)), savedAt: savedAt, candidate: candidate)
        }) { [weak self] record in
            guard let self, self.lyricsIdentityToken == identity, self.lyricsCacheRevision == revision,
                  self.currentTrackID == track, self.fullLyricsTrackId == track,
                  record.entry.matches(title: self.title, artist: self.artist) else { return }
            self.currentLyricsCacheRecord = record
        }
        log(
            "[FullLyricsCache] save queued reason=\(reason) " +
                "trackId=\(currentTrackID) lines=\(fullLyrics.count)"
        )
    }

    private func restoreLastNowPlayingSnapshot() {
        LastNowPlayingSnapshotStore.shared.load { [weak self] snapshot in
            guard let self,
                  let snapshot,
                  self.currentTrackID.isEmpty,
                  self.title == "-" else {
                return
            }
            self.currentTrackID = snapshot.trackId
            self.title = snapshot.title
            self.artist = snapshot.artist
            self.album = snapshot.album
            self.isPlaying = false
            self.playhead = Playhead(snapshot.positionMs)
            self.durationMs = snapshot.durationMs
            self.basePlaybackPositionMs = snapshot.positionMs
            self.fullLyrics = snapshot.lyricLines.map(Self.lyricLine(from:))
            self.fullLyricsTrackId = snapshot.trackId
            self.isFullLyricsCurrent = !self.fullLyrics.isEmpty
            self.lyric = self.fullLyrics.first(where: {
                $0.timeMs <= snapshot.positionMs &&
                    snapshot.positionMs < $0.timeMs + max($0.durationMs, 1)
            })?.text ?? self.fullLyrics.first?.text ?? ""
            self.isShowingLastNowPlayingSnapshot = true
            self.albumArtReceiver.handleIdentity(
                id: snapshot.albumArtId.isEmpty ? snapshot.trackId : snapshot.albumArtId
            )
            self.log(
                "[NowPlayingSnapshot] restored trackId=\(snapshot.trackId) " +
                    "ageMs=\(Int64(Date().timeIntervalSince(snapshot.savedAt) * 1_000))"
            )
        }
    }

    private func scheduleLastNowPlayingSnapshotSave(
        reason: String,
        force: Bool = false
    ) {
        guard !isShowingLastNowPlayingSnapshot,
              !currentTrackID.isEmpty,
              title != "-" else {
            return
        }
        let nowMs = currentTimeMs()
        if !force, nowMs - lastSnapshotQueuedAtMs < 2_000 {
            return
        }
        lastSnapshotQueuedAtMs = nowMs
        let lyricWindow = lastSnapshotLyricWindow()
        let snapshot = LastNowPlayingSnapshot(
            version: LastNowPlayingSnapshot.version,
            trackId: currentTrackID,
            title: title,
            artist: artist,
            album: album,
            wasPlaying: isPlaying,
            positionMs: displayPositionMs,
            durationMs: durationMs,
            lyricLines: lyricWindow.map(Self.snapshotLine(from:)),
            albumArtId: albumArtReceiver.currentAlbumArtID,
            savedAt: Date()
        )
        LastNowPlayingSnapshotStore.shared.save(snapshot)
        if force {
            log(
                "[NowPlayingSnapshot] queued reason=\(reason) " +
                    "trackId=\(currentTrackID) lines=\(lyricWindow.count)"
            )
        }
    }

    private func lastSnapshotLyricWindow() -> [LyricLine] {
        guard !fullLyrics.isEmpty else { return [] }
        let current = currentLyricIndex(
            lines: fullLyrics,
            positionMs: displayPositionMs
        ) ?? 0
        let lower = max(0, current - 2)
        let upper = min(fullLyrics.count, current + 3)
        return Array(fullLyrics[lower..<upper])
    }

    private static func snapshotLine(from line: LyricLine) -> LastNowPlayingSnapshot.Line {
        LastNowPlayingSnapshot.Line(
            index: line.index,
            timeMs: line.timeMs,
            durationMs: line.durationMs,
            text: line.text,
            translation: line.translation,
            romanization: line.romanization,
            words: line.words.map {
                LastNowPlayingSnapshot.Word(
                    id: $0.id,
                    startMs: $0.startMs,
                    durationMs: $0.durationMs,
                    text: $0.text
                )
            }
        )
    }

    private static func lyricLine(from line: LastNowPlayingSnapshot.Line) -> LyricLine {
        LyricLine(
            index: line.index,
            timeMs: line.timeMs,
            durationMs: line.durationMs,
            text: line.text,
            translation: line.translation,
            romanization: line.romanization,
            words: line.words.map {
                LyricWord(
                    id: $0.id,
                    startMs: $0.startMs,
                    durationMs: $0.durationMs,
                    text: $0.text
                )
            }
        )
    }

    private static func cacheLine(from line: LyricLine) -> FullLyricsCacheEntry.Line {
        FullLyricsCacheEntry.Line(
            index: line.index,
            timeMs: line.timeMs,
            durationMs: line.durationMs,
            text: line.text,
            translation: line.translation,
            romanization: line.romanization,
            words: line.words.map {
                FullLyricsCacheEntry.Word(
                    id: $0.id,
                    startMs: $0.startMs,
                    durationMs: $0.durationMs,
                    text: $0.text
                )
            }
        )
    }

    private static func lyricLine(from line: FullLyricsCacheEntry.Line) -> LyricLine {
        LyricLine(
            index: line.index,
            timeMs: line.timeMs,
            durationMs: line.durationMs,
            text: line.text,
            translation: line.translation,
            romanization: line.romanization,
            words: line.words.map {
                LyricWord(
                    id: $0.id,
                    startMs: $0.startMs,
                    durationMs: $0.durationMs,
                    text: $0.text
                )
            }
        )
    }

    private func handleCurrentWord(_ object: [String: Any]) {
        let trackID = object["trackId"] as? String ?? ""
        let lineIndex = Self.intValue(object["line"])
        let wordIndex = Self.intValue(object["word"])
        let remotePositionMs = Self.int64Value(object["position"])
        let timestampMs = Self.int64Value(object["timestamp"])
        let generation = Self.int64Value(object["generation"])
        let sequence = Self.int64Value(object["seq"])
        let handoff = realtimeHandoffCorrelation.context(for: trackID)
        RealtimeTraceStore.shared.record(
            stage: "currentWordReceived",
            trackId: trackID,
            generation: generation,
            payloadType: "currentWord",
            result: "received",
            handoffId: handoff?.handoffId,
            triggerType: handoff?.triggerType.rawValue,
            positionAnchorMs: Self.optionalInt64Value(object["sampleMono"]),
            lineIndex: lineIndex,
            wordTimingStatus: wordIndex >= 0 ? "AVAILABLE" : "LINE_ONLY"
        )
        let sameTrack = isSameTrackId(incoming: trackID, current: currentTrackID)
        guard !trackID.isEmpty, sameTrack else {
            currentWordDropCount += 1
            RealtimeTraceStore.shared.record(
                stage: "currentWordRejected",
                trackId: trackID,
                generation: generation,
                payloadType: "currentWord",
                result: "rejected",
                reason: "TRACK_MISMATCH",
                handoffId: handoff?.handoffId,
                triggerType: handoff?.triggerType.rawValue,
                positionAnchorMs: Self.optionalInt64Value(object["sampleMono"]),
                lineIndex: lineIndex,
                wordTimingStatus: wordIndex >= 0 ? "AVAILABLE" : "LINE_ONLY",
                failureReason: "TRACK_MISMATCH"
            )
            log(
                "[Lyrics-iOS] currentWord discarded stale trackId=\(trackID) " +
                    "current=\(currentTrackID)"
            )
            log(
                "[CurrentWordFence] stale discard trackId=\(trackID) " +
                    "currentTrackId=\(currentTrackID)"
            )
            if isInReconnectStateSyncWindow() {
                log(
                    "[Reconnect] stale discard after reconnect " +
                        "trackId=\(trackID) current=\(currentTrackID)"
                )
            }
            return
        }
        if trackID != currentTrackID {
            log(
                "[Lyrics-iOS] currentWord accepted by normalized trackId " +
                    "incoming=\(trackID) current=\(currentTrackID)"
            )
        }

        guard generation <= 0 || currentTrackGeneration <= 0 ||
                generation == currentTrackGeneration else {
            currentWordDropCount += 1
            RealtimeTraceStore.shared.record(
                stage: "currentWordRejected",
                trackId: trackID,
                generation: generation,
                payloadType: "currentWord",
                result: "rejected",
                reason: "GENERATION_MISMATCH",
                handoffId: handoff?.handoffId,
                triggerType: handoff?.triggerType.rawValue,
                positionAnchorMs: Self.optionalInt64Value(object["sampleMono"]),
                lineIndex: lineIndex,
                wordTimingStatus: wordIndex >= 0 ? "AVAILABLE" : "LINE_ONLY",
                failureReason: "GENERATION_MISMATCH"
            )
            return
        }

        let nowMs = currentTimeMs()

        let previousGeneration = currentWordFence.generation
        let previousSequence = currentWordFence.sequence
        let previousPositionMs = currentWordFence.positionMs
        let orderingDecision = currentWordFence.decision(
            generation: generation,
            sequence: sequence,
            positionMs: remotePositionMs
        )
        guard orderingDecision == .accept else {
            currentWordDropCount += 1
            RealtimeTraceStore.shared.record(
                stage: "currentWordRejected",
                trackId: trackID,
                generation: generation,
                payloadType: "currentWord",
                result: "rejected",
                reason: orderingDecision.rawValue,
                handoffId: handoff?.handoffId,
                triggerType: handoff?.triggerType.rawValue,
                positionAnchorMs: Self.optionalInt64Value(object["sampleMono"]),
                lineIndex: lineIndex,
                wordTimingStatus: wordIndex >= 0 ? "AVAILABLE" : "LINE_ONLY",
                failureReason: orderingDecision.rawValue
            )
            log(
                "[CurrentWordFence] ordered discard trackId=\(trackID) " +
                    "generation=\(generation) seq=\(sequence) " +
                    "position=\(remotePositionMs) " +
                    "lastGeneration=\(previousGeneration) " +
                    "lastSeq=\(previousSequence) lastPosition=\(previousPositionMs)"
            )
            return
        }
        RealtimeTraceStore.shared.record(
            stage: "currentWordAccepted",
            trackId: trackID,
            generation: generation,
            payloadType: "currentWord",
            result: "accepted",
            handoffId: handoff?.handoffId,
            triggerType: handoff?.triggerType.rawValue,
            positionAnchorMs: Self.optionalInt64Value(object["sampleMono"]),
            lineIndex: lineIndex,
            wordTimingStatus: wordIndex >= 0 ? "AVAILABLE" : "LINE_ONLY"
        )

        let anchorResolution = resolveRemotePlaybackAnchor(
            object: object,
            remotePositionMs: remotePositionMs,
            timestampMs: timestampMs,
            isPlaying: isPlaying
        )
        guard let calibratedPositionMs = calibratedRemotePosition(
            from: anchorResolution,
            remotePositionMs: remotePositionMs,
            source: "currentWord"
        ) else {
            currentWordDropCount += 1
            RealtimeTraceStore.shared.record(
                stage: "currentWordRejected",
                trackId: trackID,
                generation: generation,
                payloadType: "currentWord",
                result: "rejected",
                reason: "ANCHOR_STALE",
                handoffId: handoff?.handoffId,
                triggerType: handoff?.triggerType.rawValue,
                positionAnchorMs: Self.optionalInt64Value(object["sampleMono"]),
                lineIndex: lineIndex,
                wordTimingStatus: wordIndex >= 0 ? "AVAILABLE" : "LINE_ONLY",
                failureReason: "ANCHOR_STALE"
            )
            return
        }
        let transportAgeMs: Int64
        if case let .resolved(_, ageMs) = anchorResolution {
            transportAgeMs = ageMs
        } else {
            transportAgeMs = 0
        }
        var effectiveLineIndex = lineIndex
        var effectiveWordIndex = wordIndex
        var locallyResolvedLyric: String?
        if transportAgeMs > 300,
           let local = locallyResolvedWord(
               positionMs: karaokePositionMs(rawPositionMs: calibratedPositionMs)
           ) {
            effectiveLineIndex = local.lineIndex
            effectiveWordIndex = local.wordIndex
            locallyResolvedLyric = local.text
        }

        RealtimeTraceStore.shared.record(
            stage: "currentWordPublished",
            trackId: trackID,
            generation: generation,
            payloadType: "currentWord",
            result: "published",
            handoffId: handoff?.handoffId,
            triggerType: handoff?.triggerType.rawValue,
            positionAnchorMs: Self.optionalInt64Value(object["sampleMono"]),
            lineIndex: effectiveLineIndex,
            wordTimingStatus: effectiveWordIndex >= 0 ? "AVAILABLE" : "LINE_ONLY"
        )
        currentWordPushCount += 1
        if lastCurrentWordReceivedAtMs > 0 {
            currentWordIntervalTotalMs += max(nowMs - lastCurrentWordReceivedAtMs, 0)
            currentWordIntervalCount += 1
            if currentWordIntervalCount > 0 {
                currentWordAverageUpdateIntervalMs =
                    currentWordIntervalTotalMs / currentWordIntervalCount
            } else {
                currentWordAverageUpdateIntervalMs = 0
            }
        }
        lastCurrentWordReceivedAtMs = nowMs
        currentWordLastLatencyMs = transportAgeMs
        let shouldLogDiagnostic = effectiveLineIndex != lastCurrentWordLoggedLineIndex ||
            nowMs - lastCurrentWordDiagnosticLogAtMs >= 5_000
        if shouldLogDiagnostic {
            lastCurrentWordLoggedLineIndex = effectiveLineIndex
            lastCurrentWordDiagnosticLogAtMs = nowMs
            log(
                "[LyricTrace-iOS] id=\(trackID) stage=currentWordAccepted " +
                    "generation=\(generation) seq=\(sequence) " +
                    "line=\(effectiveLineIndex) word=\(effectiveWordIndex) " +
                    "remotePosition=\(remotePositionMs) " +
                    "calibratedPosition=\(calibratedPositionMs) " +
                    "latencyMs=\(currentWordLastLatencyMs)"
            )
        }

        let lineByOffset = fullLyrics.indices.contains(effectiveLineIndex)
            ? fullLyrics[effectiveLineIndex]
            : nil
        if isSameTrackId(incoming: trackID, current: fullLyricsTrackId),
           let line = fullLyricLine(withIndex: effectiveLineIndex) ?? lineByOffset {
            locallyResolvedLyric = line.text
        }
        setCurrentWord(line: effectiveLineIndex, word: effectiveWordIndex, text: locallyResolvedLyric)

        if !isSeeking {
            playhead = Playhead(calibratedPositionMs)
            basePlaybackPositionMs = calibratedPositionMs
            playbackAnchorElapsedMs = progressTimeMs()
            confirmLyricsPresentationClock()
        }

        if shouldLogDiagnostic {
            log(
                "[Lyrics-iOS] currentWord line=\(effectiveLineIndex) " +
                    "word=\(effectiveWordIndex) position=\(calibratedPositionMs) " +
                    "latencyMs=\(currentWordLastLatencyMs) " +
                    "count=\(currentWordPushCount) " +
                    "avgIntervalMs=\(currentWordAverageUpdateIntervalMs)"
            )
        }
        if isInReconnectStateSyncWindow() {
            log(
                "[Reconnect] currentWord accepted after reconnect " +
                    "line=\(effectiveLineIndex) word=\(effectiveWordIndex)"
            )
        }

        _ = updateLiveActivityForCurrentLyricIfNeeded(reason: "currentWord")
    }

    private func resetCurrentWordFence() {
        currentWordFence.reset()
        lastCurrentWordLoggedLineIndex = -1
        lastCurrentWordDiagnosticLogAtMs = 0
    }

    private func isInReconnectStateSyncWindow() -> Bool {
        reconnectStateSyncWindowUntilMs > 0 && currentTimeMs() <= reconnectStateSyncWindowUntilMs
    }

    private func isSameTrackId(incoming: String, current: String) -> Bool {
        let incoming = incoming.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = current.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !incoming.isEmpty, !current.isEmpty else { return false }
        if incoming == current { return true }
        if current.count >= 10, incoming.hasPrefix(current) { return true }
        if incoming.count >= 10, current.hasPrefix(incoming) { return true }
        return false
    }

    private func updateProgressTimerState() {
        guard progressAnchorTransportEpoch == connectionTransportEpoch else {
            cancelProgressTimer()
            return
        }
        let shouldRun = PlaybackClockPolicy.shouldRun(
            isPlaying: isPlaying,
            durationMs: durationMs,
            appLifecycleState: appLifecycleState
        )
        guard shouldRun else {
            cancelProgressTimer()
            let stablePosition = durationMs > 0
                ? positionMs.clamped(to: 0...durationMs)
                : 0
            if displayPositionMs != stablePosition {
                playhead.display = stablePosition
            }
            return
        }
        let interval = PlaybackClockPolicy.refreshInterval(
            for: progressPerformanceMode,
            isLowPowerModeEnabled: progressLowPowerModeEnabled
        )
        guard progressTimer == nil || scheduledProgressInterval != interval else { return }
        cancelProgressTimer()
        scheduledProgressInterval = interval
        let revision = progressTimerRevision
        progressTimer = progressTimerScheduler(interval) { [weak self] in
            let tick = { [weak self] in
                guard let self, self.progressTimerRevision == revision else { return }
                self.updateInterpolatedProgress()
            }
            if Thread.isMainThread {
                tick()
            } else {
                DispatchQueue.main.async(execute: tick)
            }
        }
    }

    private func cancelProgressTimer() {
        progressTimerRevision &+= 1
        progressTimer?.cancel()
        progressTimer = nil
        scheduledProgressInterval = nil
    }

    private func invalidateProgressAnchor() {
        progressAnchorTransportEpoch = nil
        cancelProgressTimer()
    }

    private func observePlaybackPerformance() {
        playbackPerformanceSubscription = preferences.$playbackPerformanceMode
            .combineLatest(playbackPowerState.$isLowPowerModeEnabled)
            .removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 }
            .sink { [weak self] mode, lowPower in
                let apply = { [weak self] in
                    guard let self else { return }
                    // @Published emits in willSet; consume the emitted values.
                    self.progressPerformanceMode = mode
                    self.progressLowPowerModeEnabled = lowPower
                    self.updateProgressTimerState()
                }
                if Thread.isMainThread {
                    apply()
                } else {
                    DispatchQueue.main.async(execute: apply)
                }
            }
    }

    private func observeProgressLifecycle() {
        let states: [(Notification.Name, UIApplication.State)] = [
            (UIApplication.didBecomeActiveNotification, .active),
            (UIApplication.willResignActiveNotification, .inactive),
            (UIApplication.didEnterBackgroundNotification, .background)
        ]
        for (name, state) in states {
            progressLifecycleObservers.append(
                progressNotificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    // This observer never starts Bluetooth or runs reconnect work.
                    self?.updateAppLifecycleState(state, emitLog: false)
                }
            )
        }
    }

    private func fullLyricLine(withIndex target: Int) -> LyricLine? {
        var lower = 0
        var upper = fullLyrics.count - 1
        while lower <= upper {
            let middle = lower + (upper - lower) / 2
            let line = fullLyrics[middle]
            if line.index == target {
                return line
            }
            if line.index < target {
                lower = middle + 1
            } else {
                upper = middle - 1
            }
        }
        return nil
    }

    private func updateInterpolatedProgress() {
        guard progressAnchorTransportEpoch == connectionTransportEpoch, !isSeeking else { return }
        guard durationMs > 0 else {
            if displayPositionMs != 0 {
                playhead.display = 0
            }
            return
        }
        guard isPlaying else {
            let stablePosition = positionMs.clamped(to: 0...durationMs)
            if displayPositionMs != stablePosition {
                playhead.display = stablePosition
            }
            return
        }

        let elapsedMs = max(progressTimeMs() - playbackAnchorElapsedMs, 0)
        let scaledElapsedMs = Int64(
            (Double(max(elapsedMs, 0)) * max(remotePlaybackSpeed, 0)).rounded()
        )
        let interpolated = (basePlaybackPositionMs + scaledElapsedMs)
            .clamped(to: 0...durationMs)
        if interpolated != displayPositionMs {
            playhead.display = interpolated
        }
    }

    private func finishTrackInfoTransfer() {
        guard trackInfoExpectedChunks > 0,
              trackInfoChunks.count == trackInfoExpectedChunks else {
            log(
                "[TrackInfo] decode failed received=\(trackInfoChunks.count) " +
                    "expected=\(trackInfoExpectedChunks)"
            )
            resetTrackInfoTransfer()
            return
        }

        let expectedSize = trackInfoExpectedSize
        let expectedChunks = trackInfoExpectedChunks
        let chunks = trackInfoChunks
        let token = trackInfoTransferToken
        trackInfoExpectedSize = 0
        trackInfoExpectedChunks = 0
        trackInfoChunks.removeAll(keepingCapacity: true)

        protocolDecodeQueue.async { [weak self] in
            let signpost = AppPerformanceLog.protocolSignposter.beginInterval("TrackInfo Decode")
            var data = Data()
            data.reserveCapacity(expectedSize)
            for index in 0..<expectedChunks {
                guard let chunk = chunks[index] else {
                    AppPerformanceLog.protocolSignposter.endInterval("TrackInfo Decode", signpost)
                    DispatchQueue.main.async { [weak self] in
                        self?.log("[TrackInfo] decode failed missing index=\(index)")
                    }
                    return
                }
                data.append(chunk)
            }
            let payload = data.count == expectedSize
                ? try? JSONDecoder().decode(TrackInfoTransferPayload.self, from: data)
                : nil
            AppPerformanceLog.protocolSignposter.endInterval("TrackInfo Decode", signpost)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.trackInfoTransferToken == token else {
                    self?.log("[TrackInfo] stale decode ignored")
                    return
                }
                guard let payload, payload.type == "trackInfo" else {
                    self.log("[TrackInfo] decode failed")
                    return
                }
                self.applyTrackInfo([
                    "type": payload.type,
                    "title": payload.title ?? "-",
                    "artist": payload.artist ?? "-",
                    "album": payload.album ?? "-",
                    "trackId": payload.trackId ?? "",
                    "generation": payload.generation ?? 0
                ])
                self.log("[TrackInfo] decode success bytes=\(data.count)")
            }
        }
    }

    private func resetTrackInfoTransfer() {
        trackInfoTransferToken = UUID()
        trackInfoExpectedSize = 0
        trackInfoExpectedChunks = 0
        trackInfoChunks.removeAll()
    }

    private func publishLiveArtworkIfCurrent(
        image: UIImage,
        key: String,
        reason: String
    ) {
        beginBackgroundArtworkTask(id: key)
        let trackAtStart = currentTrackID
        let revision = currentLiveArtworkRevision + 1
        let writeRequest = liveArtworkRevisionFence.begin()
        log("[LiveArtwork] current main album key=\(key)")
        LiveActivityArtworkStore.shared.writeThumbnail(
            image: image,
            key: key,
            revision: revision,
            completion: { [weak self] result in
                guard let self else { return }
                result.messages.forEach(self.log)
                guard self.liveArtworkRevisionFence.accepts(writeRequest),
                      self.currentTrackID == trackAtStart,
                      self.albumArtReceiver.currentAlbumArtID == key else {
                    self.log(
                        "[LiveArtwork] stale result ignored oldTrackId=\(trackAtStart) " +
                            "currentTrackId=\(self.currentTrackID)"
                    )
                    return
                }
                guard result.succeeded else {
                    self.log("[LiveArtwork] update skipped reason=write failed key=\(key)")
                    return
                }

                self.currentLiveArtworkKey = key
                self.currentLiveArtworkRevision = revision
                self.log(
                    "[LiveArtwork] update requested key=\(key) " +
                        "revision=\(revision) source=\(reason)"
                )
                self.updateLiveActivity(force: true, reason: "artworkReady")
                if self.backgroundArtworkID == key {
                    self.backgroundArtworkTask?.end()
                    self.backgroundArtworkTask = nil
                }
            }
        )
    }

    private func clearLiveArtwork(reason: String, shouldUpdate: Bool) {
        guard currentLiveArtworkKey != nil else { return }
        liveArtworkRevisionFence.invalidate()
        currentLiveArtworkKey = nil
        currentLiveArtworkRevision += 1
        log("[LiveArtwork] update requested key=nil revision=\(currentLiveArtworkRevision) reason=\(reason)")
        if shouldUpdate {
            updateLiveActivity(force: true, reason: "artworkUnavailable")
        }
    }

    private func beginBackgroundArtworkTask(id: String) {
        guard appLifecycleState != "active", !id.isEmpty else { return }
        if backgroundArtworkID == id, backgroundArtworkTask?.isActive == true { return }
        backgroundArtworkTask?.end()
        backgroundArtworkID = id
        backgroundArtworkTask = BoundedBackgroundTask(name: "Current artwork preview")
    }

    private func finishRemoteLogTransfer() {
        guard remoteLogExpectedChunks > 0,
              remoteLogChunks.count == remoteLogExpectedChunks else {
            log("[RemoteLog] decode failed")
            isRemoteLogTransferInProgress = false
            resetRemoteLogTransfer()
            return
        }

        var textData = Data()
        for index in 0..<remoteLogExpectedChunks {
            guard let chunk = remoteLogChunks[index] else {
                log("[RemoteLog] decode failed")
                isRemoteLogTransferInProgress = false
                resetRemoteLogTransfer()
                return
            }
            textData.append(chunk)
        }

        guard let text = String(data: textData, encoding: .utf8) else {
            log("[RemoteLog] decode failed")
            isRemoteLogTransferInProgress = false
            resetRemoteLogTransfer()
            return
        }

        remoteLogText = text
        remoteLogCopyStatus = ""
        isRemoteLogTransferInProgress = false
        let decodedLines = text.isEmpty ? 0 : text.components(separatedBy: "\n").count
        log("[RemoteLog] decode success lines=\(decodedLines) expected=\(remoteLogExpectedLines)")
        resetRemoteLogTransfer()
    }

    private func resetRemoteLogTransfer() {
        remoteLogExpectedChunks = 0
        remoteLogExpectedLines = 0
        remoteLogChunks.removeAll()
    }

    private func finishMediaFieldDumpTransfer() {
        guard mediaFieldDumpExpectedChunks > 0,
              mediaFieldDumpChunks.count == mediaFieldDumpExpectedChunks else {
            failMediaFieldDump("missing chunks")
            return
        }

        var textData = Data()
        textData.reserveCapacity(mediaFieldDumpExpectedSize)
        for index in 0..<mediaFieldDumpExpectedChunks {
            guard let chunk = mediaFieldDumpChunks[index] else {
                failMediaFieldDump("missing chunk index=\(index)")
                return
            }
            textData.append(chunk)
        }

        guard textData.count == mediaFieldDumpExpectedSize,
              let text = String(data: textData, encoding: .utf8) else {
            failMediaFieldDump("invalid size or UTF-8")
            return
        }

        mediaFieldDumpText = text
        mediaFieldDumpCopyStatus = ""
        isMediaFieldDumpReceiving = false
        mediaFieldDumpProgressText = ""
        log("[MediaDump] decode success bytes=\(textData.count)")
        resetMediaFieldDumpTransfer()
    }

    private func failMediaFieldDump(_ reason: String) {
        isMediaFieldDumpReceiving = false
        mediaFieldDumpProgressText = "Media dump failed"
        log("[MediaDump] decode failed \(reason)")
        resetMediaFieldDumpTransfer()
    }

    private func resetMediaFieldDumpTransfer() {
        mediaFieldDumpExpectedSize = 0
        mediaFieldDumpExpectedChunks = 0
        mediaFieldDumpChunks.removeAll()
    }

    private func decodeTopTracks(_ items: [[String: Any]]) -> [PlaybackTopTrack] {
        items.map { item in
            PlaybackTopTrack(
                trackKey: item["trackKey"] as? String ?? "",
                title: item["title"] as? String ?? "",
                artist: item["artist"] as? String ?? "",
                album: item["album"] as? String ?? "",
                artworkId: item["artworkId"] as? String,
                listenedMs: Self.int64Value(item["listenedMs"]),
                playCount: Self.intValue(item["playCount"]),
                completedCount: Self.intValue(item["completedCount"]),
                skippedCount: Self.intValue(item["skippedCount"])
            )
        }
    }

    private func decodeTopArtists(_ items: [[String: Any]]) -> [PlaybackTopArtist] {
        items.map { item in
            PlaybackTopArtist(
                artist: item["artist"] as? String ?? "未知歌手",
                listenedMs: Self.int64Value(item["listenedMs"]),
                playCount: Self.intValue(item["playCount"]),
                trackCount: Self.intValue(item["trackCount"])
            )
        }
    }

    private func decodeDailyTrend(_ items: [[String: Any]]) -> [DailyListenStat] {
        items.map { item in
            DailyListenStat(
                dateKey: item["dateKey"] as? String ?? "",
                listenedMs: Self.int64Value(item["listenedMs"]),
                playCount: Self.intValue(item["playCount"])
            )
        }
    }

    private static func int64Value(_ value: Any?) -> Int64 {
        if let number = value as? NSNumber {
            return number.int64Value
        }
        if let string = value as? String {
            return Int64(string) ?? 0
        }
        return 0
    }

    private static func optionalInt64Value(_ value: Any?) -> Int64? {
        if value is NSNull {
            return nil
        }
        if let number = value as? NSNumber {
            return number.int64Value
        }
        return nil
    }

    private static func intValue(_ value: Any?) -> Int {
        if let number = value as? NSNumber {
            return number.intValue
        }
        if let string = value as? String {
            return Int(string) ?? 0
        }
        return 0
    }

    private static func doubleValue(_ value: Any?) -> Double {
        if let number = value as? NSNumber {
            return number.doubleValue
        }
        if let string = value as? String {
            return Double(string) ?? 0
        }
        return 0
    }

    private static func parseLyricWords(_ value: Any?) -> [LyricWord] {
        guard let array = value as? [[String: Any]] else {
            return []
        }
        return array.enumerated().compactMap { offset, object in
            let text = object["text"] as? String ?? ""
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return LyricWord(
                id: offset,
                startMs: int64Value(object["startMs"]),
                durationMs: int64Value(object["durationMs"]),
                text: text
            )
        }
    }
}

private extension Comparable {
    func clamped(to limits: ClosedRange<Self>) -> Self {
        min(max(self, limits.lowerBound), limits.upperBound)
    }
}

extension BLETestManager: AlbumArtReceiverDelegate {
    var albumArtCurrentTrackID: String { currentTrackID }
    var albumArtCurrentTitle: String { title }
    var albumArtConnectionStatus: String { connectionStatus }
    var albumArtConnectionDisplayState: String { connectionDisplayState }
    var albumArtConnectionHealthState: String { connectionHealthState }
    var albumArtCharacteristicReady: Bool { connectionHealthCharacteristicReady }
    var albumArtIsBusyForHqRequest: Bool {
        isFullLyricsReceiving ||
            lyricSecondaryTransfer != nil ||
            isRemoteLogTransferInProgress ||
            isMediaFieldDumpReceiving
    }

    func albumArtPublicationTraceContext(for id: String) -> RealtimeHandoffContext? {
        guard id == currentTrackID, currentTrackGeneration > 0,
              let context = realtimeHandoffCorrelation.context(for: id),
              context.generation == currentTrackGeneration else { return nil }
        return context
    }

    func albumArtLog(_ message: String) {
        log(message)
    }

    func albumArtSendCommand(cmd: String, extra: [String: Any]) {
        if cmd == "ALBUM_ART_REQUEST", extra["quality"] as? String == "preview",
           let id = extra["id"] as? String {
            beginBackgroundArtworkTask(id: id)
        }
        sendCommand(cmd: cmd, extra: extra)
    }

    func albumArtEffectiveHqDelay(_ delay: TimeInterval) -> (delay: TimeInterval, deferred: Bool) {
        guard isInStartupLoadWindow() else {
            return (delay, false)
        }
        return (max(delay, startupLoadRemainingDelay() + 1.0), true)
    }

    func albumArtPublishLiveArtwork(image: UIImage, key: String, reason: String) {
        publishLiveArtworkIfCurrent(image: image, key: key, reason: reason)
        scheduleLastNowPlayingSnapshotSave(reason: "artworkReady", force: true)
    }

    func albumArtClearLiveArtwork(reason: String, shouldUpdate: Bool) {
        clearLiveArtwork(reason: reason, shouldUpdate: shouldUpdate)
    }

    func albumArtUpdateLiveActivity(force: Bool, reason: String) {
        updateLiveActivity(force: force, reason: reason)
    }
}

extension BLETestManager: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        log("[BLE-B] peripheral state=\(peripheral.state.rawValue)")
        if peripheral.state == .poweredOn, shouldStartAdvertising {
            configurePeripheralService()
        } else if peripheral.state != .poweredOn {
            setStatus("Peripheral Bluetooth unavailable")
        }
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        didAdd service: CBService,
        error: Error?
    ) {
        if let error {
            setStatus("GATT service add failed")
            log("[BLE-B] service add failed error=\(error.localizedDescription)")
            return
        }

        log("[BLE-B] service added \(service.uuid.uuidString)")
        startAdvertisingIfReady()
    }

    func peripheralManagerDidStartAdvertising(
        _ peripheral: CBPeripheralManager,
        error: Error?
    ) {
        if let error {
            setStatus("Advertising failed")
            log("[BLE-B] advertising failed error=\(error.localizedDescription)")
        } else {
            setStatus("Advertising MusicControllerIOS")
            log("[BLE-B] advertising started")
        }
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didSubscribeTo characteristic: CBCharacteristic
    ) {
        if !subscribedCentrals.contains(where: { $0.identifier == central.identifier }) {
            subscribedCentrals.append(central)
        }
        setStatus("Sony subscribed command")
        log(
            "[BLE-B] Sony subscribed command central=\(central.identifier) " +
            "maximumUpdateValueLength=\(central.maximumUpdateValueLength)"
        )
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didUnsubscribeFrom characteristic: CBCharacteristic
    ) {
        subscribedCentrals.removeAll { $0.identifier == central.identifier }
        setStatus("Sony unsubscribed")
        log("[BLE-B] Sony unsubscribed command central=\(central.identifier)")
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        didReceiveRead request: CBATTRequest
    ) {
        guard request.characteristic.uuid == BLEUUIDs.command else {
            peripheral.respond(to: request, withResult: .requestNotSupported)
            return
        }

        request.value = Data()
        peripheral.respond(to: request, withResult: .success)
        log("[BLE-B] command characteristic read")
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        didReceiveWrite requests: [CBATTRequest]
    ) {
        for request in requests {
            guard request.characteristic.uuid == BLEUUIDs.status else {
                peripheral.respond(to: request, withResult: .requestNotSupported)
                continue
            }

            let text = request.value.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            log("[BLE-B] status write received: \(text)")
            peripheral.respond(to: request, withResult: .success)
        }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        log("[BLE-B] notify transmit queue ready")
    }
}
