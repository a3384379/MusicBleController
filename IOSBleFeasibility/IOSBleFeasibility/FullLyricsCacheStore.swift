import CryptoKit
import Foundation

struct FullLyricsCacheEntry: Codable, Equatable, Sendable {
    static let version = 3
    static let validationMetadataVersion = 2
    static let legacyVersion = 1
    static let maximumAge: TimeInterval = 30 * 24 * 60 * 60

    struct Word: Codable, Equatable, Sendable {
        let id: Int
        let startMs: Int64
        let durationMs: Int64
        let text: String
    }

    struct Line: Codable, Equatable, Sendable {
        let index: Int
        let timeMs: Int64
        let durationMs: Int64
        let text: String
        let translation: String?
        let romanization: String?
        let words: [Word]
    }

    let version: Int
    let trackId: String
    let title: String
    let artist: String
    let album: String
    let lines: [Line]
    let savedAt: Date
    /// Sony's stable QRC descriptor. It can cover word timing that is not part
    /// of the bandwidth-limited iOS payload.
    let fingerprint: String?
    /// Digest of the exact lines persisted on iOS, used only for local file
    /// integrity. It must not be sent to Sony as the QRC fingerprint.
    let localContentFingerprint: String?
    let schemaVersion: Int?
    let expectedLineCount: Int?
    let expectedTranslationLineCount: Int?
    let expectedRomanizationLineCount: Int?
    // Older v3 entries could inherit optional text from a provisional window.
    // Only trust a projected (word-timing subset) entry for skipping secondary
    // requests after all positive modes were received for this descriptor.
    let confirmedSecondaryFingerprint: String?

    var canReuseValidatedSecondary: Bool {
        guard let fingerprint else { return false }
        return localContentFingerprint == fingerprint || confirmedSecondaryFingerprint == fingerprint
    }

    init(
        version: Int,
        trackId: String,
        title: String,
        artist: String,
        album: String,
        lines: [Line],
        savedAt: Date,
        fingerprint: String? = nil,
        localContentFingerprint: String? = nil,
        schemaVersion: Int? = nil,
        expectedLineCount: Int? = nil,
        expectedTranslationLineCount: Int? = nil,
        expectedRomanizationLineCount: Int? = nil,
        confirmedSecondaryFingerprint: String? = nil
    ) {
        self.version = version
        self.trackId = trackId
        self.title = title
        self.artist = artist
        self.album = album
        self.lines = lines
        self.savedAt = savedAt
        self.fingerprint = fingerprint
        self.localContentFingerprint = localContentFingerprint
        self.schemaVersion = schemaVersion
        self.expectedLineCount = expectedLineCount
        self.expectedTranslationLineCount = expectedTranslationLineCount
        self.expectedRomanizationLineCount = expectedRomanizationLineCount
        self.confirmedSecondaryFingerprint = confirmedSecondaryFingerprint
    }

    var isValid: Bool {
        (version == Self.version ||
            version == Self.validationMetadataVersion ||
            version == Self.legacyVersion) &&
            !trackId.isEmpty &&
            !normalized(title).isEmpty &&
            !lines.isEmpty &&
            lines.count <= 2_000
    }

    func matches(title: String, artist: String) -> Bool {
        normalized(self.title) == normalized(title) &&
            normalized(self.artist) == normalized(artist)
    }

    var validationDescriptor: FullLyricsCacheValidationDescriptor? {
        guard version == Self.version,
              let fingerprint,
              !fingerprint.isEmpty,
              let localContentFingerprint,
              !localContentFingerprint.isEmpty,
              let schemaVersion,
              let expectedLineCount,
              let expectedTranslationLineCount,
              let expectedRomanizationLineCount else {
            return nil
        }
        let descriptor = FullLyricsCacheValidationDescriptor(
            fingerprint: fingerprint,
            schemaVersion: schemaVersion,
            lineCount: expectedLineCount,
            translationLineCount: expectedTranslationLineCount,
            romanizationLineCount: expectedRomanizationLineCount
        )
        guard descriptor.matchesCachedLines(lines),
              Self.localContentFingerprint(
                title: title,
                artist: artist,
                lines: lines
              ) == localContentFingerprint else {
            return nil
        }
        return descriptor
    }

    static func localContentFingerprint(
        title: String,
        artist: String,
        lines: [Line]
    ) -> String {
        FullLyricsCacheValidationDescriptor.contentFingerprint(
            title: title,
            artist: artist,
            lines: lines
        )
    }

    private func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

struct FullLyricsCacheValidationDescriptor: Codable, Equatable, Sendable {
    let fingerprint: String
    let schemaVersion: Int
    let lineCount: Int
    let translationLineCount: Int
    let romanizationLineCount: Int

    init?(
        object: [String: Any],
        trackId: String,
        currentTrackId: String,
        generation: Int64,
        currentGeneration: Int64
    ) {
        let incomingTrackId = object["trackId"] as? String ?? object["id"] as? String ?? ""
        let incomingGeneration = FullLyricsCacheValidationDescriptor.int64Value(
            object["generation"] ?? object["g"]
        )
        let fingerprint = object["fingerprint"] as? String ?? object["fp"] as? String ?? ""
        let schemaVersion = FullLyricsCacheValidationDescriptor.intValue(
            object["schemaVersion"] ?? object["sv"]
        )
        let lineCount = FullLyricsCacheValidationDescriptor.intValue(
            object["lineCount"] ?? object["n"]
        )
        let translationLineCount = FullLyricsCacheValidationDescriptor.intValue(
            object["translationLineCount"] ?? object["tc"]
        )
        let romanizationLineCount = FullLyricsCacheValidationDescriptor.intValue(
            object["romanizationLineCount"] ?? object["rc"]
        )
        guard !trackId.isEmpty,
              incomingTrackId == trackId,
              incomingTrackId == currentTrackId,
              generation > 0,
              incomingGeneration == generation,
              incomingGeneration == currentGeneration,
              fingerprint.count == 24,
              fingerprint.allSatisfy({ $0.isHexDigit }),
              schemaVersion > 0,
              object["translationLineCount"] != nil || object["tc"] != nil,
              object["romanizationLineCount"] != nil || object["rc"] != nil,
              lineCount > 0,
              translationLineCount >= 0,
              romanizationLineCount >= 0,
              translationLineCount <= lineCount,
              romanizationLineCount <= lineCount else {
            return nil
        }
        self.fingerprint = fingerprint.lowercased()
        self.schemaVersion = schemaVersion
        self.lineCount = lineCount
        self.translationLineCount = translationLineCount
        self.romanizationLineCount = romanizationLineCount
    }

    init(
        fingerprint: String,
        schemaVersion: Int,
        lineCount: Int,
        translationLineCount: Int,
        romanizationLineCount: Int
    ) {
        self.fingerprint = fingerprint.lowercased()
        self.schemaVersion = schemaVersion
        self.lineCount = lineCount
        self.translationLineCount = translationLineCount
        self.romanizationLineCount = romanizationLineCount
    }

    func matchesCachedLines(_ lines: [FullLyricsCacheEntry.Line]) -> Bool {
        guard lines.count == lineCount,
              lines.enumerated().allSatisfy({ $0.offset == $0.element.index }) else { return false }
        let cachedTranslationCount = lines.lazy.filter {
            Self.hasUsableSecondaryText($0.translation)
        }.count
        let cachedRomanizationCount = lines.lazy.filter {
            Self.hasUsableSecondaryText($0.romanization)
        }.count
        return cachedTranslationCount == translationLineCount &&
            cachedRomanizationCount == romanizationLineCount
    }

    func matchesCachedContent(
        title: String,
        artist: String,
        lines: [FullLyricsCacheEntry.Line]
    ) -> Bool {
        matchesCachedLines(lines) &&
            Self.contentFingerprint(title: title, artist: artist, lines: lines) == fingerprint
    }

    static func contentFingerprint(
        title: String,
        artist: String,
        lines: [FullLyricsCacheEntry.Line]
    ) -> String {
        var digest = SHA256()
        updateField(title.trimmingCharacters(in: .whitespacesAndNewlines), digest: &digest)
        updateField(artist.trimmingCharacters(in: .whitespacesAndNewlines), digest: &digest)
        for (index, line) in lines.enumerated() {
            updateField(String(index), digest: &digest)
            updateField(String(line.timeMs), digest: &digest)
            updateField(String(line.durationMs), digest: &digest)
            updateField(line.text, digest: &digest)
            updateField(line.translation ?? "", digest: &digest)
            updateField(line.romanization ?? "", digest: &digest)
            updateField(String(line.words.count), digest: &digest)
            for word in line.words {
                updateField(String(word.startMs), digest: &digest)
                updateField(String(word.durationMs), digest: &digest)
                updateField(word.text, digest: &digest)
            }
        }
        return digest.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    var requestFields: [String: Any] {
        [
            "fp": fingerprint,
            "sv": schemaVersion,
            "n": lineCount,
            "tc": translationLineCount,
            "rc": romanizationLineCount
        ]
    }

    private static func hasUsableSecondaryText(_ value: String?) -> Bool {
        guard let value else { return false }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !normalized.isEmpty && normalized != "null" && normalized != "undefined"
    }

    private static func updateField(_ value: String, digest: inout SHA256) {
        let valueData = Data(value.utf8)
        var length = UInt32(valueData.count).bigEndian
        withUnsafeBytes(of: &length) { digest.update(bufferPointer: $0) }
        digest.update(data: valueData)
    }

    private static func intValue(_ value: Any?) -> Int {
        // Invalid or absent counts must never be interpreted as a verified zero.
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return -1 }
            return number as? Int ?? -1
        }
        if let value = value as? String, let parsed = Int(value) { return parsed }
        return -1
    }

    private static func int64Value(_ value: Any?) -> Int64 {
        Int64(intValue(value))
    }
}

final class FullLyricsCacheStore {
    static let shared = FullLyricsCacheStore()

    // A descriptor belongs to one immutable entry. Disk entries are checked
    // once before installation, including local checksum and line counts.
    final class Record: Sendable {
        let entry: FullLyricsCacheEntry
        let descriptor: FullLyricsCacheValidationDescriptor?

        init(checking entry: FullLyricsCacheEntry) {
            self.entry = entry
            descriptor = entry.validationDescriptor
        }

        init(trackId: String, title: String, artist: String, album: String,
             lines: [FullLyricsCacheEntry.Line], savedAt: Date,
             candidate: FullLyricsCacheValidationDescriptor?) {
            let verified = candidate.flatMap { $0.matchesCachedLines(lines) ? $0 : nil }
            descriptor = verified
            entry = FullLyricsCacheEntry(
                version: FullLyricsCacheEntry.version, trackId: trackId, title: title, artist: artist,
                album: album, lines: lines, savedAt: savedAt,
                fingerprint: verified?.fingerprint,
                localContentFingerprint: verified.map { _ in
                    FullLyricsCacheEntry.localContentFingerprint(title: title, artist: artist, lines: lines)
                },
                schemaVersion: verified?.schemaVersion,
                expectedLineCount: verified?.lineCount,
                expectedTranslationLineCount: verified?.translationLineCount,
                expectedRomanizationLineCount: verified?.romanizationLineCount,
                confirmedSecondaryFingerprint: verified?.fingerprint
            )
        }
    }

    // Prepare snapshots and own all in-memory ordering separately from disk.
    // A slow atomic write or directory prune must not block a memory hit.
    private let preparation = DispatchQueue(label: "com.musicblecontroller.lyrics.prepare", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "com.musicblecontroller.full-lyrics-cache", qos: .utility)
    private var pendingReads: [String: Set<UUID>] = [:]
    private let directoryURL: URL
    private let maximumEntryCount: Int
    private let maximumDiskBytes: Int64
    private let memoryCache = NSCache<NSString, Record>()

    init(
        directoryURL: URL? = nil,
        maximumEntryCount: Int = 80,
        maximumDiskBytes: Int64 = 8 * 1024 * 1024
    ) {
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let baseURL = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? FileManager.default.temporaryDirectory
            self.directoryURL = baseURL
                .appendingPathComponent("MusicBleController", isDirectory: true)
                .appendingPathComponent("FullLyricsCache-v1", isDirectory: true)
        }
        self.maximumEntryCount = max(maximumEntryCount, 1)
        self.maximumDiskBytes = max(maximumDiskBytes, 64 * 1024)
        memoryCache.countLimit = 16
        memoryCache.totalCostLimit = 2 * 1024 * 1024
    }

    func load(
        trackId: String,
        title: String,
        artist: String,
        now: Date = Date(),
        completion: @escaping (FullLyricsCacheEntry?) -> Void
    ) {
        loadRecord(trackId: trackId, title: title, artist: artist, now: now) { completion($0?.entry) }
    }

    func loadRecord(trackId: String, title: String, artist: String, now: Date = Date(),
                    completion: @escaping (Record?) -> Void) {
        guard !trackId.isEmpty else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        preparation.async { [self] in
            if let cached = currentRecord(trackId, title, artist, now) {
                DispatchQueue.main.async { completion(cached) }
                return
            }
            let token = UUID()
            pendingReads[trackId, default: []].insert(token)
            ioQueue.async { [self] in
                let file = fileURL(for: trackId)
                let entry = Self.readEntry(fileURL: file, expectedTrackId: trackId, now: now)
                let loaded = entry.flatMap {
                    isUsable($0, title: title, artist: artist, now: now) ? Record(checking: $0) : nil
                }
                if loaded != nil {
                    try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
                } else {
                    try? FileManager.default.removeItem(at: file)
                }
                preparation.async { [self] in
                    // An overlapping save/removal invalidates only this track.
                    // Do not re-install an older disk read or return it to the UI.
                    let accepted = pendingReads[trackId]?.remove(token) != nil
                    if pendingReads[trackId]?.isEmpty == true { pendingReads.removeValue(forKey: trackId) }
                    if accepted, let loaded { cache(loaded) }
                    let result = accepted ? loaded : currentRecord(trackId, title, artist, now)
                    DispatchQueue.main.async { completion(result) }
                }
            }
        }
    }

    private func currentRecord(_ trackId: String, _ title: String, _ artist: String, _ now: Date) -> Record? {
        guard let record = memoryCache.object(forKey: trackId as NSString),
              isUsable(record.entry, title: title, artist: artist, now: now) else { return nil }
        return record
    }

    private func cache(_ record: Record) {
        memoryCache.setObject(record, forKey: record.entry.trackId as NSString,
                              cost: Self.estimatedCost(record.entry))
    }

    func save(_ entry: FullLyricsCacheEntry) {
        save(preparing: { Record(checking: entry) })
    }

    func save(preparing makeRecord: @escaping () -> Record, completion: @escaping (Record) -> Void = { _ in }) {
        preparation.async { [self] in
            let record = makeRecord()
            let entry = record.entry
            guard entry.isValid else { return }
            pendingReads.removeValue(forKey: entry.trackId)
            cache(record)
            DispatchQueue.main.async { completion(record) }
            ioQueue.async { [self] in
                do {
                    try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
                    let data = try JSONEncoder().encode(entry)
                    try data.write(to: fileURL(for: entry.trackId), options: .atomic)
                    prune(now: Date())
                } catch {
                    // The memory snapshot remains usable if disk persistence fails.
                }
            }
        }
    }

    func remove(trackId: String) {
        guard !trackId.isEmpty else { return }
        preparation.async { [self] in
            pendingReads.removeValue(forKey: trackId)
            memoryCache.removeObject(forKey: trackId as NSString)
            ioQueue.async { [self] in
                try? FileManager.default.removeItem(at: fileURL(for: trackId))
            }
        }
    }

    #if DEBUG
    func afterPreparationForTesting() async {
        await withCheckedContinuation { continuation in
            preparation.async { DispatchQueue.main.async { continuation.resume() } }
        }
    }

    func onDiskQueueForTesting(_ block: @escaping @Sendable () -> Void) {
        ioQueue.async(execute: block)
    }
    #endif

    static func readEntry(
        fileURL: URL,
        expectedTrackId: String,
        now: Date = Date()
    ) -> FullLyricsCacheEntry? {
        guard let data = try? Data(contentsOf: fileURL),
              let entry = try? JSONDecoder().decode(FullLyricsCacheEntry.self, from: data),
              entry.isValid,
              entry.trackId == expectedTrackId,
              now.timeIntervalSince(entry.savedAt) >= 0,
              now.timeIntervalSince(entry.savedAt) <= FullLyricsCacheEntry.maximumAge else {
            return nil
        }
        return entry
    }

    private func isUsable(
        _ entry: FullLyricsCacheEntry,
        title: String,
        artist: String,
        now: Date
    ) -> Bool {
        entry.isValid &&
            now.timeIntervalSince(entry.savedAt) >= 0 &&
            now.timeIntervalSince(entry.savedAt) <= FullLyricsCacheEntry.maximumAge &&
            entry.matches(title: title, artist: artist)
    }

    private func fileURL(for trackId: String) -> URL {
        let digest = SHA256.hash(data: Data(trackId.utf8))
        let filename = digest.map { String(format: "%02x", $0) }.joined() + ".json"
        return directoryURL.appendingPathComponent(filename)
    }

    private func prune(now: Date) {
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .contentModificationDateKey,
            .fileSizeKey
        ]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        var records: [(url: URL, date: Date, size: Int64)] = []
        for url in urls where url.pathExtension == "json" {
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else {
                continue
            }
            let date = values.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(date) > FullLyricsCacheEntry.maximumAge {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            records.append((url, date, Int64(values.fileSize ?? 0)))
        }
        records.sort { $0.date > $1.date }
        var retainedBytes: Int64 = 0
        for (index, record) in records.enumerated() {
            let exceedsCount = index >= maximumEntryCount
            let exceedsBytes = retainedBytes + record.size > maximumDiskBytes
            if exceedsCount || exceedsBytes {
                try? FileManager.default.removeItem(at: record.url)
            } else {
                retainedBytes += record.size
            }
        }
    }

    static func estimatedCost(_ entry: FullLyricsCacheEntry) -> Int {
        var totalCost: Int = 0
        for line in entry.lines {
            var lineCost: Int = line.text.utf8.count
            if let translation = line.translation {
                lineCost += translation.utf8.count
            }
            if let romanization = line.romanization {
                lineCost += romanization.utf8.count
            }
            for word in line.words {
                lineCost += word.text.utf8.count
                lineCost += 32
            }
            totalCost += lineCost
        }
        return totalCost
    }
}
