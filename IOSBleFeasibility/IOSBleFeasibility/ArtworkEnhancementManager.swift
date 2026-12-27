import CoreImage
import CryptoKit
import Foundation
import UIKit

enum ArtworkDisplayQuality: Int, Comparable {
    case placeholder = 0
    case preview = 1
    case hq = 2
    case enhanced = 3

    static func < (lhs: ArtworkDisplayQuality, rhs: ArtworkDisplayQuality) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var label: String {
        switch self {
        case .placeholder: return AppLocalization.string("占位图")
        case .preview: return AppLocalization.string("预览图")
        case .hq: return AppLocalization.string("高清图")
        case .enhanced: return AppLocalization.string("增强图")
        }
    }
}

struct ArtworkEnhancementRequest {
    let artworkId: String
    let sourceData: Data
    let sourcePixelWidth: Int
    let sourcePixelHeight: Int
    let targetPixelSize: Int
    let sharpness: Double
    let screenScale: CGFloat
}

struct ArtworkEnhancementResult {
    var cacheStats: (files: Int, bytes: Int64)? = nil
    let artworkId: String
    let sourceHash: String
    let image: UIImage
    let fileURL: URL
    let sourcePixelSize: CGSize
    let enhancedPixelSize: CGSize
    let processingTimeMs: Int
    let edgeGainPercent: Double
    let shouldAutoDisplay: Bool
}

struct ArtworkEnhancementDebugStatus: Equatable {
    var enabled: Bool = true
    var currentSource: String = "-"
    var target: String = "-"
    var targetPixelSize: Int = 780
    var sharpness: Double = 0.30
    var displayQuality: ArtworkDisplayQuality = .placeholder
    var cacheHit: Bool = false
    var lastProcessingCostMs: Int = 0
    var lastEdgeGainPercent: Double = 0
    var enhancedCacheFiles: Int = 0
    var enhancedCacheBytes: Int64 = 0
    var lastMessage: String = "-"
}

private struct ArtworkEnhancedMetadata: Codable {
    let artworkId: String
    let sourceHash: String
    let cacheKey: String
    let algorithmVersion: String
    let targetPixelSize: Int
    let sharpness: Double
    let sourcePixelWidth: Int
    let sourcePixelHeight: Int
    let enhancedPixelWidth: Int
    let enhancedPixelHeight: Int
    let bytes: Int
    let format: String
    let sha256: String
    let processingTimeMs: Int
    let edgeSharpnessOriginal: Double
    let edgeSharpnessEnhanced: Double
    let edgeGainPercent: Double
    let shouldAutoDisplay: Bool
    let createdAt: TimeInterval
}

final class ArtworkEnhancementManager {
    static let shared = ArtworkEnhancementManager()

    static let defaultSharpness: Double = 0.30
    static let defaultTargetPixelSize = 780
    static let targetPixelSizeOptions = [560, 680, 780]
    static let sharpnessOptions = [0.20, 0.30, 0.40]
    static let algorithmVersion = "lanczos-sharpen-v1"

    private let queue = DispatchQueue(label: "com.sqz.IOSBleFeasibility.artworkEnhancement", qos: .utility)
    private let ciContext = CIContext(options: [
        .workingColorSpace: CGColorSpaceCreateDeviceRGB(),
        .outputColorSpace: CGColorSpaceCreateDeviceRGB()
    ])
    private let tokenLock = NSLock()
    private var activeRequestTokens: [String: UUID] = [:]

    private let storageRoot: URL?
    private var statsWaiters: [(Int, Int64) -> Void] = []
    private var maintenanceScheduled = false

    init(storageRoot: URL? = nil) { self.storageRoot = storageRoot }

    func normalizedTargetPixelSize(_ value: Int) -> Int {
        Self.targetPixelSizeOptions.min { abs($0 - value) < abs($1 - value) } ?? Self.defaultTargetPixelSize
    }

    func normalizedSharpness(_ value: Double) -> Double {
        Self.sharpnessOptions.min { abs($0 - value) < abs($1 - value) } ?? Self.defaultSharpness
    }

    func loadEnhancedArtwork(artworkId: String, target: Int, sharpness: Double,
                             completion: @escaping (ArtworkEnhancementResult?) -> Void) {
        queue.async {
            let result = self.cachedEnhancedArtwork(artworkId: artworkId,
                targetPixelSize: target, sharpness: sharpness)
            DispatchQueue.main.async { completion(result) }
        }
    }

    func cachedEnhancedArtwork(
        artworkId: String,
        targetPixelSize: Int,
        sharpness: Double,
        logger: ((String) -> Void)? = nil
    ) -> ArtworkEnhancementResult? {
        let targetSize = normalizedTargetPixelSize(targetPixelSize)
        let sharpness = normalizedSharpness(sharpness)
        let latestURL = latestMetadataURL(artworkId: artworkId)
        guard let metadata = readMetadata(from: latestURL),
              metadata.algorithmVersion == Self.algorithmVersion,
              metadata.targetPixelSize == targetSize,
              abs(metadata.sharpness - sharpness) < 0.001 else {
            logger?("[ArtworkEnhance] cache miss id=\(artworkId) target=\(targetSize) sharpness=\(String(format: "%.2f", sharpness))")
            return nil
        }

        let imageURL = imageURL(cacheKey: metadata.cacheKey)
        guard let data = try? Data(contentsOf: imageURL),
              let image = UIImage(data: data) else {
            logger?("[ArtworkEnhance] cache invalid id=\(artworkId)")
            try? FileManager.default.removeItem(at: imageURL)
            try? FileManager.default.removeItem(at: latestURL)
            return nil
        }

        logger?(
            "[ArtworkEnhance] cache hit id=\(artworkId) " +
                "pixel=\(metadata.enhancedPixelWidth)x\(metadata.enhancedPixelHeight) " +
                "bytes=\(metadata.bytes)"
        )
        return ArtworkEnhancementResult(
            artworkId: artworkId,
            sourceHash: metadata.sourceHash,
            image: image,
            fileURL: imageURL,
            sourcePixelSize: CGSize(width: metadata.sourcePixelWidth, height: metadata.sourcePixelHeight),
            enhancedPixelSize: CGSize(width: metadata.enhancedPixelWidth, height: metadata.enhancedPixelHeight),
            processingTimeMs: metadata.processingTimeMs,
            edgeGainPercent: metadata.edgeGainPercent,
            shouldAutoDisplay: metadata.shouldAutoDisplay
        )
    }

    func enhance(
        request: ArtworkEnhancementRequest,
        logger: @escaping (String) -> Void,
        completion: @escaping (Result<ArtworkEnhancementResult, Error>) -> Void
    ) {
        let token = UUID()
        let id = request.artworkId
        tokenLock.withLock { activeRequestTokens[id] = token }
        queue.async { [weak self] in
            guard let self else { return }
            let result = Result {
                try self.ensureNotCancelled(artworkId: id, token: token)
                return try self.performEnhancement(request: request, token: token, logger: logger)
            }
            DispatchQueue.main.async {
                // A replacement may arrive after encoding, before main-thread delivery.
                let current = self.tokenLock.withLock {
                    guard self.activeRequestTokens[id] == token else { return false }
                    self.activeRequestTokens[id] = nil
                    return true
                }
                completion(current ? result : .failure(EnhancementError.cancelled))
            }
        }
    }

    func cancel(artworkId: String) {
        tokenLock.withLock { activeRequestTokens[artworkId] = nil }
    }

    func loadCacheStats(_ completion: @escaping (Int, Int64) -> Void) {
        queue.async {
            self.statsWaiters.append(completion)
            guard self.statsWaiters.count == 1 else { return }
            self.queue.async {
                let callbacks = self.statsWaiters
                self.statsWaiters.removeAll()
                let stats = self.cacheStats()
                DispatchQueue.main.async { callbacks.forEach { $0(stats.files, stats.bytes) } }
            }
            guard !self.maintenanceScheduled else { return }
            self.maintenanceScheduled = true
            self.queue.asyncAfter(deadline: .now() + 1) { self.repairLatestPointers() }
        }
    }

    // Never remove an unreadable pointer or a pointer that another version now owns.
    func repairLatestPointers() {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: cacheDirectory(), includingPropertiesForKeys: nil) else { return }
        repairBatch(urls.filter { $0.lastPathComponent.hasSuffix("_latest_v1.json") }[...])
    }

    private func repairBatch(_ urls: ArraySlice<URL>) {
        for url in urls.prefix(32) {
            guard let meta = readMetadata(from: url),
                  latestMetadataURL(artworkId: meta.artworkId) == url,
                  meta.cacheKey.count == 64, meta.cacheKey.allSatisfy({ $0.isHexDigit }) else { continue }
            do {
                _ = try FileManager.default.attributesOfItem(atPath: imageURL(cacheKey: meta.cacheKey).path)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                if readMetadata(from: url)?.cacheKey == meta.cacheKey {
                    try? FileManager.default.removeItem(at: url)
                }
            } catch { continue }
        }
        if urls.count > 32 {
            queue.asyncAfter(deadline: .now() + 0.02) { self.repairBatch(urls.dropFirst(32)) }
        }
    }

    func clearCache(completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            try? FileManager.default.removeItem(at: self.cacheDirectory())
            completion?()
        }
    }

    func clearCachedArtwork(artworkId: String, completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            let latestURL = self.latestMetadataURL(artworkId: artworkId)
            if let metadata = self.readMetadata(from: latestURL) {
                try? FileManager.default.removeItem(at: self.imageURL(cacheKey: metadata.cacheKey))
                try? FileManager.default.removeItem(at: self.metadataURL(cacheKey: metadata.cacheKey))
            }
            try? FileManager.default.removeItem(at: latestURL)
            completion?()
        }
    }

    func cacheStats() -> (files: Int, bytes: Int64) {
        let directory = cacheDirectory()
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return (0, 0)
        }
        var bytes: Int64 = 0
        var files = 0
        for url in urls where url.pathExtension.lowercased() == "jpg" {
            files += 1
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            bytes += Int64(values?.fileSize ?? 0)
        }
        return (files, bytes)
    }

    private func performEnhancement(
        request: ArtworkEnhancementRequest,
        token: UUID,
        logger: (String) -> Void
    ) throws -> ArtworkEnhancementResult {
        let sourceHash = Self.sha256Data(request.sourceData)
        let targetSize = normalizedTargetPixelSize(request.targetPixelSize)
        let sharpness = normalizedSharpness(request.sharpness)
        let sourceWidth = request.sourcePixelWidth
        let sourceHeight = request.sourcePixelHeight
        logger("[ArtworkEnhance] request id=\(request.artworkId)")

        guard sourceWidth >= 220, sourceHeight >= 220 else {
            throw EnhancementError.skipped("source too small")
        }
        guard sourceWidth < targetSize || sourceHeight < targetSize else {
            throw EnhancementError.skipped("source already large enough")
        }

        let cacheKey = Self.sha256(
            request.artworkId +
                sourceHash +
                Self.algorithmVersion +
                "\(targetSize)" +
                String(format: "%.2f", sharpness)
        )
        if let cached = cachedResult(
            artworkId: request.artworkId,
            sourceHash: sourceHash,
            cacheKey: cacheKey
        ) {
            logger("[ArtworkEnhance] cache hit id=\(request.artworkId) pixel=\(Int(cached.enhancedPixelSize.width))x\(Int(cached.enhancedPixelSize.height))")
            return cached
        }

        try ensureNotCancelled(artworkId: request.artworkId, token: token)
        logger(
            "[ArtworkEnhance] start id=\(request.artworkId) " +
                "source=\(sourceWidth)x\(sourceHeight) target=\(targetSize)x\(targetSize) " +
                "sharpness=\(String(format: "%.2f", sharpness))"
        )

        let decodeStart = Date()
        guard let input = CIImage(
            data: request.sourceData,
            options: [.applyOrientationProperty: true]
        ) else {
            throw EnhancementError.skipped("decode failed")
        }
        logger("[ArtworkEnhance] decode costMs=\(Self.elapsedMs(since: decodeStart))")

        try ensureNotCancelled(artworkId: request.artworkId, token: token)
        let resizeStart = Date()
        let scale = CGFloat(targetSize) / max(input.extent.width, input.extent.height)
        guard let lanczos = CIFilter(name: "CILanczosScaleTransform") else {
            throw EnhancementError.failed("Lanczos filter unavailable")
        }
        lanczos.setValue(input, forKey: kCIInputImageKey)
        lanczos.setValue(scale, forKey: kCIInputScaleKey)
        lanczos.setValue(1.0, forKey: kCIInputAspectRatioKey)
        guard let resized = lanczos.outputImage else {
            throw EnhancementError.failed("resize failed")
        }
        logger("[ArtworkEnhance] resize costMs=\(Self.elapsedMs(since: resizeStart))")

        try ensureNotCancelled(artworkId: request.artworkId, token: token)
        let sharpenStart = Date()
        guard let sharpen = CIFilter(name: "CISharpenLuminance") else {
            throw EnhancementError.failed("sharpen filter unavailable")
        }
        sharpen.setValue(resized, forKey: kCIInputImageKey)
        sharpen.setValue(sharpness, forKey: kCIInputSharpnessKey)
        guard let sharpened = sharpen.outputImage else {
            throw EnhancementError.failed("sharpen failed")
        }
        logger("[ArtworkEnhance] sharpen costMs=\(Self.elapsedMs(since: sharpenStart))")

        try ensureNotCancelled(artworkId: request.artworkId, token: token)
        let renderRect = CGRect(x: 0, y: 0, width: targetSize, height: targetSize)
        guard let cgImage = ciContext.createCGImage(sharpened, from: renderRect) else {
            throw EnhancementError.failed("render failed")
        }
        let baselineStart = Date()
        guard let baselineCGImage = ciContext.createCGImage(resized, from: renderRect) else {
            throw EnhancementError.failed("baseline render failed")
        }
        let originalSharpness = Self.edgeSharpness(cgImage: baselineCGImage)
        let enhancedSharpness = Self.edgeSharpness(cgImage: cgImage)
        let edgeGain = originalSharpness > 0
            ? ((enhancedSharpness / originalSharpness) - 1.0) * 100.0
            : 0.0
        let shouldAutoDisplay = edgeGain >= 5.0
        logger(
            "[ArtworkEnhance] edge original=\(String(format: "%.4f", originalSharpness)) " +
                "enhanced=\(String(format: "%.4f", enhancedSharpness)) " +
                "gain=\(String(format: "%.2f", edgeGain))% " +
                "autoDisplay=\(shouldAutoDisplay) " +
                "costMs=\(Self.elapsedMs(since: baselineStart))"
        )

        let encodeStart = Date()
        let enhancedImage = UIImage(cgImage: cgImage, scale: request.screenScale, orientation: .up)
        guard let jpegData = enhancedImage.jpegData(compressionQuality: 0.95) else {
            throw EnhancementError.failed("encode failed")
        }
        logger("[ArtworkEnhance] encode costMs=\(Self.elapsedMs(since: encodeStart))")

        try ensureNotCancelled(artworkId: request.artworkId, token: token)
        try FileManager.default.createDirectory(
            at: cacheDirectory(),
            withIntermediateDirectories: true
        )
        let imageURL = imageURL(cacheKey: cacheKey)
        try jpegData.write(to: imageURL, options: .atomic)
        let metadata = ArtworkEnhancedMetadata(
            artworkId: request.artworkId,
            sourceHash: sourceHash,
            cacheKey: cacheKey,
            algorithmVersion: Self.algorithmVersion,
            targetPixelSize: targetSize,
            sharpness: sharpness,
            sourcePixelWidth: sourceWidth,
            sourcePixelHeight: sourceHeight,
            enhancedPixelWidth: cgImage.width,
            enhancedPixelHeight: cgImage.height,
            bytes: jpegData.count,
            format: "jpg",
            sha256: Self.sha256Data(jpegData),
            processingTimeMs: Self.elapsedMs(since: decodeStart),
            edgeSharpnessOriginal: originalSharpness,
            edgeSharpnessEnhanced: enhancedSharpness,
            edgeGainPercent: edgeGain,
            shouldAutoDisplay: shouldAutoDisplay,
            createdAt: Date().timeIntervalSince1970
        )
        let metadataData = try JSONEncoder().encode(metadata)
        try metadataData.write(to: metadataURL(cacheKey: cacheKey), options: .atomic)
        try metadataData.write(to: latestMetadataURL(artworkId: request.artworkId), options: .atomic)

        logger(
            "[ArtworkEnhance] saved bytes=\(jpegData.count) format=jpg " +
                "sha256=\(metadata.sha256)"
        )
        logger("[ArtworkEnhance] success totalCostMs=\(metadata.processingTimeMs)")
        let cleanupStart = DispatchTime.now().uptimeNanoseconds
        let stats = cleanupCache(protectedCacheKey: cacheKey)
        let cleanupMs = (DispatchTime.now().uptimeNanoseconds - cleanupStart) / 1_000_000
        logger("[ArtworkEnhance] cleanupMs=\(cleanupMs) statsReady=\(stats != nil)")
        return ArtworkEnhancementResult(
            cacheStats: stats,
            artworkId: request.artworkId,
            sourceHash: sourceHash,
            image: enhancedImage,
            fileURL: imageURL,
            sourcePixelSize: CGSize(width: sourceWidth, height: sourceHeight),
            enhancedPixelSize: CGSize(width: cgImage.width, height: cgImage.height),
            processingTimeMs: metadata.processingTimeMs,
            edgeGainPercent: edgeGain,
            shouldAutoDisplay: shouldAutoDisplay
        )
    }

    private func cachedResult(
        artworkId: String,
        sourceHash: String,
        cacheKey: String
    ) -> ArtworkEnhancementResult? {
        let metadataURL = metadataURL(cacheKey: cacheKey)
        guard let metadata = readMetadata(from: metadataURL),
              metadata.artworkId == artworkId,
              metadata.sourceHash == sourceHash,
              let data = try? Data(contentsOf: imageURL(cacheKey: cacheKey)),
              let image = UIImage(data: data) else {
            return nil
        }
        return ArtworkEnhancementResult(
            artworkId: artworkId,
            sourceHash: metadata.sourceHash,
            image: image,
            fileURL: imageURL(cacheKey: cacheKey),
            sourcePixelSize: CGSize(width: metadata.sourcePixelWidth, height: metadata.sourcePixelHeight),
            enhancedPixelSize: CGSize(width: metadata.enhancedPixelWidth, height: metadata.enhancedPixelHeight),
            processingTimeMs: metadata.processingTimeMs,
            edgeGainPercent: metadata.edgeGainPercent,
            shouldAutoDisplay: metadata.shouldAutoDisplay
        )
    }

    private func ensureNotCancelled(artworkId: String, token: UUID) throws {
        if tokenLock.withLock({ activeRequestTokens[artworkId] != token }) {
            throw EnhancementError.cancelled
        }
    }

    func cleanupCache(protectedCacheKey: String) -> (files: Int, bytes: Int64)? {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let urls = try? fm.contentsOfDirectory(at: cacheDirectory(),
            includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return nil }
        var rows: [(url: URL, date: Date, size: Int64)] = []
        var bytes: Int64 = 0
        for url in urls where url.pathExtension.lowercased() == "jpg" {
            guard let values = try? url.resourceValues(forKeys: keys),
                  let size = values.fileSize else { return nil }
            bytes += Int64(size)
            rows.append((url, values.contentModificationDate ?? .distantPast, Int64(size)))
        }
        var count = rows.count
        guard count > 500 || bytes > 300_000_000 else { return (count, bytes) }
        rows.sort {
            if $0.date == $1.date { return $0.url.lastPathComponent < $1.url.lastPathComponent }
            return $0.date < $1.date
        }
        for row in rows {
            if count <= 500 && bytes <= 300_000_000 { break }
            let key = row.url.deletingPathExtension().lastPathComponent
            guard key != protectedCacheKey else { continue }
            let metaURL = metadataURL(cacheKey: key)
            let meta = readMetadata(from: metaURL)
            do { try fm.removeItem(at: row.url) }
            catch { if fm.fileExists(atPath: row.url.path) { continue } }
            count -= 1
            bytes -= row.size
            if let meta, meta.cacheKey == key {
                let latest = latestMetadataURL(artworkId: meta.artworkId)
                if readMetadata(from: latest)?.cacheKey == key { try? fm.removeItem(at: latest) }
            }
            try? fm.removeItem(at: metaURL)
        }
        return (count, bytes)
    }

    private func readMetadata(from url: URL) -> ArtworkEnhancedMetadata? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ArtworkEnhancedMetadata.self, from: data)
    }

    private func cacheDirectory() -> URL {
        if let storageRoot { return storageRoot }
        let documents = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        )[0]
        return documents
            .appendingPathComponent("AlbumArtCache", isDirectory: true)
            .appendingPathComponent("Enhanced", isDirectory: true)
    }

    private func imageURL(cacheKey: String) -> URL {
        cacheDirectory()
            .appendingPathComponent(cacheKey)
            .appendingPathExtension("jpg")
    }

    private func metadataURL(cacheKey: String) -> URL {
        cacheDirectory()
            .appendingPathComponent(cacheKey)
            .appendingPathExtension("json")
    }

    private func latestMetadataURL(artworkId: String) -> URL {
        let latestKey = Self.sha256(artworkId) + "_latest_v1"
        return cacheDirectory()
            .appendingPathComponent(latestKey)
            .appendingPathExtension("json")
    }

    private static func sha256(_ value: String) -> String {
        sha256Data(Data(value.utf8))
    }

    private static func sha256Data(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func elapsedMs(since start: Date) -> Int {
        Int(Date().timeIntervalSince(start) * 1_000)
    }

    private static func edgeSharpness(cgImage: CGImage) -> Double {
        let size = 96
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &pixels,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return 0
        }
        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        var gray = [Double](repeating: 0, count: size * size)
        for y in 0..<size {
            for x in 0..<size {
                let offset = (y * size + x) * 4
                let red = Double(pixels[offset])
                let green = Double(pixels[offset + 1])
                let blue = Double(pixels[offset + 2])
                gray[y * size + x] = 0.299 * red + 0.587 * green + 0.114 * blue
            }
        }

        var sum = 0.0
        var count = 0
        for y in 1..<(size - 1) {
            for x in 1..<(size - 1) {
                let a = gray[(y - 1) * size + (x - 1)]
                let b = gray[(y - 1) * size + x]
                let c = gray[(y - 1) * size + (x + 1)]
                let d = gray[y * size + (x - 1)]
                let f = gray[y * size + (x + 1)]
                let g = gray[(y + 1) * size + (x - 1)]
                let h = gray[(y + 1) * size + x]
                let i = gray[(y + 1) * size + (x + 1)]
                let gx = -a + c - 2 * d + 2 * f - g + i
                let gy = -a - 2 * b - c + g + 2 * h + i
                sum += sqrt(gx * gx + gy * gy)
                count += 1
            }
        }
        return count > 0 ? sum / Double(count) : 0
    }

    enum EnhancementError: LocalizedError {
        case skipped(String)
        case failed(String)
        case cancelled

        var errorDescription: String? {
            switch self {
            case .skipped(let reason):
                return reason
            case .failed(let reason):
                return reason
            case .cancelled:
                return "cancelled"
            }
        }
    }
}
