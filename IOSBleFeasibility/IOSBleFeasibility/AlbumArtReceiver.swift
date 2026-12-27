import CryptoKit
import Foundation
import UIKit

private let DEBUG_ART_DIAGNOSTICS = false
private let ALBUM_ART_REQUEST_START_TIMEOUT_MS: Int64 = 3_000
private let ALBUM_ART_REQUEST_START_MAX_RETRIES = 2
private let ALBUM_ART_FIRST_CHUNK_TIMEOUT_MS: Int64 = 3_000
private let ALBUM_ART_IDLE_CHUNK_TIMEOUT_MS: Int64 = 4_000
private let ALBUM_ART_TOTAL_TIMEOUT_MS: Int64 = 10_000
private let ALBUM_ART_TRANSIENT_SOURCE_TTL_MS: Int64 = 30 * 60 * 1_000
private let ALBUM_ART_STABLE_SOURCE_TTL_MS: Int64 = 24 * 60 * 60 * 1_000
private let ALBUM_ART_HARD_CACHE_TTL_MS: Int64 = 30 * 24 * 60 * 60 * 1_000
private let ALBUM_ART_SMALL_CACHE_PIXEL_LIMIT = 300
private let ALBUM_ART_PROVISIONAL_REFRESH_DELAYS: [TimeInterval] = [0.05, 2, 5, 12]

struct AlbumArtSnapshot {
    let id: String
    let image: UIImage?
    let displayQuality: ArtworkDisplayQuality
    let displayPixelWidth: Int
    let displayPixelHeight: Int
    let enhancementStatus: ArtworkEnhancementDebugStatus
    let caches: [ArtworkCacheDiagnostic]
    let hqUnavailableReason: String
    let hqUnavailableBestBytes: Int
    let hqUnavailableBestChunks: Int
    let hqUnavailableMinCandidateScale: Int
    let transfer: AlbumArtTransferDiagnosticSnapshot
    let predictive: PredictiveAlbumArtSnapshot
}

struct PredictiveAlbumArtSnapshot: Equatable {
    let lastAlbumArtId: String
    let pendingHq: Bool
    let pendingHqId: String
    let lastSkipReason: String
    let offerCount: Int
    let hqPrefetchScheduled: Int
    let hqPrefetchSent: Int
    let hqPrefetchSkippedCacheHit: Int
    let hqPrefetchSkippedInFlight: Int
    let hqPrefetchSkippedNotConnected: Int
    let hqPrefetchCancelledTrackChanged: Int
    let hqArrivedBeforeDisplayCount: Int
    let avgOfferToHqRequestMs: Int
    let avgOfferToHqReadyMs: Int
    let lastOfferToHqRequestMs: Int
    let lastOfferToHqReadyMs: Int
}

private struct AlbumArtCacheMetadata: Codable {
    let id: String
    let quality: String
    let source: String?
    let savedAt: TimeInterval?
    let pixelWidth: Int
    let pixelHeight: Int
    let bytes: Int
    let createdAt: TimeInterval

    var effectiveSavedAt: TimeInterval {
        if let savedAt, savedAt > 0 {
            return savedAt
        }
        return createdAt
    }
}

private struct AlbumArtCacheValidation {
    var version: TimeInterval = 0
    let image: UIImage?
    let quality: String
    let source: String
    let ageMs: Int64
    let ttlMs: Int64
    let pixelWidth: Int
    let pixelHeight: Int
    let bytes: Int
    let valid: Bool
    let expired: Bool
    let reason: String

    var shouldRefreshOnOffer: Bool {
        guard valid else { return true }
        return expired ||
            source == "notificationLargeIcon" ||
            source == "unknown" ||
            reason == "low_information_requires_refresh" ||
            pixelWidth <= ALBUM_ART_SMALL_CACHE_PIXEL_LIMIT ||
            pixelHeight <= ALBUM_ART_SMALL_CACHE_PIXEL_LIMIT
    }

    var shouldDisplayWhileRefreshing: Bool {
        valid && reason != "low_information_requires_refresh"
    }
}

private struct AlbumArtTransferSession {
    let id: String
    let quality: String
    let totalChunks: Int
    let startedAt: Date
    var lastChunkAt: Date?
    var receivedChunks: Set<Int>
    var bytesReceived: Int

    var receivedCount: Int { receivedChunks.count }
}

extension UIImage {
    var pixelWidth: Int {
        cgImage?.width ?? Int(size.width * scale)
    }

    var pixelHeight: Int {
        cgImage?.height ?? Int(size.height * scale)
    }
}

enum AlbumArtPlaceholderDisposition: Equatable {
    case normal
    case provisional
}

enum AlbumArtPlaceholderPolicy {
    static func disposition(
        image: UIImage,
        dataSize: Int
    ) -> AlbumArtPlaceholderDisposition {
        isLowInformation(image, dataSize: dataSize) ||
            isKnownQQMusicFallback(image)
            ? .provisional
            : .normal
    }

    static func isLowInformation(_ image: UIImage, dataSize: Int) -> Bool {
        guard dataSize < 1_800, let stats = visualStats(image) else {
            return false
        }
        return stats.visiblePixels > 0 &&
            stats.colorBuckets <= 10 &&
            stats.colorfulPixels * 20 <= stats.visiblePixels
    }

    private static func isKnownQQMusicFallback(_ image: UIImage) -> Bool {
        let width = image.pixelWidth
        let height = image.pixelHeight
        guard (200...240).contains(width),
              (200...240).contains(height),
              abs(width - height) <= max(width, height) / 20,
              let stats = visualStats(image),
              stats.visiblePixels > 0 else {
            return false
        }
        // JPEG color conversion differs slightly between simulator and device.
        // Keep the dominant-tone guard strict while allowing anti-aliased gray
        // edges to span a few neighboring quantized buckets.
        return stats.colorBuckets <= 8 &&
            stats.colorfulPixels * 100 <= stats.visiblePixels &&
            stats.dominantBucketPixels * 100 >= stats.visiblePixels * 70
    }

    private static func visualStats(_ image: UIImage) -> VisualStats? {
        guard let cgImage = image.cgImage else {
            return nil
        }
        let width = 24
        let height = 24
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.interpolationQuality = .low
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var buckets: [Int: Int] = [:]
        var colorfulPixels = 0
        var visiblePixels = 0
        stride(from: 0, to: pixels.count, by: 4).forEach { index in
            let red = Int(pixels[index])
            let green = Int(pixels[index + 1])
            let blue = Int(pixels[index + 2])
            let alpha = Int(pixels[index + 3])
            guard alpha >= 24 else { return }
            let maximum = max(red, max(green, blue))
            let minimum = min(red, min(green, blue))
            if maximum > 0 && Double(maximum - minimum) / Double(maximum) > 0.12 {
                colorfulPixels += 1
            }
            let bucket = ((red / 32) << 10) | ((green / 32) << 5) | (blue / 32)
            buckets[bucket, default: 0] += 1
            visiblePixels += 1
        }

        return VisualStats(
            colorBuckets: buckets.count,
            colorfulPixels: colorfulPixels,
            visiblePixels: visiblePixels,
            dominantBucketPixels: buckets.values.max() ?? 0
        )
    }

    private struct VisualStats {
        let colorBuckets: Int
        let colorfulPixels: Int
        let visiblePixels: Int
        let dominantBucketPixels: Int
    }
}

enum AlbumArtSourceRefreshPolicy {
    static func needsRefresh(
        cacheRequiresRefresh: Bool,
        refreshAttempted: Bool,
        refreshInFlight: Bool
    ) -> Bool {
        cacheRequiresRefresh && (!refreshAttempted || refreshInFlight)
    }
}

protocol AlbumArtReceiverDelegate: AnyObject {
    var albumArtCurrentTrackID: String { get }
    var albumArtCurrentTitle: String { get }
    var albumArtConnectionStatus: String { get }
    var albumArtConnectionDisplayState: String { get }
    var albumArtConnectionHealthState: String { get }
    var albumArtCharacteristicReady: Bool { get }
    var albumArtIsBusyForHqRequest: Bool { get }

    func albumArtLog(_ message: String)
    func albumArtConsoleLog(_ message: String)
    func albumArtSendCommand(cmd: String, extra: [String: Any])
    func albumArtEffectiveHqDelay(_ delay: TimeInterval) -> (delay: TimeInterval, deferred: Bool)
    func albumArtPublishLiveArtwork(image: UIImage, key: String, reason: String)
    func albumArtClearLiveArtwork(reason: String, shouldUpdate: Bool)
    func albumArtUpdateLiveActivity(force: Bool, reason: String)
    func albumArtPublicationTraceContext(for id: String) -> RealtimeHandoffContext?
}

extension AlbumArtReceiverDelegate {
    func albumArtPublicationTraceContext(for id: String) -> RealtimeHandoffContext? { nil }
}

final class AlbumArtReceiver {
    weak var delegate: AlbumArtReceiverDelegate?
    var onStateChanged: ((AlbumArtReceiver) -> Void)?

    private(set) var albumArtImage: UIImage?
    private(set) var artworkDisplayQuality: ArtworkDisplayQuality = .placeholder
    private(set) var artworkEnhancementStatus = ArtworkEnhancementDebugStatus()
    private(set) var artworkEnhancementTargetPixelSize = 780
    private(set) var artworkEnhancementSharpness = 0.30
    private var enhancementRevision = 0
    private var cacheStatsRevision = 0
    private(set) var currentAlbumArtID = "" {
        didSet { if oldValue != currentAlbumArtID { enhancementRevision &+= 1 } }
    }
    private var displayedAlbumArtID = ""
    private var authoritativeAlbumArtID = ""
    private var deferredAlbumArtOfferWorkItem: DispatchWorkItem?

    private var albumArtID = ""
    private var albumArtQuality = ""
    private var albumArtExpectedSize = 0
    private var albumArtExpectedChunks = 0
    private var albumArtChunks: [Int: Data] = [:]

    private var binaryAlbumArtID = ""
    private var binaryAlbumArtQuality = ""
    private var binaryAlbumArtExpectedSize = 0
    private var binaryAlbumArtExpectedChunks = 0
    private var binaryAlbumArtTransferID = ""
    private var binaryAlbumArtExpectedCRC32: UInt32?
    private var binaryAlbumArtGeneration: Int64?
    private var albumArtDecodeToken: UUID?
    private var binaryAlbumArtRetryCounts: [String: Int] = [:]
    private var binaryAlbumArtChunks: [Int: Data] = [:]
    private var binaryAlbumArtLastPublishedProgressBucket = -1
    private var binaryAlbumArtSession: AlbumArtTransferSession?
    private var albumArtFirstChunkTimeoutWorkItem: DispatchWorkItem?
    private var albumArtIdleChunkTimeoutWorkItem: DispatchWorkItem?
    private var albumArtTotalTimeoutWorkItem: DispatchWorkItem?

    private var albumArtTransferState = "idle"
    private var albumArtCurrentTransferQuality = "-"
    private var albumArtLastFailureReason = "-"
    private var albumArtPreviewRetryCounts: [String: Int] = [:]
    private var albumArtHqRetryCounts: [String: Int] = [:]
    private var currentCachedAlbumArtQuality = ""
    private var requestedAlbumArtKeys: Set<String> = []
    private var albumArtRequestStartTimeouts: [String: DispatchWorkItem] = [:]
    private var albumArtRequestStartRetryCounts: [String: Int] = [:]
    private var requestedHqAlbumArtIDs: Set<String> = []
    private var forceRefreshAlbumArtIDs: Set<String> = []
    private var provisionalRefreshAttempts: [String: Int] = [:]
    private var provisionalRefreshWorkItem: DispatchWorkItem?
    private var hqAlbumArtWorkItem: DispatchWorkItem?
    private var hqAlbumArtUnavailableReason = "-"
    private var hqAlbumArtUnavailableBestBytes = 0
    private var hqAlbumArtUnavailableBestChunks = 0
    private var hqAlbumArtUnavailableMinCandidateScale = 0
    private var albumArtPreviewRetryCount = 0
    private var albumArtFallbackWorkItem: DispatchWorkItem?
    private var predictiveLastAlbumArtId = ""
    private var predictivePendingHqId = ""
    private var predictiveLastSkipReason = "-"
    private var predictiveOfferCount = 0
    private var predictiveHqPrefetchScheduled = 0
    private var predictiveHqPrefetchSent = 0
    private var predictiveHqPrefetchSkippedCacheHit = 0
    private var predictiveHqPrefetchSkippedInFlight = 0
    private var predictiveHqPrefetchSkippedNotConnected = 0
    private var predictiveHqPrefetchCancelledTrackChanged = 0
    private var predictiveHqArrivedBeforeDisplayCount = 0
    private var predictiveOfferToHqRequestTotalMs = 0
    private var predictiveOfferToHqRequestCount = 0
    private var predictiveOfferToHqReadyTotalMs = 0
    private var predictiveOfferToHqReadyCount = 0
    private var predictiveLastOfferToHqRequestMs = 0
    private var predictiveLastOfferToHqReadyMs = 0
    private var predictiveOfferTimes: [String: Date] = [:]
    private var predictiveHqRequestTimes: [String: Date] = [:]
    private var sourceRefreshAttemptedAlbumArtIDs: Set<String> = []
    private var sourceRefreshInFlightAlbumArtIDs: Set<String> = []
    // The receiver displays a single identity. A generation change cancels both consumers.
    private typealias Validation = AlbumArtCacheValidation
    private typealias ValidationConsumer = (Validation, Validation, Validation) -> Void
    private var lookup: Progress?
    private enum LookupPurpose { case display, offer }
    private var lookupConsumers: [LookupPurpose: ValidationConsumer] = [:]
    private let cacheDirectory: URL?
    private var lookupResult: (TimeInterval, Validation, Validation, Validation)?
    private var diskRevision = 0
    private var sessionRevision = 0
    private var acceptedPreview: (id: String, width: Int, height: Int)?
    private var recentChecks: [String: (track: String, version: TimeInterval, bytes: Int,
                                       width: Int, height: Int, checked: TimeInterval)] = [:]
    var reuseRecentChecks = false
    var validationClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private(set) var validationReads = 0
    private(set) var reusableOffers = 0
    private var memoryObserver: NSObjectProtocol?

    private func invalidateLookup() {
        diskRevision &+= 1
        lookup?.cancel()
        lookup = nil
        lookupResult = nil
        lookupConsumers.removeAll()
    }

    deinit {
        if let memoryObserver { NotificationCenter.default.removeObserver(memoryObserver) }
    }
    private var artworkEnhancementEnabled = PreferencesStore.shared.artworkEnhancementEnabled
    private var artworkEnhancementABOriginalMode = false

    init(delegate: AlbumArtReceiverDelegate?, cacheDirectory: URL? = nil) {
        self.cacheDirectory = cacheDirectory
        self.delegate = delegate
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.lookupResult = nil }
        loadArtworkEnhancementSettings()
        updateArtworkEnhancementStatus(message: "ready")
        refreshArtworkCacheStats()
        // Initial enumeration must not block a foreground decode. Reconcile
        // only groups written during the scan before publishing the accounting.
        DispatchQueue.global(qos: .background).async { [weak self] in
            guard let self else { return }
            let store = OriginalArtworkStore(directory: self.albumArtCacheDirectory())
            do {
                _ = try store.audit()
                ArtworkImageCache.shared.performIO { [weak self] in
                    guard let self else { return }
                    for key in self.pendingOriginalChanges { store.refresh(key) }
                    self.pendingOriginalChanges.removeAll()
                    self.originals = store
                    if let report = try? store.audit() {
                        self.reportCacheValidation("[OriginalArtwork] ids=\(report.count) bytes=\(report.bytes) orphan=\(report.orphans) over=\(report.over)")
                    }
                }
            } catch {
                self.reportCacheValidation("[OriginalArtwork] scan failed: \(error.localizedDescription)")
            }
        }
    }

    // Owned by ArtworkImageCache.performIO. Production never deletes originals
    // to meet a quota until offline references and recoverability can be proven.
    private var originals: OriginalArtworkStore?
    private var pendingOriginalChanges: Set<String> = []

    private func originalChanged(_ id: String) {
        let key = Self.sha256(id)
        if let originals { originals.refresh(key) } else { pendingOriginalChanges.insert(key) }
    }

    private func realtimeMonoMs() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1_000)
    }

    func handleOffer(id: String) {
        guard !id.isEmpty else {
            log("[AlbumArt] invalid offer")
            return
        }
        RealtimeTraceStore.shared.record(
            stage: "albumArtOfferReceived",
            trackId: id,
            payloadType: "albumArtOffer",
            result: "received"
        )
        if !authoritativeAlbumArtID.isEmpty,
           id != authoritativeAlbumArtID {
            deferredAlbumArtOfferWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.deferredAlbumArtOfferWorkItem = nil
                guard self.authoritativeAlbumArtID == id else {
                    self.log(
                        "[AlbumArt-iOS] stale offer discarded " +
                            "id=\(id) expected=\(self.authoritativeAlbumArtID)"
                    )
                    return
                }
                self.processAlbumArtOffer(id: id)
            }
            deferredAlbumArtOfferWorkItem = workItem
            log(
                "[AlbumArt-iOS] offer deferred id=\(id) " +
                    "expected=\(authoritativeAlbumArtID)"
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: workItem)
            return
        }
        deferredAlbumArtOfferWorkItem?.cancel()
        deferredAlbumArtOfferWorkItem = nil
        processAlbumArtOffer(id: id)
    }

    private func processAlbumArtOffer(id: String) {
        log("[AlbumArt] offer id=\(id)")
        log("[AlbumArtOffer] id=\(id) currentTitle=\(delegate?.albumArtCurrentTitle ?? "-")")
        recordPredictiveOffer(id: id)
        handleAlbumArtIdentity(id)
        loadAlbumArtCacheValidations(id: id, purpose: .offer) { [weak self] hqValidation, previewValidation, _ in
            guard let self else { return }
            self.applyAlbumArtOffer(
                id: id,
                hqValidation: hqValidation,
                previewValidation: previewValidation
            )
        }
    }

    private func applyAlbumArtOffer(
        id: String,
        hqValidation: AlbumArtCacheValidation,
        previewValidation: AlbumArtCacheValidation
    ) {
        guard currentAlbumArtID == id, isExpectedAlbumArtPayload(id: id) else {
            log("[AlbumArt-iOS] stale cache lookup discarded id=\(id)")
            return
        }
        let sourceRefreshAlreadyAttempted = sourceRefreshAttemptedAlbumArtIDs.contains(id) &&
            !reuseRecentChecks
        let sourceRefreshInFlight = sourceRefreshInFlightAlbumArtIDs.contains(id)
        if sourceRefreshInFlight {
            log("[AlbumArtRefresh] refresh_already_requested id=\(id)")
            return
        }
        var reuse = false
        if let check = recentChecks[id], !forceRefreshAlbumArtIDs.contains(id),
           check.track == delegate?.albumArtCurrentTrackID,
           check.version == hqValidation.version, check.bytes == hqValidation.bytes,
           check.width == hqValidation.pixelWidth, check.height == hqValidation.pixelHeight,
           hqValidation.source == "unknown", hqValidation.valid, !hqValidation.expired,
           (0..<30).contains(validationClock() - check.checked) {
            reusableOffers += 1
            reuse = reuseRecentChecks
        }
        let hqNeedsRefresh = !reuse && AlbumArtSourceRefreshPolicy.needsRefresh(
            cacheRequiresRefresh: hqValidation.shouldRefreshOnOffer,
            refreshAttempted: sourceRefreshAlreadyAttempted,
            refreshInFlight: sourceRefreshInFlight
        )
        let previewNeedsRefresh = AlbumArtSourceRefreshPolicy.needsRefresh(
            cacheRequiresRefresh: previewValidation.shouldRefreshOnOffer,
            refreshAttempted: sourceRefreshAlreadyAttempted,
            refreshInFlight: sourceRefreshInFlight
        )

        if let image = hqValidation.image,
           hqValidation.valid,
           !hqNeedsRefresh {
            RealtimeTraceStore.shared.record(
                stage: "artworkCacheHit",
                trackId: id,
                payloadType: "hq",
                result: "hit"
            )
            cancelAlbumArtFallback()
            cancelHqAlbumArtRequest()
            recordPredictiveHqSkip(id: id, reason: "cache hit", category: .cacheHit)
            setAlbumArtDisplay(image: image, id: id, quality: .hq, reason: "offer cacheHit")
            delegate?.albumArtPublishLiveArtwork(image: image, key: id, reason: "cacheHit")
            loadEnhancedAlbumArtIfAvailable(id: id, reason: "offer cacheHit")
            let message = "[AlbumArtCache] display quality=hq id=\(id), enhance from cache"
            log(message)
            consoleLog(message)
            log("[AlbumArtRefresh] skip reason=fresh_cache id=\(id) source=\(hqValidation.source)")
            delegate?.albumArtSendCommand(cmd: "ALBUM_ART_SKIP", extra: ["id": id, "quality": "hq"])
        } else if let image = previewValidation.image,
                  previewValidation.valid,
                  !previewNeedsRefresh {
            RealtimeTraceStore.shared.record(
                stage: "artworkCacheHit",
                trackId: id,
                payloadType: "preview",
                result: "hit"
            )
            cancelAlbumArtFallback()
            setAlbumArtDisplay(image: image, id: id, quality: .preview, reason: "offer cacheHit")
            delegate?.albumArtPublishLiveArtwork(image: image, key: id, reason: "cacheHit")
            let message = "[AlbumArtCache] display quality=preview id=\(id), schedule hq"
            log(message)
            consoleLog(message)
            schedulePredictiveHqPrefetch(id: id, delay: 0.35, reason: "preview cache")
        } else if hqValidation.valid || previewValidation.valid {
            handleStaleAlbumArtCacheOffer(
                id: id,
                hqValidation: hqValidation,
                previewValidation: previewValidation
            )
        } else {
            let message = "[AlbumArtCache] invalid id=\(id), request preview"
            log(message)
            consoleLog(message)
            currentCachedAlbumArtQuality = ""
            artworkDisplayQuality = .placeholder
            updateArtworkEnhancementStatus(message: "cache miss")
            delegate?.albumArtClearLiveArtwork(reason: "cacheMiss", shouldUpdate: false)
            requestAlbumArt(id: id, quality: "preview")
            schedulePredictiveHqPrefetch(id: id, delay: 2.2, reason: "offer cache miss")
            notifyStateChanged()
        }
    }

    func handleIdentity(id: String) {
        guard !id.isEmpty else { return }
        authoritativeAlbumArtID = id
        handleAlbumArtIdentity(id)
    }

    /// Clears display and in-flight state when Sony reports that QQ Music has no active track.
    /// Cached files are deliberately retained so the same track can still use the disk cache
    /// after QQ Music creates a new media session.
    func clearCurrentIdentity(reason: String) {
        invalidateLookup()
        acceptedPreview = nil
        let previousID = currentAlbumArtID
        guard !previousID.isEmpty ||
                !authoritativeAlbumArtID.isEmpty ||
                deferredAlbumArtOfferWorkItem != nil ||
                albumArtImage != nil ||
                binaryAlbumArtExpectedChunks > 0 else {
            return
        }

        if !previousID.isEmpty {
            ArtworkEnhancementManager.shared.cancel(artworkId: previousID)
            cancelPredictiveHqPrefetch(reason: reason, oldId: previousID)
        }
        cancelAlbumArtFallback()
        cancelHqAlbumArtRequest()
        cancelProvisionalAlbumArtRefresh()
        albumArtRequestStartTimeouts.values.forEach { $0.cancel() }
        albumArtRequestStartTimeouts.removeAll()
        albumArtRequestStartRetryCounts.removeAll()
        requestedAlbumArtKeys.removeAll()
        requestedHqAlbumArtIDs.removeAll()
        forceRefreshAlbumArtIDs.removeAll()
        albumArtPreviewRetryCounts.removeAll()
        albumArtHqRetryCounts.removeAll()
        sourceRefreshAttemptedAlbumArtIDs.removeAll()
        sourceRefreshInFlightAlbumArtIDs.removeAll()
        authoritativeAlbumArtID = ""
        deferredAlbumArtOfferWorkItem?.cancel()
        deferredAlbumArtOfferWorkItem = nil
        resetAlbumArtTransfer()
        resetBinaryAlbumArtTransfer(reason: reason)

        currentAlbumArtID = ""
        albumArtImage = nil
        displayedAlbumArtID = ""
        currentCachedAlbumArtQuality = ""
        artworkDisplayQuality = .placeholder
        hqAlbumArtUnavailableReason = "-"
        hqAlbumArtUnavailableBestBytes = 0
        hqAlbumArtUnavailableBestChunks = 0
        hqAlbumArtUnavailableMinCandidateScale = 0
        artworkEnhancementABOriginalMode = false
        updateArtworkEnhancementStatus(message: "no active track")
        delegate?.albumArtClearLiveArtwork(reason: reason, shouldUpdate: false)
        log("[AlbumArt] cleared current identity reason=\(reason) oldId=\(previousID)")
        notifyStateChanged()
    }

    func handleLegacyStart(id: String, quality: String, size: Int, chunks: Int) {
        guard !id.isEmpty,
              quality == "preview" || quality == "hq" || quality == "full",
              size > 0,
              chunks > 0 else {
            resetAlbumArtTransfer()
            log("[AlbumArt] invalid start id=\(id) quality=\(quality) size=\(size) chunks=\(chunks)")
            return
        }
        guard isExpectedAlbumArtPayload(id: id) else {
            log(
                "[AlbumArt-iOS] stale legacy start discarded " +
                    "id=\(id) expected=\(authoritativeAlbumArtID)"
            )
            return
        }
        handleAlbumArtIdentity(id)
        cancelAlbumArtRequestStartTimeout(id: id, quality: quality)
        albumArtRequestStartRetryCounts.removeValue(forKey: "\(id)|\(quality)")
        resetAlbumArtTransfer()
        albumArtID = id
        albumArtQuality = quality
        albumArtExpectedSize = size
        albumArtExpectedChunks = chunks
        log("[AlbumArt] start id=\(id) quality=\(quality) chunks=\(chunks) size=\(size)")
    }

    func handleLegacyChunk(id: String, quality: String?, index: Int, base64: String?) {
        let incomingQuality = quality ?? albumArtQuality
        guard albumArtExpectedChunks > 0,
              id == albumArtID,
              incomingQuality == albumArtQuality,
              index >= 0,
              index < albumArtExpectedChunks,
              let base64,
              let chunk = Data(base64Encoded: base64) else {
            log("[AlbumArt] invalid chunk id=\(id) index=\(index)")
            return
        }
        albumArtChunks[index] = chunk
        log("[AlbumArt] chunk index=\(index) bytes=\(chunk.count)")
    }

    func handleLegacyEnd(id: String, quality: String?) {
        let incomingQuality = quality ?? albumArtQuality
        log("[AlbumArt] end received=\(albumArtChunks.count) expected=\(albumArtExpectedChunks)")
        guard id == albumArtID,
              incomingQuality == albumArtQuality else {
            log(
                "[AlbumArt] decode failed transfer mismatch " +
                    "expected=\(albumArtID)/\(albumArtQuality) actual=\(id)/\(incomingQuality)"
            )
            resetAlbumArtTransfer()
            return
        }
        finishAlbumArtTransfer(id: id, quality: incomingQuality)
    }

    func handleBinaryStart(
        id: String,
        quality: String,
        size: Int,
        chunks: Int,
        transferId: String? = nil,
        crc32: String? = nil,
        generation: Int64? = nil
    ) {
        guard !id.isEmpty,
              quality == "preview" || quality == "hq" || quality == "full",
              size > 0,
              chunks > 0 else {
            resetBinaryAlbumArtTransfer(reason: "invalid binary start")
            log("[AlbumArtBinary] invalid start")
            return
        }
        guard isExpectedAlbumArtPayload(id: id) else {
            log(
                "[AlbumArt-iOS] stale binary start discarded " +
                    "id=\(id) expected=\(authoritativeAlbumArtID)"
            )
            return
        }
        handleAlbumArtIdentity(id)
        cancelAlbumArtRequestStartTimeout(id: id, quality: quality)
        albumArtRequestStartRetryCounts.removeValue(forKey: "\(id)|\(quality)")
        resetBinaryAlbumArtTransfer()
        binaryAlbumArtID = id
        binaryAlbumArtQuality = quality
        binaryAlbumArtExpectedSize = size
        binaryAlbumArtExpectedChunks = chunks
        binaryAlbumArtTransferID = transferId ?? ""
        binaryAlbumArtExpectedCRC32 = crc32.flatMap { UInt32($0, radix: 16) }
        binaryAlbumArtGeneration = generation
        binaryAlbumArtLastPublishedProgressBucket = 0
        startBinaryAlbumArtTransferSession(id: id, quality: quality, size: size, chunks: chunks)
        RealtimeTraceStore.shared.record(
            stage: quality == "preview" ? "previewTransferStart" : "hqTransferStart",
            trackId: id,
            generation: generation,
            transferId: transferId,
            payloadType: quality,
            chunkCount: chunks,
            result: "accepted"
        )
        let message = "[AlbumArtBinary] start chunks=\(chunks)"
        log(message)
        consoleLog(message)
    }

    func handleBinaryChunk(_ data: Data) {
        guard let chunk = BLEBinaryChunkCodec.decode(data, expectedMagic: 0xA1) else {
            let message = "[AlbumArtBinary] invalid chunk"
            log(message)
            consoleLog(message)
            return
        }
        let qualityCode = chunk.kindCode
        let index = chunk.index
        let totalChunks = chunk.total
        let quality: String
        switch qualityCode {
        case 2:
            quality = "full"
        case 3:
            quality = "hq"
        default:
            quality = "preview"
        }
        guard binaryAlbumArtExpectedChunks > 0,
              totalChunks == binaryAlbumArtExpectedChunks,
              quality == binaryAlbumArtQuality,
              index >= 0,
              index < binaryAlbumArtExpectedChunks else {
            let message = "[AlbumArtBinary] invalid chunk index=\(index)"
            log(message)
            consoleLog(message)
            return
        }
        let payload = chunk.payload
        binaryAlbumArtChunks[index] = payload
        if var session = binaryAlbumArtSession,
           session.quality == quality,
           session.totalChunks == totalChunks {
            session.lastChunkAt = Date()
            session.receivedChunks.insert(index)
            session.bytesReceived += payload.count
            binaryAlbumArtSession = session
            albumArtFirstChunkTimeoutWorkItem?.cancel()
            albumArtFirstChunkTimeoutWorkItem = nil
            scheduleAlbumArtIdleChunkTimeout(id: session.id, quality: quality)
        }
        let shouldLogProgress = index == 0 ||
            index == binaryAlbumArtExpectedChunks - 1 ||
            index % 10 == 0
        if shouldLogProgress {
            let message =
                "[AlbumArtBinary] chunk index=\(index) " +
                "received=\(binaryAlbumArtChunks.count)/\(binaryAlbumArtExpectedChunks)"
            log(message)
            consoleLog(message)
        }
        let progressBucket = min(
            4,
            binaryAlbumArtChunks.count * 4 / max(binaryAlbumArtExpectedChunks, 1)
        )
        if progressBucket > binaryAlbumArtLastPublishedProgressBucket {
            binaryAlbumArtLastPublishedProgressBucket = progressBucket
            notifyStateChanged()
        }
    }

    func handleBinaryEnd(
        id: String,
        quality: String?,
        transferId: String? = nil,
        crc32: String? = nil,
        generation: Int64? = nil
    ) {
        let incomingQuality = quality ?? binaryAlbumArtQuality
        let message = "[AlbumArtBinary] end received=\(binaryAlbumArtChunks.count)"
        log(message)
        consoleLog(message)
        guard id == binaryAlbumArtID,
              incomingQuality == binaryAlbumArtQuality,
              transferId == nil || transferId == binaryAlbumArtTransferID,
              crc32 == nil || UInt32(crc32 ?? "", radix: 16) == binaryAlbumArtExpectedCRC32,
              generation == nil || generation == binaryAlbumArtGeneration else {
            let failMessage = "[AlbumArtBinary] decode failed transfer mismatch"
            log(failMessage)
            consoleLog(failMessage)
            cancelBinaryAlbumArtTransfer(reason: "transfer mismatch", shouldRetryPreview: incomingQuality == "preview")
            return
        }
        finishBinaryAlbumArtTransfer(id: id, quality: incomingQuality)
    }

    func handleBinaryError(message: String) {
        let quality = binaryAlbumArtSession?.quality ?? binaryAlbumArtQuality
        cancelBinaryAlbumArtTransfer(reason: "binary error \(message)", shouldRetryPreview: quality == "preview")
        log("[AlbumArtBinary] error \(message)")
    }

    func handleUnavailable(
        id: String,
        quality: String,
        reason: String,
        bestBytes: Int,
        bestChunks: Int,
        minCandidateScale: Int
    ) {
        guard isExpectedAlbumArtPayload(id: id) else {
            log(
                "[AlbumArt-iOS] stale unavailable discarded " +
                    "id=\(id) expected=\(authoritativeAlbumArtID)"
            )
            return
        }
        resetAlbumArtTransfer()
        resetBinaryAlbumArtTransfer(reason: "albumArtUnavailable")
        cancelAlbumArtRequestStartTimeout(id: id, quality: quality)
        requestedAlbumArtKeys.remove("\(id)|\(quality)")
        if id == currentAlbumArtID,
           quality == "hq" {
            forceRefreshAlbumArtIDs.remove(id)
            sourceRefreshInFlightAlbumArtIDs.remove(id)
            sourceRefreshAttemptedAlbumArtIDs.remove(id)
            hqAlbumArtUnavailableReason = reason
            hqAlbumArtUnavailableBestBytes = bestBytes
            hqAlbumArtUnavailableBestChunks = bestChunks
            hqAlbumArtUnavailableMinCandidateScale = minCandidateScale
            log(
                "[AlbumArt-iOS] unavailable id=\(id) quality=hq " +
                    "reason=\(reason) bestBytes=\(bestBytes) " +
                    "bestChunks=\(bestChunks) minCandidateScale=\(minCandidateScale)"
            )
            log("[NowDiag] artwork hq unavailable reason=\(reason)")
        }
        if id == currentAlbumArtID,
           quality == "preview" {
            cancelAlbumArtFallback()
            if displayedAlbumArtID != id {
                albumArtImage = nil
                displayedAlbumArtID = ""
                currentCachedAlbumArtQuality = ""
                artworkDisplayQuality = .placeholder
                updateArtworkEnhancementStatus(message: "album art unavailable")
                delegate?.albumArtClearLiveArtwork(reason: "unavailable", shouldUpdate: false)
                delegate?.albumArtUpdateLiveActivity(force: true, reason: "albumArt")
            } else {
                log("[AlbumArtCache] retain stale image after refresh unavailable id=\(id)")
            }
        }
        log("[AlbumArt] unavailable id=\(id) quality=\(quality) reason=\(reason)")
        if id == currentAlbumArtID,
           provisionalRefreshAttempts[id] != nil {
            scheduleProvisionalAlbumArtRefresh(id: id)
        }
        notifyStateChanged()
    }

    @discardableResult
    func requestCurrentPreviewAlbumArt(forceRefresh: Bool = false) -> Bool {
        let id = currentAlbumArtID
        guard !id.isEmpty else {
            log("[AlbumArt] preview request skipped reason=no artwork id")
            return false
        }
        guard delegate?.albumArtConnectionDisplayState == "connected",
              delegate?.albumArtCharacteristicReady == true else {
            log(
                "[AlbumArt] preview request skipped reason=not ready " +
                    "display=\(delegate?.albumArtConnectionDisplayState ?? "-") ready=\(delegate?.albumArtCharacteristicReady == true)"
            )
            return false
        }
        requestAlbumArt(id: id, quality: "preview", forceRefresh: forceRefresh)
        return true
    }

    @discardableResult
    func requestCurrentHqAlbumArt(forceRefresh: Bool = false) -> Bool {
        let id = currentAlbumArtID
        guard !id.isEmpty else {
            log("[NowDiag] hq artwork request skipped reason=no artwork id")
            return false
        }
        guard delegate?.albumArtConnectionDisplayState == "connected",
              delegate?.albumArtCharacteristicReady == true else {
            log(
                "[NowDiag] request HQ skipped reason=not ready " +
                    "display=\(delegate?.albumArtConnectionDisplayState ?? "-") ready=\(delegate?.albumArtCharacteristicReady == true)"
            )
            return false
        }
        let health = delegate?.albumArtConnectionHealthState ?? "disconnected"
        guard health != "stale",
              health != "disconnected" else {
            log("[NowDiag] request HQ skipped reason=unhealthy health=\(health)")
            return false
        }
        cancelStaleBinaryAlbumArtTransferIfNeeded(reason: "request found stale transfer")
        if let session = binaryAlbumArtSession,
           session.id != id {
            cancelBinaryAlbumArtTransfer(
                reason: "transfer belongs to old id old=\(session.id) new=\(id)",
                shouldRetryPreview: false
            )
        }
        guard albumArtExpectedChunks == 0,
              binaryAlbumArtExpectedChunks == 0 else {
            log("[NowDiag] request HQ skipped reason=album art transfer in progress")
            return false
        }
        requestedHqAlbumArtIDs.remove(id)
        requestedAlbumArtKeys.remove("\(id)|hq")
        log("[NowDiag] request HQ artwork id=\(id)")
        requestHqAlbumArt(id: id, forceRefresh: forceRefresh)
        return true
    }

    @discardableResult
    func forceRefreshCurrentAlbumArt() -> Bool {
        recentChecks.removeValue(forKey: currentAlbumArtID)
        invalidateLookup()
        let id = currentAlbumArtID
        guard !id.isEmpty else {
            log("[AlbumArtRefresh] force refresh skipped reason=no artwork id")
            return false
        }
        log("[AlbumArtRefresh] force refresh id=\(id)")
        ArtworkEnhancementManager.shared.cancel(artworkId: id)
        ArtworkEnhancementManager.shared.clearCachedArtwork(artworkId: id) { [weak self] in
            self?.refreshArtworkCacheStats()
            self?.log("[ArtworkEnhance] cache removed id=\(id) reason=force refresh")
        }
        requestedAlbumArtKeys.remove("\(id)|preview")
        requestedAlbumArtKeys.remove("\(id)|hq")
        requestedHqAlbumArtIDs.remove(id)
        forceRefreshAlbumArtIDs.insert(id)
        cancelProvisionalAlbumArtRefresh(clearAttemptsFor: id)
        albumArtRequestStartRetryCounts.removeValue(forKey: "\(id)|preview")
        albumArtRequestStartRetryCounts.removeValue(forKey: "\(id)|hq")
        cancelHqAlbumArtRequest()
        cancelAlbumArtFallback()
        updateArtworkEnhancementStatus(message: "force refresh pending")
        log(
            "[AlbumArtRefresh] retain current artwork while refreshing " +
                "quality=\(artworkDisplayQuality.label)"
        )
        notifyStateChanged()
        let requested = requestCurrentPreviewAlbumArt(forceRefresh: true)
        if requested {
            schedulePredictiveHqPrefetch(
                id: id,
                delay: 2.2,
                reason: "force refresh",
                forceRefresh: true
            )
        }
        return requested
    }

    func setArtworkEnhancementEnabled(_ enabled: Bool) {
        PreferencesStore.shared.artworkEnhancementEnabled = enabled
        artworkEnhancementEnabled = enabled
        artworkEnhancementABOriginalMode = false
        updateArtworkEnhancementStatus(message: enabled ? "enabled" : "disabled")
        log("[ArtworkEnhance] enabled=\(enabled)")
        guard enabled, !currentAlbumArtID.isEmpty else {
            notifyStateChanged()
            return
        }
        loadEnhancedAlbumArtIfAvailable(id: currentAlbumArtID, reason: "enable")
    }

    func setArtworkEnhancementTargetPixelSize(_ value: Int) {
        let normalized = ArtworkEnhancementManager.shared.normalizedTargetPixelSize(value)
        artworkEnhancementTargetPixelSize = normalized
        UserDefaults.standard.set(normalized, forKey: "artworkEnhancementTargetPixelSize")
        artworkEnhancementABOriginalMode = false
        updateArtworkEnhancementStatus(message: "target=\(normalized)")
        log("[ArtworkEnhance] targetPixelSize=\(normalized)")
        if artworkEnhancementEnabled, !currentAlbumArtID.isEmpty {
            startArtworkEnhancementFromCachedHq(id: currentAlbumArtID, reason: "target changed")
        }
        notifyStateChanged()
    }

    func setArtworkEnhancementSharpness(_ value: Double) {
        let normalized = ArtworkEnhancementManager.shared.normalizedSharpness(value)
        artworkEnhancementSharpness = normalized
        UserDefaults.standard.set(normalized, forKey: "artworkEnhancementSharpness")
        artworkEnhancementABOriginalMode = false
        updateArtworkEnhancementStatus(message: String(format: "sharpness=%.2f", normalized))
        log("[ArtworkEnhance] sharpness=\(String(format: "%.2f", normalized))")
        if artworkEnhancementEnabled, !currentAlbumArtID.isEmpty {
            startArtworkEnhancementFromCachedHq(id: currentAlbumArtID, reason: "sharpness changed")
        }
        notifyStateChanged()
    }

    func clearEnhancedArtworkCache() {
        ArtworkEnhancementManager.shared.clearCache { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshArtworkCacheStats()
                self.updateArtworkEnhancementStatus(message: "cache cleared")
                self.log("[ArtworkEnhance] cache cleared")
                self.notifyStateChanged()
            }
        }
    }

    func rebuildCurrentEnhancedArtwork() {
        guard !currentAlbumArtID.isEmpty else {
            updateArtworkEnhancementStatus(message: "no current artwork")
            notifyStateChanged()
            return
        }
        artworkEnhancementABOriginalMode = false
        startArtworkEnhancementFromCachedHq(id: currentAlbumArtID, reason: "debug rebuild")
    }

    func toggleArtworkEnhancementABComparison() {
        guard !currentAlbumArtID.isEmpty else { return }
        let id = currentAlbumArtID
        artworkEnhancementABOriginalMode.toggle()
        guard artworkEnhancementABOriginalMode else {
            loadEnhancedAlbumArtIfAvailable(id: id, reason: "A/B enhanced", comparison: true)
            return
        }
        enhancementRevision &+= 1
        let revision = enhancementRevision
        ArtworkImageCache.shared.performIO { [weak self] in
            guard let self else { return }
            let hq = self.validateCachedAlbumArt(id: id, preferredQuality: "hq")
            DispatchQueue.main.async { [weak self] in
                guard let self, self.enhancementRevision == revision, self.currentAlbumArtID == id,
                      self.artworkEnhancementABOriginalMode else { return }
                if let hq {
                    self.setAlbumArtDisplay(image: hq.image, id: id, quality: .hq,
                                            reason: "A/B original", force: true)
                    self.updateArtworkEnhancementStatus(message: "A/B original HQ")
                } else {
                    self.artworkEnhancementABOriginalMode = false
                    self.loadEnhancedAlbumArtIfAvailable(id: id, reason: "A/B enhanced", comparison: true)
                }
                self.notifyStateChanged()
            }
        }
    }

    func resetForReconnect(reason: String) {
        invalidateLookup()
        acceptedPreview = nil
        sessionRevision &+= 1
        recentChecks.removeAll()
        enhancementRevision &+= 1
        resetAlbumArtTransfer()
        resetBinaryAlbumArtTransfer(reason: reason)
        binaryAlbumArtRetryCounts.removeAll()
        requestedAlbumArtKeys.removeAll()
        requestedHqAlbumArtIDs.removeAll()
        forceRefreshAlbumArtIDs.removeAll()
        sourceRefreshAttemptedAlbumArtIDs.removeAll()
        sourceRefreshInFlightAlbumArtIDs.removeAll()
        cancelHqAlbumArtRequest()
        cancelProvisionalAlbumArtRefresh()
        predictivePendingHqId = ""
        notifyStateChanged()
    }

    func resetForConnectionLoss(reason: String) {
        resetForReconnect(reason: reason)
    }

    func snapshot() -> AlbumArtSnapshot {
        AlbumArtSnapshot(
            id: currentAlbumArtID,
            image: albumArtImage,
            displayQuality: artworkDisplayQuality,
            displayPixelWidth: albumArtImage?.pixelWidth ?? 0,
            displayPixelHeight: albumArtImage?.pixelHeight ?? 0,
            enhancementStatus: artworkEnhancementStatus,
            caches: makeArtworkCacheDiagnostics(id: currentAlbumArtID),
            hqUnavailableReason: hqAlbumArtUnavailableReason,
            hqUnavailableBestBytes: hqAlbumArtUnavailableBestBytes,
            hqUnavailableBestChunks: hqAlbumArtUnavailableBestChunks,
            hqUnavailableMinCandidateScale: hqAlbumArtUnavailableMinCandidateScale,
            transfer: makeAlbumArtTransferDiagnosticSnapshot(),
            predictive: makePredictiveAlbumArtSnapshot()
        )
    }

    /// Hot-path state used by the main player UI. Unlike `snapshot()`, this
    /// never inspects artwork files or metadata on disk.
    func transferSnapshot() -> AlbumArtTransferDiagnosticSnapshot {
        makeAlbumArtTransferDiagnosticSnapshot()
    }

    private func finishAlbumArtTransfer(id: String, quality: String) {
        let missingIndexes = (0..<albumArtExpectedChunks).filter { albumArtChunks[$0] == nil }
        log("[AlbumArt] missing indexes=\(missingIndexes)")
        guard albumArtExpectedChunks > 0,
              missingIndexes.isEmpty,
              albumArtChunks.count == albumArtExpectedChunks else {
            log("[AlbumArt] decode failed")
            resetAlbumArtTransfer()
            return
        }

        var jpegData = Data()
        jpegData.reserveCapacity(albumArtExpectedSize)
        for index in 0..<albumArtExpectedChunks {
            guard let chunk = albumArtChunks[index] else {
                log("[AlbumArt] decode failed missing chunk index=\(index)")
                resetAlbumArtTransfer()
                return
            }
            jpegData.append(chunk)
        }

        guard jpegData.count == albumArtExpectedSize else {
            log("[AlbumArt] decode failed")
            resetAlbumArtTransfer()
            return
        }

        let decodeToken = UUID()
        albumArtDecodeToken = decodeToken
        let decodeStartedMonoMs = realtimeMonoMs()
        RealtimeTraceStore.shared.record(
            stage: quality == "preview" ? "previewDecodeStart" : "hqDecodeStart",
            monoMs: decodeStartedMonoMs,
            trackId: id,
            payloadType: quality,
            result: "started"
        )
        decodeReceivedArtwork(jpegData, id: id, quality: quality) { [weak self] image, previewArea in
            guard let self,
                  self.albumArtDecodeToken == decodeToken,
                  self.currentAlbumArtID == id,
                  self.isExpectedAlbumArtPayload(id: id) else {
                return
            }
            guard let image else {
                self.log("[AlbumArt] decode failed")
                self.resetAlbumArtTransfer()
                return
            }
            let decodeEndedMonoMs = self.realtimeMonoMs()
            RealtimeTraceStore.shared.record(
                stage: quality == "preview" ? "previewDecodeEnd" : "hqDecodeEnd",
                monoMs: decodeEndedMonoMs,
                trackId: id,
                payloadType: quality,
                processingMs: max(decodeEndedMonoMs - decodeStartedMonoMs, 0),
                result: "success"
            )
            self.finishDecodedAlbumArt(
                id: id,
                quality: quality,
                data: jpegData,
                image: image,
                source: "transfer", previewArea: previewArea
            )
            self.resetAlbumArtTransfer()
        }
    }

    private func finishBinaryAlbumArtTransfer(id: String, quality: String) {
        let missing = (0..<binaryAlbumArtExpectedChunks).filter {
            binaryAlbumArtChunks[$0] == nil
        }
        guard binaryAlbumArtExpectedChunks > 0,
              missing.isEmpty,
              binaryAlbumArtChunks.count == binaryAlbumArtExpectedChunks else {
            let message =
                "[AlbumArtBinary] decode failed received=\(binaryAlbumArtChunks.count) " +
                "expected=\(binaryAlbumArtExpectedChunks)"
            log(message)
            consoleLog(message)
            if requestBinaryAlbumArtRetry(
                missing: missing,
                retryAll: missing.count > 32,
                reason: "missing chunks"
            ) {
                return
            }
            cancelBinaryAlbumArtTransfer(reason: "end before all chunks", shouldRetryPreview: quality == "preview")
            return
        }

        var jpegData = Data()
        jpegData.reserveCapacity(binaryAlbumArtExpectedSize)
        for index in 0..<binaryAlbumArtExpectedChunks {
            guard let chunk = binaryAlbumArtChunks[index] else {
                let message = "[AlbumArtBinary] decode failed missing index=\(index)"
                log(message)
                consoleLog(message)
                cancelBinaryAlbumArtTransfer(reason: "missing chunk \(index)", shouldRetryPreview: quality == "preview")
                return
            }
            jpegData.append(chunk)
        }
        guard jpegData.count == binaryAlbumArtExpectedSize,
              binaryAlbumArtExpectedCRC32 == nil ||
                Self.crc32(jpegData) == binaryAlbumArtExpectedCRC32 else {
            let message = "[AlbumArtBinary] decode failed"
            log(message)
            consoleLog(message)
            if requestBinaryAlbumArtRetry(
                missing: [],
                retryAll: true,
                reason: "size or crc mismatch"
            ) {
                return
            }
            cancelBinaryAlbumArtTransfer(reason: "decode failed", shouldRetryPreview: quality == "preview")
            return
        }
        cancelAlbumArtTransferTimeouts()
        albumArtTransferState = "decoding"
        let decodeToken = UUID()
        albumArtDecodeToken = decodeToken
        let decodeStartedMonoMs = realtimeMonoMs()
        RealtimeTraceStore.shared.record(
            stage: quality == "preview" ? "previewDecodeStart" : "hqDecodeStart",
            monoMs: decodeStartedMonoMs,
            trackId: id,
            generation: binaryAlbumArtGeneration,
            transferId: binaryAlbumArtTransferID,
            payloadType: quality,
            result: "started"
        )
        decodeReceivedArtwork(jpegData, id: id, quality: quality) { [weak self] image, previewArea in
            guard let self,
                  self.albumArtDecodeToken == decodeToken,
                  self.currentAlbumArtID == id,
                  self.isExpectedAlbumArtPayload(id: id) else {
                return
            }
            guard let image else {
                if self.requestBinaryAlbumArtRetry(
                    missing: [],
                    retryAll: true,
                    reason: "jpeg decode failed"
                ) {
                    return
                }
                self.cancelBinaryAlbumArtTransfer(
                    reason: "jpeg decode failed",
                    shouldRetryPreview: quality == "preview"
                )
                return
            }
            let decodeEndedMonoMs = self.realtimeMonoMs()
            RealtimeTraceStore.shared.record(
                stage: quality == "preview" ? "previewDecodeEnd" : "hqDecodeEnd",
                monoMs: decodeEndedMonoMs,
                trackId: id,
                generation: self.binaryAlbumArtGeneration,
                transferId: self.binaryAlbumArtTransferID,
                payloadType: quality,
                processingMs: max(decodeEndedMonoMs - decodeStartedMonoMs, 0),
                result: "success"
            )
            self.binaryAlbumArtRetryCounts.removeValue(
                forKey: self.binaryAlbumArtTransferID
            )
            self.finishDecodedAlbumArt(
                id: id,
                quality: quality,
                data: jpegData,
                image: image,
                source: "binary", previewArea: previewArea
            )
            RealtimeTraceStore.shared.record(
                stage: quality == "preview" ? "previewTransferEnd" : "hqTransferEnd",
                trackId: id,
                generation: self.binaryAlbumArtGeneration,
                transferId: self.binaryAlbumArtTransferID,
                payloadType: quality,
                chunkCount: self.binaryAlbumArtExpectedChunks,
                result: "success"
            )
            let message = "[AlbumArtBinary] decode success bytes=\(jpegData.count)"
            self.log(message)
            self.consoleLog(message)
            let completeMessage =
                "[AlbumArt-iOS] transfer complete id=\(id) quality=\(quality) " +
                "bytes=\(jpegData.count)"
            self.log(completeMessage)
            self.consoleLog(completeMessage)
            self.albumArtLastFailureReason = "-"
            self.resetBinaryAlbumArtTransfer(reason: "complete")
        }
    }

    @discardableResult
    private func requestBinaryAlbumArtRetry(
        missing: [Int],
        retryAll: Bool,
        reason: String
    ) -> Bool {
        let transferID = binaryAlbumArtTransferID
        guard !transferID.isEmpty,
              !binaryAlbumArtID.isEmpty else { return false }
        let count = binaryAlbumArtRetryCounts[transferID] ?? 0
        guard count < 1 else { return false }
        binaryAlbumArtRetryCounts[transferID] = count + 1
        cancelAlbumArtTransferTimeouts()
        scheduleAlbumArtTotalTimeout(
            id: binaryAlbumArtID,
            quality: binaryAlbumArtQuality
        )
        delegate?.albumArtSendCommand(
            cmd: "RETRY_TRANSFER",
            extra: [
                "kind": "albumArt",
                "trackId": binaryAlbumArtID,
                "transferId": transferID,
                "missing": missing,
                "retryAll": retryAll
            ]
        )
        log(
            "[AlbumArtBinary] retry reason=\(reason) " +
                "retryAll=\(retryAll) missing=\(missing.count)"
        )
        return true
    }

    private func decodeReceivedArtwork(_ data: Data, id: String, quality: String,
                                       completion: @escaping (UIImage?, Int) -> Void) {
        let accepted = acceptedPreview
        let revision = diskRevision
        ArtworkImageCache.shared.performIO { [weak self] in
            guard let self else { return }
            let image = ArtworkImageCache.downsampledImage(data: data,
                maximumPixelSize: ArtworkImageCache.mainArtworkMaximumPixelSize)
            var area = 0
            if quality == "hq" {
                if let accepted, accepted.id == id {
                    area = accepted.width * accepted.height
                } else if let metadata = self.cachedAlbumArtMetadata(id: id, quality: "preview") {
                    area = metadata.pixelWidth * metadata.pixelHeight
                }
            }
            let previewArea = area
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                completion(revision == self.diskRevision ? image : nil, previewArea)
            }
        }
    }

    private func finishDecodedAlbumArt(
        id: String,
        quality: String,
        data: Data,
        image: UIImage,
        source: String, previewArea: Int
    ) {
        let disposition = AlbumArtPlaceholderPolicy.disposition(
            image: image,
            dataSize: data.count
        )
        if disposition == .provisional {
            let prefix = source == "binary" ? "[AlbumArtBinary]" : "[AlbumArt]"
            let message =
                "\(prefix) QQ fallback artwork rejected as terminal " +
                "id=\(id) quality=\(quality)"
            log(message)
            if source == "binary" {
                consoleLog(message)
            }
            requestedAlbumArtKeys.remove("\(id)|\(quality)")
            if quality == "hq" || quality == "full" {
                requestedHqAlbumArtIDs.remove(id)
            }
            // The provisional payload has never been written. Retain any verified original.
            forceRefreshAlbumArtIDs.remove(id)
            sourceRefreshInFlightAlbumArtIDs.remove(id)
            sourceRefreshAttemptedAlbumArtIDs.remove(id)
            recentChecks.removeValue(forKey: id)
            if id == currentAlbumArtID {
                updateArtworkEnhancementStatus(message: "waiting for real artwork")
                scheduleProvisionalAlbumArtRefresh(id: id)
            }
            notifyStateChanged()
            return
        }

        cancelProvisionalAlbumArtRefresh(clearAttemptsFor: id)
        if quality == "hq", image.pixelWidth * image.pixelHeight <= previewArea {
            log("[AlbumArtHQ] ignored reason=no visual upgrade")
            requestedHqAlbumArtIDs.remove(id)
            forceRefreshAlbumArtIDs.remove(id)
            sourceRefreshInFlightAlbumArtIDs.remove(id)
            requestedAlbumArtKeys.remove("\(id)|\(quality)")
            if source == "binary" {
                resetBinaryAlbumArtTransfer(reason: "complete hq no visual upgrade")
            }
            return
        }

        if quality == "preview" { acceptedPreview = (id, image.pixelWidth, image.pixelHeight) }
        saveAlbumArt(data, id: id, quality: quality, image: image)
        if id == currentAlbumArtID {
            if quality == "hq" || artworkDisplayQuality < .hq {
                cancelAlbumArtFallback()
                setAlbumArtDisplay(image: image, id: id, quality: artworkQuality(from: quality), reason: "\(source) \(quality)")
                delegate?.albumArtPublishLiveArtwork(image: image, key: id, reason: quality)
            }
            if quality == "hq" {
                startArtworkEnhancementIfNeeded(id: id, sourceData: data, sourceImage: image, reason: source == "binary" ? "binary hq received" : "hq received")
            }
        }
        writeAlbumArtDiagnostics(id: id, quality: quality, data: data, image: image)
        requestedAlbumArtKeys.remove("\(id)|\(quality)")
        log("[AlbumArt] \(quality) decode success")
        log("[AlbumArt] decode success imageSize=\(image.pixelWidth)x\(image.pixelHeight)")
        albumArtPreviewRetryCount = 0
        if quality == "preview" {
            schedulePredictiveHqPrefetch(
                id: id,
                delay: 0.05,
                reason: "preview complete",
                forceRefresh: forceRefreshAlbumArtIDs.contains(id)
            )
        } else if quality == "hq" || quality == "full" {
            forceRefreshAlbumArtIDs.remove(id)
            sourceRefreshInFlightAlbumArtIDs.remove(id)
            // A successful refresh may expire without another identity change.
            // In the opt-in policy the versioned cache, not this one-shot fence,
            // decides whether a future offer should initiate a fresh check.
            if reuseRecentChecks { sourceRefreshAttemptedAlbumArtIDs.remove(id) }
            recordPredictiveHqReady(id: id)
        }
        notifyStateChanged()
    }

    private func handleAlbumArtIdentity(_ id: String) {
        guard !id.isEmpty, id != currentAlbumArtID else { return }

        if !currentAlbumArtID.isEmpty {
            ArtworkEnhancementManager.shared.cancel(artworkId: currentAlbumArtID)
            cancelPredictiveHqPrefetch(reason: "track changed", oldId: currentAlbumArtID)
        }
        currentAlbumArtID = id
        forceRefreshAlbumArtIDs.removeAll()
        cancelProvisionalAlbumArtRefresh()
        albumArtDecodeToken = nil
        invalidateLookup()
        acceptedPreview = nil
        currentCachedAlbumArtQuality = ""
        artworkDisplayQuality = .placeholder
        hqAlbumArtUnavailableReason = "-"
        hqAlbumArtUnavailableBestBytes = 0
        hqAlbumArtUnavailableBestChunks = 0
        hqAlbumArtUnavailableMinCandidateScale = 0
        artworkEnhancementABOriginalMode = false
        updateArtworkEnhancementStatus(message: "track changed")
        delegate?.albumArtClearLiveArtwork(reason: "track changed", shouldUpdate: false)
        requestedAlbumArtKeys.removeAll()
        requestedHqAlbumArtIDs.removeAll()
        albumArtPreviewRetryCount = 0
        albumArtPreviewRetryCounts.removeAll()
        albumArtHqRetryCounts.removeAll()
        binaryAlbumArtRetryCounts.removeAll()
        sourceRefreshAttemptedAlbumArtIDs.removeAll()
        sourceRefreshInFlightAlbumArtIDs.removeAll()
        resetAlbumArtTransfer()
        resetBinaryAlbumArtTransfer(reason: "track changed")
        cancelHqAlbumArtRequest()

        loadAlbumArtCacheValidations(id: id, purpose: .display) { [weak self] hq, preview, legacy in
            guard let self, self.currentAlbumArtID == id else { return }
            let selected: AlbumArtCacheValidation? = {
                if hq.shouldDisplayWhileRefreshing { return hq }
                if preview.shouldDisplayWhileRefreshing { return preview }
                if legacy.shouldDisplayWhileRefreshing { return legacy }
                return nil
            }()
            if let selected, let image = selected.image {
                self.cancelAlbumArtFallback()
                self.setAlbumArtDisplay(
                    image: image,
                    id: id,
                    quality: self.artworkQuality(from: selected.quality),
                    reason: "identity cacheHit"
                )
                self.delegate?.albumArtPublishLiveArtwork(
                    image: image,
                    key: id,
                    reason: "cacheHit"
                )
                if selected.quality == "hq" {
                    self.loadEnhancedAlbumArtIfAvailable(
                        id: id,
                        reason: "identity hq cacheHit"
                    )
                }
                self.log("[AlbumArtCache] hit id=\(id)")
            } else {
                self.log("[AlbumArtCache] miss id=\(id)")
                self.scheduleAlbumArtFallback(id: id)
            }
            self.notifyStateChanged()
        }
        notifyStateChanged()
    }

    private func isExpectedAlbumArtPayload(id: String) -> Bool {
        authoritativeAlbumArtID.isEmpty || authoritativeAlbumArtID == id
    }

    private func resetAlbumArtTransfer() {
        albumArtDecodeToken = nil
        albumArtID = ""
        albumArtQuality = ""
        albumArtExpectedSize = 0
        albumArtExpectedChunks = 0
        albumArtChunks.removeAll()
    }

    private func resetBinaryAlbumArtTransfer(reason: String = "reset") {
        albumArtDecodeToken = nil
        cancelAlbumArtTransferTimeouts()
        if binaryAlbumArtExpectedChunks > 0, reason != "reset" {
            let message = "[AlbumArt-iOS] cancel in-flight reason=\(reason)"
            log(message)
            consoleLog(message)
        }
        binaryAlbumArtID = ""
        binaryAlbumArtQuality = ""
        binaryAlbumArtExpectedSize = 0
        binaryAlbumArtExpectedChunks = 0
        binaryAlbumArtTransferID = ""
        binaryAlbumArtExpectedCRC32 = nil
        binaryAlbumArtGeneration = nil
        binaryAlbumArtChunks.removeAll()
        binaryAlbumArtLastPublishedProgressBucket = -1
        binaryAlbumArtSession = nil
        albumArtTransferState = "idle"
        albumArtCurrentTransferQuality = "-"
        notifyStateChanged()
    }

    private func startBinaryAlbumArtTransferSession(id: String, quality: String, size: Int, chunks: Int) {
        binaryAlbumArtSession = AlbumArtTransferSession(
            id: id,
            quality: quality,
            totalChunks: chunks,
            startedAt: Date(),
            lastChunkAt: nil,
            receivedChunks: [],
            bytesReceived: 0
        )
        albumArtTransferState = "receiving"
        albumArtCurrentTransferQuality = quality
        albumArtLastFailureReason = "-"
        scheduleAlbumArtFirstChunkTimeout(id: id, quality: quality)
        scheduleAlbumArtTotalTimeout(id: id, quality: quality)
        let message =
            "[AlbumArt-iOS] transfer start id=\(id) quality=\(quality) " +
            "chunks=\(chunks) bytes=\(size)"
        log(message)
        consoleLog(message)
        notifyStateChanged()
    }

    private func cancelAlbumArtTransferTimeouts() {
        albumArtFirstChunkTimeoutWorkItem?.cancel()
        albumArtFirstChunkTimeoutWorkItem = nil
        albumArtIdleChunkTimeoutWorkItem?.cancel()
        albumArtIdleChunkTimeoutWorkItem = nil
        albumArtTotalTimeoutWorkItem?.cancel()
        albumArtTotalTimeoutWorkItem = nil
    }

    private func scheduleAlbumArtFirstChunkTimeout(id: String, quality: String) {
        albumArtFirstChunkTimeoutWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  let session = self.binaryAlbumArtSession,
                  session.id == id,
                  session.quality == quality,
                  session.receivedCount == 0 else {
                return
            }
            self.log("[AlbumArt-iOS] first chunk timeout id=\(id) quality=\(quality)")
            self.cancelBinaryAlbumArtTransfer(reason: "first chunk timeout", shouldRetryPreview: quality == "preview")
        }
        albumArtFirstChunkTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(ALBUM_ART_FIRST_CHUNK_TIMEOUT_MS)), execute: workItem)
    }

    private func scheduleAlbumArtIdleChunkTimeout(id: String, quality: String) {
        albumArtIdleChunkTimeoutWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  let session = self.binaryAlbumArtSession,
                  session.id == id,
                  session.quality == quality,
                  session.receivedCount > 0 else {
                return
            }
            self.log(
                "[AlbumArt-iOS] idle chunk timeout id=\(id) " +
                    "received=\(session.receivedCount)/\(session.totalChunks)"
            )
            self.cancelBinaryAlbumArtTransfer(reason: "idle chunk timeout", shouldRetryPreview: quality == "preview")
        }
        albumArtIdleChunkTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(ALBUM_ART_IDLE_CHUNK_TIMEOUT_MS)), execute: workItem)
    }

    private func scheduleAlbumArtTotalTimeout(id: String, quality: String) {
        albumArtTotalTimeoutWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  let session = self.binaryAlbumArtSession,
                  session.id == id,
                  session.quality == quality else {
                return
            }
            self.log(
                "[AlbumArt-iOS] total timeout id=\(id) " +
                    "received=\(session.receivedCount)/\(session.totalChunks)"
            )
            self.cancelBinaryAlbumArtTransfer(reason: "total timeout", shouldRetryPreview: quality == "preview")
        }
        albumArtTotalTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(ALBUM_ART_TOTAL_TIMEOUT_MS)), execute: workItem)
    }

    @discardableResult
    private func cancelStaleBinaryAlbumArtTransferIfNeeded(reason: String) -> Bool {
        guard let session = binaryAlbumArtSession else { return false }
        let now = Date()
        let elapsedMs = Int64(now.timeIntervalSince(session.startedAt) * 1_000)
        if session.receivedCount == 0, elapsedMs >= ALBUM_ART_FIRST_CHUNK_TIMEOUT_MS {
            cancelBinaryAlbumArtTransfer(reason: "\(reason): first chunk timeout", shouldRetryPreview: false)
            return true
        }
        if let lastChunkAt = session.lastChunkAt {
            let idleMs = Int64(now.timeIntervalSince(lastChunkAt) * 1_000)
            if idleMs >= ALBUM_ART_IDLE_CHUNK_TIMEOUT_MS {
                cancelBinaryAlbumArtTransfer(reason: "\(reason): idle chunk timeout", shouldRetryPreview: false)
                return true
            }
        }
        if elapsedMs >= ALBUM_ART_TOTAL_TIMEOUT_MS {
            cancelBinaryAlbumArtTransfer(reason: "\(reason): total timeout", shouldRetryPreview: false)
            return true
        }
        return false
    }

    private func cancelBinaryAlbumArtTransfer(reason: String, shouldRetryPreview: Bool) {
        guard let session = binaryAlbumArtSession else {
            resetBinaryAlbumArtTransfer(reason: reason)
            return
        }
        let received = session.receivedCount
        let total = session.totalChunks
        let id = session.id
        let quality = session.quality
        binaryAlbumArtRetryCounts.removeValue(forKey: binaryAlbumArtTransferID)
        requestedAlbumArtKeys.remove("\(id)|\(quality)")
        cancelAlbumArtTransferTimeouts()
        binaryAlbumArtID = ""
        binaryAlbumArtQuality = ""
        binaryAlbumArtExpectedSize = 0
        binaryAlbumArtExpectedChunks = 0
        binaryAlbumArtChunks.removeAll()
        binaryAlbumArtSession = nil
        albumArtCurrentTransferQuality = quality
        albumArtLastFailureReason = reason
        albumArtTransferState = reason.contains("timeout") ? "timeout" : "failed"
        if quality == "hq" {
            albumArtHqRetryCounts[id] = (albumArtHqRetryCounts[id] ?? 0) + 1
        }
        let message =
            "[AlbumArt-iOS] transfer cancelled reason=\(reason) id=\(id) " +
            "quality=\(quality) received=\(received)/\(total)"
        log(message)
        consoleLog(message)
        if shouldRetryPreview, quality == "preview" {
            retryAlbumArtPreviewAfterTimeout(id: id, reason: reason)
        }
        notifyStateChanged()
    }

    private func retryAlbumArtPreviewAfterTimeout(id: String, reason: String) {
        guard id == currentAlbumArtID else { return }
        let count = albumArtPreviewRetryCounts[id] ?? 0
        guard count < 1 else {
            log("[AlbumArt-iOS] retry skipped reason=max retry reached id=\(id)")
            return
        }
        albumArtPreviewRetryCounts[id] = count + 1
        log("[AlbumArt-iOS] retry preview id=\(id) attempt=\(count + 1) reason=\(reason)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self,
                  self.currentAlbumArtID == id,
                  self.displayedAlbumArtID != id else {
                return
            }
            self.requestedAlbumArtKeys.remove("\(id)|preview")
            self.requestAlbumArt(id: id, quality: "preview")
        }
    }

    private func makeAlbumArtTransferDiagnosticSnapshot() -> AlbumArtTransferDiagnosticSnapshot {
        AlbumArtTransferDiagnosticSnapshot(
            state: albumArtTransferState,
            quality: albumArtCurrentTransferQuality,
            receivedChunks: binaryAlbumArtSession?.receivedCount ?? binaryAlbumArtChunks.count,
            totalChunks: binaryAlbumArtSession?.totalChunks ?? binaryAlbumArtExpectedChunks,
            lastFailureReason: albumArtLastFailureReason,
            previewRetryCount: albumArtPreviewRetryCounts[currentAlbumArtID] ?? 0,
            hqRetryCount: albumArtHqRetryCounts[currentAlbumArtID] ?? 0
        )
    }

    private func makePredictiveAlbumArtSnapshot() -> PredictiveAlbumArtSnapshot {
        PredictiveAlbumArtSnapshot(
            lastAlbumArtId: predictiveLastAlbumArtId,
            pendingHq: !predictivePendingHqId.isEmpty,
            pendingHqId: predictivePendingHqId,
            lastSkipReason: predictiveLastSkipReason,
            offerCount: predictiveOfferCount,
            hqPrefetchScheduled: predictiveHqPrefetchScheduled,
            hqPrefetchSent: predictiveHqPrefetchSent,
            hqPrefetchSkippedCacheHit: predictiveHqPrefetchSkippedCacheHit,
            hqPrefetchSkippedInFlight: predictiveHqPrefetchSkippedInFlight,
            hqPrefetchSkippedNotConnected: predictiveHqPrefetchSkippedNotConnected,
            hqPrefetchCancelledTrackChanged: predictiveHqPrefetchCancelledTrackChanged,
            hqArrivedBeforeDisplayCount: predictiveHqArrivedBeforeDisplayCount,
            avgOfferToHqRequestMs: averageMs(
                total: predictiveOfferToHqRequestTotalMs,
                count: predictiveOfferToHqRequestCount
            ),
            avgOfferToHqReadyMs: averageMs(
                total: predictiveOfferToHqReadyTotalMs,
                count: predictiveOfferToHqReadyCount
            ),
            lastOfferToHqRequestMs: predictiveLastOfferToHqRequestMs,
            lastOfferToHqReadyMs: predictiveLastOfferToHqReadyMs
        )
    }

    private func averageMs(total: Int, count: Int) -> Int {
        count > 0 ? total / count : 0
    }

    private func schedulePredictiveHqPrefetch(
        id: String,
        delay: TimeInterval,
        reason: String,
        forceRefresh: Bool = false
    ) {
        scheduleHqAlbumArtRequest(
            id: id,
            delay: delay,
            reason: reason,
            predictive: true,
            forceRefresh: forceRefresh
        )
    }

    private enum PredictiveHqSkipCategory {
        case cacheHit
        case inFlight
        case notConnected
    }

    private func recordPredictiveOffer(id: String) {
        predictiveLastAlbumArtId = id
        predictiveOfferCount += 1
        predictiveOfferTimes[id] = Date()
        log("[PredictiveAlbumArt] offer id=\(id)")
    }

    private func recordPredictiveHqRequest(id: String) {
        let now = Date()
        predictiveHqRequestTimes[id] = now
        if let offeredAt = predictiveOfferTimes[id] {
            let elapsedMs = max(0, Int(now.timeIntervalSince(offeredAt) * 1_000))
            predictiveLastOfferToHqRequestMs = elapsedMs
            predictiveOfferToHqRequestTotalMs += elapsedMs
            predictiveOfferToHqRequestCount += 1
            log("[PredictiveAlbumArt] offerToHqRequestMs=\(elapsedMs) id=\(id)")
        }
    }

    private func recordPredictiveHqReady(id: String) {
        let now = Date()
        if let offeredAt = predictiveOfferTimes[id] {
            let elapsedMs = max(0, Int(now.timeIntervalSince(offeredAt) * 1_000))
            predictiveLastOfferToHqReadyMs = elapsedMs
            predictiveOfferToHqReadyTotalMs += elapsedMs
            predictiveOfferToHqReadyCount += 1
            log("[PredictiveAlbumArt] hq ready id=\(id) offerToHqReadyMs=\(elapsedMs)")
        }
        if let requestedAt = predictiveHqRequestTimes[id] {
            let elapsedMs = max(0, Int(now.timeIntervalSince(requestedAt) * 1_000))
            log("[PredictiveAlbumArt] hq ready id=\(id) requestToHqReadyMs=\(elapsedMs)")
        }
        if artworkDisplayQuality == .placeholder {
            predictiveHqArrivedBeforeDisplayCount += 1
        }
        predictiveHqRequestTimes[id] = nil
    }

    private func recordPredictiveHqSkip(id: String, reason: String, category: PredictiveHqSkipCategory) {
        predictiveLastSkipReason = reason
        switch category {
        case .cacheHit:
            predictiveHqPrefetchSkippedCacheHit += 1
        case .inFlight:
            predictiveHqPrefetchSkippedInFlight += 1
        case .notConnected:
            predictiveHqPrefetchSkippedNotConnected += 1
        }
        log("[PredictiveAlbumArt] skip hq id=\(id) reason=\(reason)")
    }

    private func cancelPredictiveHqPrefetch(reason: String, oldId: String) {
        guard !oldId.isEmpty else { return }
        if hqAlbumArtWorkItem != nil || predictivePendingHqId == oldId {
            predictiveHqPrefetchCancelledTrackChanged += 1
            log("[PredictiveAlbumArt] cancel pending reason=\(reason) id=\(oldId)")
        }
        predictivePendingHqId = ""
        predictiveOfferTimes[oldId] = nil
        predictiveHqRequestTimes[oldId] = nil
    }

    private func isPredictiveHqConnectionReady() -> Bool {
        let statusReady = delegate?.albumArtConnectionStatus == "已连接" ||
            delegate?.albumArtConnectionDisplayState == "connected"
        guard statusReady,
              delegate?.albumArtCharacteristicReady == true else {
            return false
        }
        let health = delegate?.albumArtConnectionHealthState ?? "disconnected"
        return health != "stale" && health != "disconnected" && health != "reconnecting"
    }

    private func scheduleAlbumArtFallback(id: String) {
        cancelAlbumArtFallback()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  self.currentAlbumArtID == id,
                  self.artworkDisplayQuality == .placeholder else {
                return
            }
            self.albumArtImage = nil
            self.displayedAlbumArtID = ""
            self.currentCachedAlbumArtQuality = ""
            self.updateArtworkEnhancementStatus(message: "fallback default")
            self.delegate?.albumArtClearLiveArtwork(reason: "fallback default", shouldUpdate: false)
            self.delegate?.albumArtUpdateLiveActivity(force: true, reason: "albumArt")
            self.log("[AlbumArt] fallback default id=\(id)")
            self.notifyStateChanged()
        }
        albumArtFallbackWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: workItem)
    }

    private func cancelAlbumArtFallback() {
        albumArtFallbackWorkItem?.cancel()
        albumArtFallbackWorkItem = nil
    }

    private func scheduleHqAlbumArtRequest(
        id: String,
        delay: TimeInterval = 1.8,
        reason: String = "standard",
        predictive: Bool = false,
        forceRefresh: Bool = false
    ) {
        guard id == currentAlbumArtID else { return }
        guard forceRefresh || artworkDisplayQuality < .hq else {
            if predictive {
                recordPredictiveHqSkip(id: id, reason: "cache hit", category: .cacheHit)
            }
            return
        }
        guard !requestedHqAlbumArtIDs.contains(id),
              !requestedAlbumArtKeys.contains("\(id)|hq") else {
            if predictive {
                recordPredictiveHqSkip(id: id, reason: "in flight", category: .inFlight)
            }
            return
        }
        if predictive, !isPredictiveHqConnectionReady() {
            predictivePendingHqId = id
            recordPredictiveHqSkip(id: id, reason: "not connected", category: .notConnected)
            return
        }
        cancelHqAlbumArtRequest()
        let timing = predictive ? nil : delegate?.albumArtEffectiveHqDelay(delay)
        let baseDelay = timing?.delay ?? delay
        let effectiveDelay = baseDelay * PreferencesStore.shared.playbackPerformanceMode.hqDelayMultiplier
        let deferred = timing?.deferred ?? false
        let workItem = DispatchWorkItem { [weak self] in
            self?.requestHqAlbumArt(
                id: id,
                reason: reason,
                predictive: predictive,
                forceRefresh: forceRefresh
            )
        }
        hqAlbumArtWorkItem = workItem
        log("[AlbumArtHQ] scheduled id=\(id) delayMs=\(Int(effectiveDelay * 1_000))")
        if predictive {
            predictivePendingHqId = id
            predictiveHqPrefetchScheduled += 1
            predictiveLastSkipReason = "-"
            log(
                "[PredictiveAlbumArt] schedule hq id=\(id) " +
                    "delayMs=\(Int(effectiveDelay * 1_000)) reason=\(reason)"
            )
        }
        if deferred {
            log("[StartupLoad] defer request=AlbumArtHQ delayMs=\(Int(effectiveDelay * 1_000))")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + effectiveDelay, execute: workItem)
    }

    private func cancelHqAlbumArtRequest() {
        hqAlbumArtWorkItem?.cancel()
        hqAlbumArtWorkItem = nil
    }

    private func scheduleProvisionalAlbumArtRefresh(id: String) {
        guard id == currentAlbumArtID else { return }
        let attempt = provisionalRefreshAttempts[id] ?? 0
        guard attempt < ALBUM_ART_PROVISIONAL_REFRESH_DELAYS.count else {
            log("[AlbumArtRefresh] provisional retries exhausted id=\(id)")
            return
        }
        provisionalRefreshAttempts[id] = attempt + 1
        provisionalRefreshWorkItem?.cancel()
        let delay = ALBUM_ART_PROVISIONAL_REFRESH_DELAYS[attempt]
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.currentAlbumArtID == id else { return }
            self.requestedAlbumArtKeys.remove("\(id)|hq")
            self.requestedHqAlbumArtIDs.remove(id)
            self.forceRefreshAlbumArtIDs.insert(id)
            let requested = self.requestCurrentHqAlbumArt(forceRefresh: true)
            self.log(
                "[AlbumArtRefresh] provisional retry id=\(id) " +
                    "attempt=\(attempt + 1) requested=\(requested)"
            )
            if !requested {
                self.scheduleProvisionalAlbumArtRefresh(id: id)
            }
        }
        provisionalRefreshWorkItem = workItem
        log(
            "[AlbumArtRefresh] provisional retry scheduled id=\(id) " +
                "attempt=\(attempt + 1) delayMs=\(Int(delay * 1_000))"
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func cancelProvisionalAlbumArtRefresh(clearAttemptsFor id: String? = nil) {
        provisionalRefreshWorkItem?.cancel()
        provisionalRefreshWorkItem = nil
        if let id {
            provisionalRefreshAttempts.removeValue(forKey: id)
        } else {
            provisionalRefreshAttempts.removeAll()
        }
    }

    private func requestHqAlbumArt(
        id: String,
        reason: String = "standard",
        predictive: Bool = false,
        forceRefresh: Bool = false
    ) {
        guard id == currentAlbumArtID else { return }
        guard forceRefresh || artworkDisplayQuality < .hq else {
            if predictive {
                recordPredictiveHqSkip(id: id, reason: "cache hit", category: .cacheHit)
            }
            return
        }
        guard delegate?.albumArtConnectionStatus == "已连接" else {
            log("[AlbumArtHQ] request skipped not connected")
            if predictive {
                predictivePendingHqId = id
                recordPredictiveHqSkip(id: id, reason: "not connected", category: .notConnected)
            }
            return
        }
        cancelStaleBinaryAlbumArtTransferIfNeeded(reason: "request found stale transfer")
        if let session = binaryAlbumArtSession, session.id != id {
            cancelBinaryAlbumArtTransfer(
                reason: "transfer belongs to old id old=\(session.id) new=\(id)",
                shouldRetryPreview: false
            )
        }
        guard delegate?.albumArtIsBusyForHqRequest == false,
              albumArtExpectedChunks == 0,
              binaryAlbumArtExpectedChunks == 0 else {
            log("[AlbumArtHQ] request skipped busy")
            if predictive {
                recordPredictiveHqSkip(id: id, reason: "in flight", category: .inFlight)
            }
            scheduleHqAlbumArtRequest(
                id: id,
                delay: 1.0,
                reason: "busy retry",
                predictive: predictive,
                forceRefresh: forceRefresh
            )
            return
        }
        guard requestedHqAlbumArtIDs.insert(id).inserted else {
            if predictive {
                recordPredictiveHqSkip(id: id, reason: "in flight", category: .inFlight)
            }
            return
        }
        if predictive {
            predictivePendingHqId = ""
            predictiveHqPrefetchSent += 1
            recordPredictiveHqRequest(id: id)
            log("[PredictiveAlbumArt] request hq id=\(id) reason=\(reason)")
        }
        requestAlbumArt(id: id, quality: "hq", forceRefresh: forceRefresh)
    }

    private func requestAlbumArt(
        id: String,
        quality: String,
        forceRefresh: Bool = false
    ) {
        guard id == currentAlbumArtID else { return }
        cancelStaleBinaryAlbumArtTransferIfNeeded(reason: "request found stale transfer")
        if let session = binaryAlbumArtSession {
            if session.id != id {
                cancelBinaryAlbumArtTransfer(
                    reason: "transfer belongs to old id old=\(session.id) new=\(id)",
                    shouldRetryPreview: false
                )
            } else {
                log("[AlbumArt] request \(quality) skipped reason=transfer in progress")
                return
            }
        }
        let key = "\(id)|\(quality)"
        guard requestedAlbumArtKeys.insert(key).inserted else { return }
        log("[AlbumArt] request \(quality) forceRefresh=\(forceRefresh)")
        var extra: [String: Any] = ["id": id, "quality": quality]
        if forceRefresh {
            extra["forceRefresh"] = true
        }
        delegate?.albumArtSendCommand(cmd: "ALBUM_ART_REQUEST", extra: extra)
        scheduleAlbumArtRequestStartTimeout(
            id: id,
            quality: quality,
            forceRefresh: forceRefresh
        )
    }

    private func scheduleAlbumArtRequestStartTimeout(
        id: String,
        quality: String,
        forceRefresh: Bool = false
    ) {
        let key = "\(id)|\(quality)"
        albumArtRequestStartTimeouts[key]?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  self.currentAlbumArtID == id,
                  self.requestedAlbumArtKeys.contains(key),
                  self.albumArtExpectedChunks == 0,
                  self.binaryAlbumArtExpectedChunks == 0 else {
                return
            }
            self.albumArtRequestStartTimeouts.removeValue(forKey: key)
            self.requestedAlbumArtKeys.remove(key)
            if quality == "hq" {
                self.requestedHqAlbumArtIDs.remove(id)
            }
            let attempts = (self.albumArtRequestStartRetryCounts[key] ?? 0) + 1
            self.albumArtRequestStartRetryCounts[key] = attempts
            guard attempts <= ALBUM_ART_REQUEST_START_MAX_RETRIES else {
                if quality == "hq" {
                    self.forceRefreshAlbumArtIDs.remove(id)
                    self.sourceRefreshInFlightAlbumArtIDs.remove(id)
                    self.sourceRefreshAttemptedAlbumArtIDs.remove(id)
                }
                self.log("[AlbumArt] request start timeout id=\(id) quality=\(quality), giving up")
                return
            }
            self.log("[AlbumArt] request start timeout id=\(id) quality=\(quality), retry=\(attempts)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.currentAlbumArtID == id else { return }
                self.requestAlbumArt(
                    id: id,
                    quality: quality,
                    forceRefresh: forceRefresh
                )
            }
        }
        albumArtRequestStartTimeouts[key] = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .milliseconds(Int(ALBUM_ART_REQUEST_START_TIMEOUT_MS)),
            execute: workItem
        )
    }

    private func cancelAlbumArtRequestStartTimeout(id: String, quality: String) {
        let key = "\(id)|\(quality)"
        albumArtRequestStartTimeouts.removeValue(forKey: key)?.cancel()
    }

    private func loadAlbumArtCacheValidations(id: String, purpose: LookupPurpose, completion: @escaping ValidationConsumer) {
        guard id == currentAlbumArtID else { return }
        if let (time, hq, preview, legacy) = lookupResult,
           (0..<0.25).contains(validationClock() - time) {
            completion(hq, preview, legacy)
            return
        }
        // A slow disk may outlive many duplicate offers. Keep one continuation per purpose.
        lookupConsumers[purpose] = completion
        guard lookup == nil else { return }
        let task = Progress(totalUnitCount: 1)
        let needsLegacy = lookupConsumers[.display] != nil
        lookup = task
        validationReads += 1
        ArtworkImageCache.shared.performIO { [weak self] in
            guard let self, !task.isCancelled else { return }
            let hq = self.readAlbumArtCacheValidation(id: id, preferredQuality: "hq")
            guard !task.isCancelled else { return }
            let missing = Validation(image: nil, quality: "preview", source: "unknown",
                ageMs: 0, ttlMs: 0, pixelWidth: 0, pixelHeight: 0, bytes: 0,
                valid: false, expired: false, reason: "not_needed")
            let preview = hq.shouldDisplayWhileRefreshing ? missing :
                self.readAlbumArtCacheValidation(id: id, preferredQuality: "preview")
            guard !task.isCancelled else { return }
            let legacy = !needsLegacy || hq.shouldDisplayWhileRefreshing || preview.shouldDisplayWhileRefreshing ? missing :
                self.readAlbumArtCacheValidation(id: id, preferredQuality: nil)
            if let rate = self.originals?.record(Self.sha256(id), hit: hq.valid || preview.valid || legacy.valid) {
                self.reportCacheValidation("[OriginalArtwork] hitRate=\(rate)")
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lookup === task, self.currentAlbumArtID == id else { return }
                let revision = self.diskRevision
                let consumers = self.lookupConsumers
                self.lookupConsumers.removeAll()
                self.lookup = nil
                self.lookupResult = (self.validationClock(), hq, preview, legacy)
                self.logAlbumArtValidation(id: id, validation: hq)
                self.logAlbumArtValidation(id: id, validation: preview)
                consumers[.display]?(hq, preview, legacy)
                if self.diskRevision == revision { consumers[.offer]?(hq, preview, legacy) }
            }
        }
    }

    private func readAlbumArtCacheValidation(
        id: String,
        preferredQuality: String?
    ) -> AlbumArtCacheValidation {
        let resolvedQuality = preferredQuality ?? "legacy"
        let imageURL = albumArtCacheURL(id: id, quality: preferredQuality)
        let metadataURL = albumArtMetadataURL(id: id, quality: preferredQuality)
        let exists = FileManager.default.fileExists(atPath: imageURL.path)
        let metadata = readAlbumArtMetadata(from: metadataURL)
        let memoryImage = ArtworkImageCache.shared.memoryImage(
            artworkId: id,
            quality: resolvedQuality,
            maximumPixelSize: ArtworkImageCache.mainArtworkMaximumPixelSize
        )
        // A decoded memory hit must not map and read the JPEG again. Metadata
        // is written atomically with the image and carries the exact byte size.
        let data: Data?
        if memoryImage == nil, exists {
            data = try? Data(contentsOf: imageURL, options: [.mappedIfSafe])
        } else {
            data = nil
        }
        let size = metadata?.bytes ?? data?.count ?? (
            (try? imageURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        )
        let image = memoryImage ?? data.flatMap {
            ArtworkImageCache.downsampledImage(
                data: $0,
                maximumPixelSize: ArtworkImageCache.mainArtworkMaximumPixelSize
            )
        }
        if let image {
            ArtworkImageCache.shared.store(
                image,
                artworkId: id,
                quality: resolvedQuality,
                maximumPixelSize: ArtworkImageCache.mainArtworkMaximumPixelSize
            )
        }
        let pixelWidth = metadata?.pixelWidth ?? image?.pixelWidth ?? 0
        let pixelHeight = metadata?.pixelHeight ?? image?.pixelHeight ?? 0
        let source = normalizedAlbumArtSource(metadata?.source)
        let ttlMs = albumArtCacheTtlMs(source: source)
        let savedAt = metadata?.effectiveSavedAt ?? fileModifiedAt(imageURL) ?? 0
        let ageMs: Int64 = savedAt > 0
            ? max(0, Int64((Date().timeIntervalSince1970 - savedAt) * 1_000))
            : Int64.max
        let expired = ageMs > ttlMs
        let hardExpired = ageMs > ALBUM_ART_HARD_CACHE_TTL_MS
        let storedQuality = preferredQuality == nil
            ? (try? String(
                contentsOf: albumArtQualityURL(id: id, quality: nil),
                encoding: .utf8
            ))?.trimmingCharacters(in: .whitespacesAndNewlines)
            : preferredQuality
        let quality = preferredQuality ?? (storedQuality == "preview" ? "preview" : "hq")
        let placeholder = image.map {
            isLikelyPlaceholderAlbumArt($0, dataSize: size)
        } ?? false

        let reason: String
        let valid: Bool
        if !exists {
            reason = "missing"
            valid = false
        } else if image == nil || size <= 0 {
            reason = "decode_failed"
            valid = false
        } else if placeholder {
            reason = "placeholder"
            valid = false
        } else if hardExpired {
            reason = "hard_ttl_expired"
            valid = false
        } else if expired {
            reason = "source_ttl_expired"
            valid = true
        } else if source == "notificationLargeIcon" || source == "unknown" {
            reason = "source_requires_refresh"
            valid = true
        } else if pixelWidth <= ALBUM_ART_SMALL_CACHE_PIXEL_LIMIT ||
                    pixelHeight <= ALBUM_ART_SMALL_CACHE_PIXEL_LIMIT {
            reason = "small_cache_requires_refresh"
            valid = true
        } else {
            reason = "ok"
            valid = true
        }

        return AlbumArtCacheValidation(
            version: fileModifiedAt(imageURL) ?? 0,
            image: image,
            quality: quality,
            source: source,
            ageMs: ageMs,
            ttlMs: ttlMs,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            bytes: size,
            valid: valid,
            expired: expired,
            reason: reason
        )
    }

    private func logAlbumArtValidation(
        id: String,
        validation: AlbumArtCacheValidation
    ) {
        let message =
            "[AlbumArtCache] validate id=\(id) valid=\(validation.valid) " +
            "quality=\(validation.quality) source=\(validation.source) " +
            "ageMs=\(validation.ageMs == Int64.max ? -1 : validation.ageMs) " +
            "ttlMs=\(validation.ttlMs) reason=\(validation.reason) " +
            "size=\(validation.bytes) " +
            "pixelSize=\(validation.pixelWidth)x\(validation.pixelHeight)"
        log(message)
        consoleLog(message)
    }

    private func loadEnhancedAlbumArtIfAvailable(id: String, reason: String, comparison: Bool = false) {
        guard artworkEnhancementEnabled else { return }
        enhancementRevision &+= 1
        let revision = enhancementRevision
        let target = artworkEnhancementTargetPixelSize
        let sharpness = artworkEnhancementSharpness
        ArtworkEnhancementManager.shared.loadEnhancedArtwork(artworkId: id, target: target,
            sharpness: sharpness) { [weak self] result in
            guard let self, self.enhancementRevision == revision, self.currentAlbumArtID == id,
                  self.artworkEnhancementEnabled, !self.artworkEnhancementABOriginalMode,
                  self.artworkEnhancementTargetPixelSize == target,
                  self.artworkEnhancementSharpness == sharpness else { return }
            if let result, comparison || result.shouldAutoDisplay {
                self.setAlbumArtDisplay(image: result.image, id: id, quality: .enhanced,
                    reason: reason, force: comparison)
                if comparison {
                    self.updateArtworkEnhancementStatus(message: "A/B enhanced")
                } else if reason != "enable" {
                    self.delegate?.albumArtPublishLiveArtwork(image: result.image, key: id, reason: "enhancedCacheHit")
                }
            } else if comparison {
                self.updateArtworkEnhancementStatus(message: "no enhanced cache")
            } else {
                self.startArtworkEnhancementFromCachedHq(id: id, reason: reason)
            }
            self.notifyStateChanged()
        }
    }

    private func setAlbumArtDisplay(
        image: UIImage,
        id: String,
        quality: ArtworkDisplayQuality,
        reason: String,
        force: Bool = false
    ) {
        guard id == currentAlbumArtID else {
            log("[ArtworkDisplay] stale image ignored id=\(id) current=\(currentAlbumArtID)")
            return
        }
        if !force, quality < artworkDisplayQuality {
            log(
                "[ArtworkDisplay] downgrade ignored current=\(artworkDisplayQuality.label) " +
                    "incoming=\(quality.label) reason=\(reason)"
            )
            return
        }

        let previous = artworkDisplayQuality
        albumArtImage = image
        displayedAlbumArtID = id
        artworkDisplayQuality = quality
        currentCachedAlbumArtQuality = quality.label
        let traceContext = delegate?.albumArtPublicationTraceContext(for: id)
        RealtimeTraceStore.shared.record(
            stage: quality >= .hq ? "hqPublished" : "previewPublished",
            trackId: id,
            generation: traceContext?.generation,
            payloadType: quality.label,
            result: "published",
            reason: reason,
            handoffId: traceContext?.handoffId,
            triggerType: traceContext?.triggerType.rawValue
        )
        updateArtworkEnhancementStatus(message: reason)
        if previous != quality {
            log(
                "[ArtworkDisplay] id=\(id) upgrade \(previous.label) -> \(quality.label) " +
                    "reason=\(reason)"
            )
        }
        notifyStateChanged()
    }

    private func artworkQuality(from quality: String) -> ArtworkDisplayQuality {
        switch quality {
        case "enhanced":
            return .enhanced
        case "hq", "full":
            return .hq
        case "preview":
            return .preview
        default:
            return .hq
        }
    }

    private func loadArtworkEnhancementSettings() {
        let savedTarget = UserDefaults.standard.integer(forKey: "artworkEnhancementTargetPixelSize")
        artworkEnhancementTargetPixelSize = ArtworkEnhancementManager.shared.normalizedTargetPixelSize(
            savedTarget == 0 ? ArtworkEnhancementManager.defaultTargetPixelSize : savedTarget
        )
        let savedSharpness = UserDefaults.standard.object(forKey: "artworkEnhancementSharpness") as? Double
        artworkEnhancementSharpness = ArtworkEnhancementManager.shared.normalizedSharpness(
            savedSharpness ?? ArtworkEnhancementManager.defaultSharpness
        )
    }

    private func startArtworkEnhancementFromCachedHq(id: String, reason: String) {
        enhancementRevision &+= 1
        let revision = enhancementRevision
        let fileURL = albumArtCacheURL(id: id, quality: "hq")
        ArtworkImageCache.shared.performIO { [weak self] in
            guard let self else { return }
            let data = try? Data(contentsOf: fileURL, options: [.mappedIfSafe])
            let image = data.flatMap {
                ArtworkImageCache.downsampledImage(
                    data: $0,
                    maximumPixelSize: ArtworkImageCache.mainArtworkMaximumPixelSize
                )
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.enhancementRevision == revision, self.currentAlbumArtID == id else { return }
                guard let data, let image else {
                    self.updateArtworkEnhancementStatus(message: "HQ cache missing")
                    self.notifyStateChanged()
                    return
                }
                ArtworkImageCache.shared.store(
                    image,
                    artworkId: id,
                    quality: "hq",
                    maximumPixelSize: ArtworkImageCache.mainArtworkMaximumPixelSize
                )
                self.startArtworkEnhancementIfNeeded(
                    id: id,
                    sourceData: data,
                    sourceImage: image,
                    reason: reason
                )
            }
        }
    }

    private func startArtworkEnhancementIfNeeded(
        id: String,
        sourceData: Data,
        sourceImage: UIImage,
        reason: String
    ) {
        guard artworkEnhancementEnabled else {
            updateArtworkEnhancementStatus(message: "disabled")
            notifyStateChanged()
            return
        }
        guard id == currentAlbumArtID else {
            log("[ArtworkEnhance] stale request ignored id=\(id)")
            return
        }
        guard !isLikelyPlaceholderAlbumArt(sourceImage, dataSize: sourceData.count) else {
            updateArtworkEnhancementStatus(message: "placeholder skipped")
            log("[ArtworkEnhance] skipped reason=placeholder")
            notifyStateChanged()
            return
        }

        let target = artworkEnhancementTargetPixelSize
        let sourceWidth = sourceImage.pixelWidth
        let sourceHeight = sourceImage.pixelHeight
        artworkEnhancementStatus.currentSource = "\(sourceWidth)x\(sourceHeight)"
        artworkEnhancementStatus.target = "\(target)x\(target)"
        updateArtworkEnhancementStatus(message: reason)

        guard sourceWidth >= 220, sourceHeight >= 220 else {
            log("[ArtworkEnhance] skipped reason=source too small")
            updateArtworkEnhancementStatus(message: "source too small")
            notifyStateChanged()
            return
        }
        guard sourceWidth < target || sourceHeight < target else {
            log("[ArtworkEnhance] skipped reason=source already large enough")
            notifyStateChanged()
            return
        }
        // The worker validates the exact source hash before reusing an enhanced image.
        enhancementRevision &+= 1
        let revision = enhancementRevision
        let request = ArtworkEnhancementRequest(
            artworkId: id,
            sourceData: sourceData,
            sourcePixelWidth: sourceWidth,
            sourcePixelHeight: sourceHeight,
            targetPixelSize: target,
            sharpness: artworkEnhancementSharpness,
            screenScale: UIScreen.main.scale
        )
        let requestedAt = DispatchTime.now().uptimeNanoseconds
        ArtworkEnhancementManager.shared.enhance(
            request: request,
            logger: { [weak self] message in
                self?.log(message)
                self?.consoleLog(message)
            },
            completion: { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let enhanced):
                    guard self.currentAlbumArtID == id, self.enhancementRevision == revision,
                          self.artworkEnhancementEnabled, self.artworkEnhancementTargetPixelSize == target,
                          self.artworkEnhancementSharpness == request.sharpness else {
                        self.log("[ArtworkEnhance] stale result ignored id=\(id)")
                        return
                    }
                    if let stats = enhanced.cacheStats {
                        self.cacheStatsRevision &+= 1
                        self.artworkEnhancementStatus.enhancedCacheFiles = stats.files
                        self.artworkEnhancementStatus.enhancedCacheBytes = stats.bytes
                    }
                    self.artworkEnhancementStatus.lastProcessingCostMs = enhanced.processingTimeMs
                    self.artworkEnhancementStatus.lastEdgeGainPercent = enhanced.edgeGainPercent
                    self.updateArtworkEnhancementStatus(message: "success")
                    self.adaptArtworkEnhancementTargetIfNeeded(costMs: enhanced.processingTimeMs)
                    guard enhanced.shouldAutoDisplay else {
                        self.log(
                            "[ArtworkEnhance] auto display skipped reason=edge gain < 5% " +
                                "gain=\(String(format: "%.2f", enhanced.edgeGainPercent))"
                        )
                        self.updateArtworkEnhancementStatus(message: "edge gain < 5%")
                        self.notifyStateChanged()
                        return
                    }
                    guard !self.artworkEnhancementABOriginalMode else {
                        self.log("[ArtworkEnhance] A/B original active, enhanced display held")
                        self.notifyStateChanged()
                        return
                    }
                    self.setAlbumArtDisplay(image: enhanced.image, id: id, quality: .enhanced, reason: "enhancement complete")
                    let elapsed = (DispatchTime.now().uptimeNanoseconds - requestedAt) / 1_000_000
                    self.log("[ArtworkEnhance] resultPublishMs=\(elapsed)")
                case .failure(ArtworkEnhancementManager.EnhancementError.cancelled):
                    return
                case .failure(let error):
                    guard self.currentAlbumArtID == id else { return }
                    self.updateArtworkEnhancementStatus(message: error.localizedDescription)
                    self.notifyStateChanged()
                }
            }
        )
    }

    private func refreshArtworkCacheStats() {
        cacheStatsRevision &+= 1
        let revision = cacheStatsRevision
        ArtworkEnhancementManager.shared.loadCacheStats { [weak self] files, bytes in
            guard let self, self.cacheStatsRevision == revision,
                  self.artworkEnhancementStatus.enhancedCacheFiles != files ||
                  self.artworkEnhancementStatus.enhancedCacheBytes != bytes else { return }
            self.artworkEnhancementStatus.enhancedCacheFiles = files
            self.artworkEnhancementStatus.enhancedCacheBytes = bytes
            self.notifyStateChanged()
        }
    }

    private func updateArtworkEnhancementStatus(message: String? = nil) {
        artworkEnhancementStatus.enabled = artworkEnhancementEnabled
        artworkEnhancementStatus.targetPixelSize = artworkEnhancementTargetPixelSize
        artworkEnhancementStatus.sharpness = artworkEnhancementSharpness
        artworkEnhancementStatus.displayQuality = artworkDisplayQuality
        artworkEnhancementStatus.cacheHit = artworkDisplayQuality == .enhanced
        artworkEnhancementStatus.target = "\(artworkEnhancementTargetPixelSize)x\(artworkEnhancementTargetPixelSize)"
        if let message {
            artworkEnhancementStatus.lastMessage = message
        }
    }

    private func adaptArtworkEnhancementTargetIfNeeded(costMs: Int) {
        guard costMs > 1_200 else { return }
        let options = ArtworkEnhancementManager.targetPixelSizeOptions.sorted()
        guard let index = options.firstIndex(of: artworkEnhancementTargetPixelSize), index > 0 else {
            return
        }
        let nextTarget = options[index - 1]
        artworkEnhancementTargetPixelSize = nextTarget
        UserDefaults.standard.set(nextTarget, forKey: "artworkEnhancementTargetPixelSize")
        updateArtworkEnhancementStatus(message: "auto target down to \(nextTarget)")
        log(
            "[ArtworkEnhance] target auto downgraded reason=cost " +
                "costMs=\(costMs) target=\(nextTarget)"
        )
    }

    private func reportCacheValidation(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.log(message)
            self?.consoleLog(message)
        }
    }

    private func validateCachedAlbumArt(id: String, preferredQuality: String? = nil) -> (image: UIImage, quality: String)? {
        let validation = readAlbumArtCacheValidation(id: id, preferredQuality: preferredQuality)
        guard validation.valid, !validation.expired, let image = validation.image else { return nil }
        return (image, validation.quality)
    }

    private func handleStaleAlbumArtCacheOffer(
        id: String,
        hqValidation: AlbumArtCacheValidation,
        previewValidation: AlbumArtCacheValidation
    ) {
        cancelAlbumArtFallback()
        cancelHqAlbumArtRequest()
        let firstRefreshAttempt = sourceRefreshAttemptedAlbumArtIDs.insert(id).inserted
        if firstRefreshAttempt {
            sourceRefreshInFlightAlbumArtIDs.insert(id)
            forceRefreshAlbumArtIDs.insert(id)
        }
        let selected = hqValidation.valid ? hqValidation : previewValidation
        let reason = selected.reason
        let rejectedFallback = reason == "low_information_requires_refresh"
        if rejectedFallback {
            removeCachedAlbumArt(id: id, quality: "preview", reason: "qq fallback placeholder")
            removeCachedAlbumArt(id: id, quality: "hq", reason: "qq fallback placeholder")
            updateArtworkEnhancementStatus(message: "waiting for real artwork")
            log("[AlbumArtCache] fallback placeholder not displayed id=\(id)")
        } else if let image = selected.image, selected.valid {
            let displayQuality = selected.quality == "preview"
                ? ArtworkDisplayQuality.preview
                : ArtworkDisplayQuality.hq
            setAlbumArtDisplay(
                image: image,
                id: id,
                quality: displayQuality,
                reason: "stale-while-revalidate"
            )
            delegate?.albumArtPublishLiveArtwork(
                image: image,
                key: id,
                reason: "staleWhileRevalidate"
            )
            if displayQuality == .hq {
                loadEnhancedAlbumArtIfAvailable(
                    id: id,
                    reason: "stale-while-revalidate"
                )
            }
        }
        if !rejectedFallback {
            updateArtworkEnhancementStatus(message: "refreshing cache")
        }
        let staleReason = selected.expired ? "source_ttl_expired" : reason
        let staleMessage = "[AlbumArtCache] stale id=\(id) reason=\(staleReason)"
        log(staleMessage)
        consoleLog(staleMessage)
        guard firstRefreshAttempt else {
            let waitingMessage = "[AlbumArtRefresh] skip reason=refresh_already_requested id=\(id)"
            log(waitingMessage)
            consoleLog(waitingMessage)
            notifyStateChanged()
            return
        }
        requestedAlbumArtKeys.remove("\(id)|preview")
        requestedAlbumArtKeys.remove("\(id)|hq")
        requestedHqAlbumArtIDs.remove(id)
        let message =
            "[AlbumArtRefresh] request preview reason=stale_cache " +
            "id=\(id) source=\(selected.source) cacheReason=\(reason)"
        log(message)
        consoleLog(message)
        requestAlbumArt(id: id, quality: "preview", forceRefresh: true)
        schedulePredictiveHqPrefetch(
            id: id,
            delay: 2.2,
            reason: "stale cache",
            forceRefresh: true
        )
        notifyStateChanged()
    }

    private func removeCachedAlbumArt(id: String, quality: String? = nil, reason: String) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.removeCachedAlbumArt(id: id, quality: quality, reason: reason)
            }
            return
        }
        if id == currentAlbumArtID {
            invalidateLookup()
            if quality == "preview" { acceptedPreview = nil }
        }
        recentChecks.removeValue(forKey: id)
        ArtworkImageCache.shared.performIO { [weak self] in
            guard let self else { return }
            ArtworkImageCache.shared.evictOriginal(id: id, quality: quality ?? "legacy")
            for url in [self.albumArtCacheURL(id: id, quality: quality),
                        self.albumArtQualityURL(id: id, quality: quality),
                        self.albumArtMetadataURL(id: id, quality: quality)] {
                try? FileManager.default.removeItem(at: url)
            }
            self.originalChanged(id)
            self.reportCacheValidation("[AlbumArtCache] removed id=\(id) reason=\(reason)")
        }
    }

    private func isLikelyPlaceholderAlbumArt(_ image: UIImage, dataSize: Int) -> Bool {
        AlbumArtPlaceholderPolicy.isLowInformation(image, dataSize: dataSize)
    }

    private func saveAlbumArt(_ data: Data, id: String, quality: String, image: UIImage) {
        if id == currentAlbumArtID { invalidateLookup() }
        recentChecks.removeValue(forKey: id)
        let session = sessionRevision
        let track = delegate?.albumArtCurrentTrackID ?? ""
        let verified = quality == "hq" && sourceRefreshInFlightAlbumArtIDs.contains(id) &&
            min(image.pixelWidth, image.pixelHeight) > max(320, ALBUM_ART_SMALL_CACHE_PIXEL_LIMIT)
        ArtworkImageCache.shared.performIO { [weak self] in
            guard let self else { return }
            let message: String
            do {
                let directory = self.albumArtCacheDirectory()
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true
                )
                try data.write(
                    to: self.albumArtCacheURL(id: id, quality: quality),
                    options: .atomic
                )
                try quality.write(
                    to: self.albumArtQualityURL(id: id, quality: quality),
                    atomically: true,
                    encoding: .utf8
                )
                let now = Date().timeIntervalSince1970
                let metadata = AlbumArtCacheMetadata(
                    id: id,
                    quality: quality,
                    source: self.inferAlbumArtSource(image: image),
                    savedAt: now,
                    pixelWidth: image.pixelWidth,
                    pixelHeight: image.pixelHeight,
                    bytes: data.count,
                    createdAt: now
                )
                let metadataData = try JSONEncoder().encode(metadata)
                try metadataData.write(
                    to: self.albumArtMetadataURL(id: id, quality: quality),
                    options: .atomic
                )
                self.originalChanged(id)
                ArtworkImageCache.shared.evictOriginal(id: id, quality: quality)
                ArtworkImageCache.shared.store(image, artworkId: id, quality: quality,
                                               maximumPixelSize: ArtworkImageCache.mainArtworkMaximumPixelSize)
                if verified, !track.isEmpty,
                   let version = self.fileModifiedAt(self.albumArtCacheURL(id: id, quality: quality)) {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.sessionRevision == session else { return }
                        self.recentChecks[id] = (track, version, data.count, image.pixelWidth,
                                                 image.pixelHeight, self.validationClock())
                        if self.recentChecks.count > 64,
                           let oldest = self.recentChecks.min(by: { $0.value.checked < $1.value.checked }) {
                            self.recentChecks.removeValue(forKey: oldest.key)
                        }
                    }
                }
                message =
                    "[AlbumArtCache] saved id=\(id) quality=\(quality) " +
                    "source=\(metadata.source ?? "unknown") " +
                    "pixelSize=\(metadata.pixelWidth)x\(metadata.pixelHeight) " +
                    "bytes=\(metadata.bytes)"
            } catch {
                self.originalChanged(id)
                ArtworkImageCache.shared.evictOriginal(id: id, quality: quality)
                message =
                    "[AlbumArtCache] save failed id=\(id) " +
                    "error=\(error.localizedDescription)"
            }
            DispatchQueue.main.async { [weak self] in
                self?.log(message)
                self?.consoleLog(message)
            }
        }
    }

    private func writeAlbumArtDiagnostics(id: String, quality: String, data: Data, image: UIImage) {
        guard DEBUG_ART_DIAGNOSTICS else { return }
        let scale = Double(UIScreen.main.scale)
        let displayed = currentCachedAlbumArtQuality
        ArtworkImageCache.shared.performIO { [weak self] in
            self?.exportDiagnostics(id: id, quality: quality, data: data, image: image,
                                    screenScale: scale, currentCachedAlbumArtQuality: displayed)
        }
    }

    private func exportDiagnostics(id: String, quality: String, data: Data, image: UIImage,
                                   screenScale: Double, currentCachedAlbumArtQuality: String) {
        do {
            let directory = albumArtDiagnosticsDirectory()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let receivedURL = directory
                .appendingPathComponent("\(id)_received_\(quality)")
                .appendingPathExtension("jpg")
            try data.write(to: receivedURL, options: .atomic)

            let metadataURL = directory
                .appendingPathComponent("\(id)_ios_metadata")
                .appendingPathExtension("json")
            var metadata = readAlbumArtDiagnosticsMetadata(from: metadataURL)
            let keyPrefix = quality == "hq" ? "receivedHq" : "receivedPreview"
            let displayWidthPoints = 260.0
            let displayHeightPoints = 260.0
            let requiredDisplayPixelsWidth = displayWidthPoints * screenScale
            let requiredDisplayPixelsHeight = displayHeightPoints * screenScale
            let upscaleRatio = image.pixelWidth > 0 ? requiredDisplayPixelsWidth / Double(image.pixelWidth) : 0.0

            metadata["id"] = id
            metadata["\(keyPrefix)Sha256"] = Self.sha256Data(data)
            metadata["\(keyPrefix)Width"] = image.pixelWidth
            metadata["\(keyPrefix)Height"] = image.pixelHeight
            metadata["\(keyPrefix)Bytes"] = data.count
            metadata["\(keyPrefix)UIImageScale"] = Double(image.scale)
            metadata["\(keyPrefix)UIImageWidthPoints"] = Double(image.size.width)
            metadata["\(keyPrefix)UIImageHeightPoints"] = Double(image.size.height)
            metadata["displayedQuality"] = currentCachedAlbumArtQuality
            metadata["displayedPixelWidth"] = image.pixelWidth
            metadata["displayedPixelHeight"] = image.pixelHeight
            metadata["displayWidthPoints"] = displayWidthPoints
            metadata["displayHeightPoints"] = displayHeightPoints
            metadata["screenScale"] = screenScale
            metadata["requiredDisplayPixelsWidth"] = requiredDisplayPixelsWidth
            metadata["requiredDisplayPixelsHeight"] = requiredDisplayPixelsHeight
            metadata["upscaleRatio"] = upscaleRatio
            if let cacheData = try? Data(contentsOf: albumArtCacheURL(id: id, quality: quality)) {
                metadata["\(quality)CacheSha256"] = Self.sha256Data(cacheData)
                metadata["\(quality)CacheBytes"] = cacheData.count
                metadata["\(quality)CacheMatchesReceived"] = cacheData == data
            }
            metadata["updatedAt"] = Date().timeIntervalSince1970

            let metadataData = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
            try metadataData.write(to: metadataURL, options: .atomic)
            let message =
                "[ArtDiag-iOS] id=\(id) quality=\(quality) " +
                "received=\(image.pixelWidth)x\(image.pixelHeight) " +
                "bytes=\(data.count) displayedQuality=\(currentCachedAlbumArtQuality) " +
                "upscaleRatio=\(String(format: "%.2f", upscaleRatio))"
            reportCacheValidation(message)
        } catch {
            reportCacheValidation("[ArtDiag-iOS] export failed id=\(id) error=\(error.localizedDescription)")
        }
    }

    private func readAlbumArtDiagnosticsMetadata(from url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any] else {
            return [:]
        }
        return dictionary
    }

    private func cachedAlbumArtMetadata(id: String, quality: String) -> AlbumArtCacheMetadata? {
        if let metadata = readAlbumArtMetadata(from: albumArtMetadataURL(id: id, quality: quality)) {
            return metadata
        }
        let imageURL = albumArtCacheURL(id: id, quality: quality)
        guard let data = try? Data(contentsOf: imageURL),
              let image = UIImage(data: data) else {
            return nil
        }
        return AlbumArtCacheMetadata(
            id: id,
            quality: quality,
            source: nil,
            savedAt: nil,
            pixelWidth: image.pixelWidth,
            pixelHeight: image.pixelHeight,
            bytes: data.count,
            createdAt: 0
        )
    }

    private func makeArtworkCacheDiagnostics(id: String) -> [ArtworkCacheDiagnostic] {
        guard !id.isEmpty else {
            return [
                ArtworkCacheDiagnostic.missing(quality: "preview"),
                ArtworkCacheDiagnostic.missing(quality: "hq"),
                ArtworkCacheDiagnostic.missing(quality: "enhanced")
            ]
        }
        return [
            makeAlbumArtCacheDiagnostic(id: id, quality: "preview"),
            makeAlbumArtCacheDiagnostic(id: id, quality: "hq"),
            makeEnhancedArtworkCacheDiagnostic(id: id)
        ]
    }

    private func makeAlbumArtCacheDiagnostic(id: String, quality: String) -> ArtworkCacheDiagnostic {
        let imageURL = albumArtCacheURL(id: id, quality: quality)
        let metadata = cachedAlbumArtMetadata(id: id, quality: quality)
        let attributes = try? FileManager.default.attributesOfItem(atPath: imageURL.path)
        let bytes = attributes?[.size] as? Int ?? metadata?.bytes ?? 0
        let modifiedAt = attributes?[.modificationDate] as? Date
        guard FileManager.default.fileExists(atPath: imageURL.path) else {
            return ArtworkCacheDiagnostic.missing(quality: quality, path: imageURL.path)
        }
        let data = try? Data(contentsOf: imageURL)
        let image = data.flatMap(UIImage.init(data:))
        let placeholder = image.map { isLikelyPlaceholderAlbumArt($0, dataSize: data?.count ?? bytes) } ?? false
        return ArtworkCacheDiagnostic(
            quality: quality,
            exists: true,
            bytes: bytes,
            pixelWidth: metadata?.pixelWidth ?? image?.pixelWidth ?? 0,
            pixelHeight: metadata?.pixelHeight ?? image?.pixelHeight ?? 0,
            isPlaceholder: placeholder,
            modifiedAt: modifiedAt,
            path: imageURL.path
        )
    }

    private func makeEnhancedArtworkCacheDiagnostic(id: String) -> ArtworkCacheDiagnostic {
        guard let enhanced = ArtworkEnhancementManager.shared.cachedEnhancedArtwork(
            artworkId: id,
            targetPixelSize: artworkEnhancementTargetPixelSize,
            sharpness: artworkEnhancementSharpness
        ) else {
            return ArtworkCacheDiagnostic.missing(quality: "enhanced")
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: enhanced.fileURL.path)
        let bytes = attributes?[.size] as? Int ?? 0
        let modifiedAt = attributes?[.modificationDate] as? Date
        return ArtworkCacheDiagnostic(
            quality: "enhanced",
            exists: true,
            bytes: bytes,
            pixelWidth: Int(enhanced.enhancedPixelSize.width),
            pixelHeight: Int(enhanced.enhancedPixelSize.height),
            isPlaceholder: false,
            modifiedAt: modifiedAt,
            path: enhanced.fileURL.path
        )
    }

    private func inferAlbumArtSource(image: UIImage) -> String {
        if image.pixelWidth <= 320 || image.pixelHeight <= 320 {
            return "notificationLargeIcon"
        }
        return "unknown"
    }

    private func normalizedAlbumArtSource(_ source: String?) -> String {
        guard let source,
              !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "unknown"
        }
        return source
    }

    private func albumArtCacheTtlMs(source: String) -> Int64 {
        switch source {
        case "mediaMetadata", "artUri", "displayIconUri", "embeddedArtwork":
            return ALBUM_ART_STABLE_SOURCE_TTL_MS
        default:
            return ALBUM_ART_TRANSIENT_SOURCE_TTL_MS
        }
    }

    private func fileModifiedAt(_ url: URL) -> TimeInterval? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970
    }

    private func readAlbumArtMetadata(from url: URL) -> AlbumArtCacheMetadata? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(AlbumArtCacheMetadata.self, from: data)
    }

    #if DEBUG
    // An isolated store is required for deterministic cache mutation tests.
    func replaceFixtureArtwork(id: String, image: UIImage?) {
        precondition(cacheDirectory != nil)
        if let image, let data = image.jpegData(compressionQuality: 0.8) {
            saveAlbumArt(data, id: id, quality: "hq", image: image)
        } else {
            removeCachedAlbumArt(id: id, quality: "hq", reason: "fixture")
        }
    }
    #endif

    private func albumArtCacheDirectory() -> URL {
        if let cacheDirectory { return cacheDirectory }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("AlbumArtCache", isDirectory: true)
    }

    private func albumArtDiagnosticsDirectory() -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("AlbumArtDiagnostics", isDirectory: true)
    }

    private func albumArtCacheURL(id: String, quality: String? = nil) -> URL {
        let baseName = Self.sha256(id)
        let fileName: String
        if let quality, quality == "preview" || quality == "hq" {
            fileName = "\(baseName)_\(quality)"
        } else {
            fileName = baseName
        }
        return albumArtCacheDirectory().appendingPathComponent(fileName).appendingPathExtension("jpg")
    }

    private func albumArtQualityURL(id: String, quality: String? = nil) -> URL {
        let baseName = Self.sha256(id)
        let fileName: String
        if let quality, quality == "preview" || quality == "hq" {
            fileName = "\(baseName)_\(quality)"
        } else {
            fileName = baseName
        }
        return albumArtCacheDirectory().appendingPathComponent(fileName).appendingPathExtension("quality")
    }

    private func albumArtMetadataURL(id: String, quality: String? = nil) -> URL {
        let baseName = Self.sha256(id)
        let fileName: String
        if let quality, quality == "preview" || quality == "hq" {
            fileName = "\(baseName)_\(quality)"
        } else {
            fileName = baseName
        }
        return albumArtCacheDirectory().appendingPathComponent(fileName).appendingPathExtension("json")
    }

    private static func sha256(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256Data(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func crc32(_ data: Data) -> UInt32 {
        BLEBinaryChunkCodec.crc32(data)
    }

    private func log(_ message: String) {
        delegate?.albumArtLog(message)
    }

    private func consoleLog(_ message: String) {
        delegate?.albumArtConsoleLog(message)
    }

    private func notifyStateChanged() {
        onStateChanged?(self)
    }
}

/// Serial, incremental accounting of ordinary originals only. Enhanced artwork
/// has a separate budget. Unknown entries are never traversed or removed.
final class OriginalArtworkStore {
    struct Report {
        let count, bytes, orphans, removed, failures: Int
        let over: Bool
        let hitRate: Double?
    }
    private struct Entry: Equatable {
        let url: URL
        let bytes: Int
        let modified: Date
        let inode: UInt64
    }
    private let directory: URL
    private let fm = FileManager.default
    private let maxIDs: Int
    private let maxBytes: Int
    private var entries: [String: [Entry]] = [:]
    private var accessed: [String: Date] = [:]
    private var hits = 0, reads = 0
    private var initialized = false
    private var reclaiming = false
    private static let suffixes = ["", "_hq", "_preview"].flatMap { q in
        ["jpg", "quality", "json"].map { q + "." + $0 }
    }

    init(directory: URL, maxIDs: Int = 1000, maxBytes: Int = 300_000_000) {
        self.directory = directory
        self.maxIDs = maxIDs
        self.maxBytes = maxBytes
    }

    private func key(_ name: String) -> String? {
        let prefix = String(name.prefix(64))
        guard prefix.utf8.count == 64, prefix.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              Self.suffixes.contains(String(name.dropFirst(64))) else { return nil }
        return prefix
    }

    private func entry(_ name: String) -> Entry? {
        let url = directory.appendingPathComponent(name)
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? NSNumber, let date = attrs[.modificationDate] as? Date,
              let inode = attrs[.systemFileNumber] as? NSNumber else { return nil }
        return Entry(url: url, bytes: size.intValue, modified: date, inode: inode.uint64Value)
    }

    func refresh(_ id: String) {
        guard key(id + ".jpg") == id else { return }
        let files = Self.suffixes.compactMap { entry(id + $0) }
        entries[id] = files.isEmpty ? nil : files
        if files.isEmpty { accessed[id] = nil }
    }

    private var hitRate: Double? { reads > 0 ? Double(hits) / Double(reads) : nil }

    // Sample the cumulative lookup ratio without enumerating the disk index.
    func record(_ id: String, hit: Bool) -> Double? {
        reads += 1
        if hit { hits += 1; accessed[id] = Date() }
        return reads.isMultiple(of: 64) ? hitRate : nil
    }

    func audit(allowDeletion: Bool = false, batch: Int = 16,
               recoverable: (String) -> Bool = { _ in false },
               protected: (String) -> Bool = { _ in true },
               invalidate: (String) -> Void = { _ in },
               remove: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }) throws -> Report {
        if fm.fileExists(atPath: directory.path),
           try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
            throw CocoaError(.fileReadNoPermission)
        }
        if !initialized {
            entries.removeAll()
            if fm.fileExists(atPath: directory.path) {
                for name in try fm.contentsOfDirectory(atPath: directory.path) {
                    guard let id = key(name), let file = entry(name) else { continue }
                    entries[id, default: []].append(file)
                }
            }
            initialized = true
        }
        func size(_ group: [Entry]) -> Int { group.reduce(0) { $0 + $1.bytes } }
        var bytes = entries.values.reduce(0) { $0 + size($1) }
        var removed = 0, failed = 0
        func over() -> Bool { entries.count > maxIDs || bytes > maxBytes }
        func low() -> Bool { entries.count * 10 <= maxIDs * 9 && bytes * 10 <= maxBytes * 9 }
        if allowDeletion && (over() || reclaiming) {
            let dates = entries.mapValues { $0.map(\.modified).max() ?? .distantPast }
            let order = entries.keys.sorted {
                let a = max(accessed[$0] ?? .distantPast, dates[$0] ?? .distantPast)
                let b = max(accessed[$1] ?? .distantPast, dates[$1] ?? .distantPast)
                return a == b ? $0 < $1 : a < b
            }
            for id in order {
                if low() || removed + failed >= batch { break }
                guard let files = entries[id], recoverable(id), !protected(id) else { continue }
                refresh(id)
                bytes += size(entries[id] ?? []) - size(files)
                guard entries[id]?.count == files.count, files.allSatisfy({ entry($0.url.lastPathComponent) == $0 }),
                      !protected(id) else { continue }
                invalidate(id)
                for file in files {
                    guard !protected(id), entry(file.url.lastPathComponent) == file else { break }
                    do { try remove(file.url) } catch { break }
                }
                refresh(id)
                bytes += size(entries[id] ?? []) - size(files)
                if entries[id] == nil { removed += 1 } else { failed += 1; initialized = false }
            }
            reclaiming = !low()
        }
        let orphans = entries.values.reduce(0) { count, files in
            let stems = Set(files.filter { $0.url.pathExtension == "jpg" }.map { $0.url.deletingPathExtension() })
            return count + files.filter { !stems.contains($0.url.deletingPathExtension()) }.count
        }
        return Report(count: entries.count, bytes: bytes, orphans: orphans, removed: removed,
                      failures: failed, over: over(), hitRate: hitRate)
    }
}
