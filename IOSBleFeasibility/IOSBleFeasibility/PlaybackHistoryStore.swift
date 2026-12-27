import Foundation

final class PlaybackHistoryStore {
    #if DEBUG && targetEnvironment(simulator)
    static let shared: PlaybackHistoryStore = {
        guard ProcessInfo.processInfo.arguments.contains("--history-reading-ui-test") else {
            return PlaybackHistoryStore()
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return PlaybackHistoryStore(storageRoot: root)
    }()
    #else
    static let shared = PlaybackHistoryStore()
    #endif

    private let queue = DispatchQueue(label: "com.sqz.IOSBleFeasibility.PlaybackHistoryStore")
    private let fileManager = FileManager.default
    static let maxSessions = 2_000
    private var cachedSessions: [PlaybackHistorySession]?

    private let storageRoot: URL?

    init(storageRoot: URL? = nil) { self.storageRoot = storageRoot }

    private var directoryURL: URL {
        if let storageRoot { return storageRoot }
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("PlaybackHistory", isDirectory: true)
    }

    private var sessionsURL: URL {
        directoryURL.appendingPathComponent("sessions.json")
    }

    private var syncStateURL: URL {
        directoryURL.appendingPathComponent("sync_state.json")
    }

    private func statsURL(range: String) -> URL {
        directoryURL.appendingPathComponent("stats_\(range.lowercased()).json")
    }

    // Read both files in one queue turn, never substituting an empty snapshot for corrupt data.
    func loadSnapshot(completion: @escaping (([PlaybackHistorySession], Int64?)?) -> Void) {
        queue.async {
            let rows: [PlaybackHistorySession]
            if self.fileManager.fileExists(atPath: self.sessionsURL.path) {
                guard let saved = self.readDecodable([PlaybackHistorySession].self, from: self.sessionsURL)
                else { return completion(nil) }
                rows = saved
            } else {
                rows = []
            }
            self.cachedSessions = rows
            var cursor: Int64 = 0
            if self.fileManager.fileExists(atPath: self.syncStateURL.path) {
                guard let state = self.readDecodable(PlaybackHistorySyncState.self, from: self.syncStateURL),
                      state.lastSyncedSessionId >= 0 else {
                    // Keep readable history visible. Do not silently replay or skip records.
                    return completion((rows, nil))
                }
                cursor = state.lastSyncedSessionId
            }
            if rows.isEmpty && cursor > 0 { return completion((rows, nil)) }
            if let open = rows.filter({ $0.endedAt == nil && $0.sessionId > 0 }).map({ $0.sessionId }).min() {
                cursor = min(cursor, open - 1)
            }
            completion((rows, cursor))
        }
    }

    func loadSessions(completion: @escaping ([PlaybackHistorySession]) -> Void) {
        queue.async {
            completion(self.readSessions())
        }
    }

    func loadSyncState(completion: @escaping (PlaybackHistorySyncState) -> Void) {
        queue.async {
            completion(self.readSyncState())
        }
    }

    func loadStats(completion: @escaping ([String: PlaybackStatsSnapshot]) -> Void) {
        queue.async {
            var result: [String: PlaybackStatsSnapshot] = [:]
            for range in ["TODAY", "WEEK", "MONTH"] {
                if let stats = self.readDecodable(
                    PlaybackStatsSnapshot.self,
                    from: self.statsURL(range: range)
                ) {
                    result[range] = stats
                }
            }
            completion(result)
        }
    }

    func mergeSessions(
        _ sessions: [PlaybackHistorySession],
        checkpoint: Int64? = nil,
        onFailure: @escaping () -> Void,
        completion: @escaping ([PlaybackHistorySession]) -> Void
    ) {
        queue.async {
            if self.fileManager.fileExists(atPath: self.sessionsURL.path), self.cachedSessions == nil,
               self.readDecodable([PlaybackHistorySession].self, from: self.sessionsURL) == nil {
                return onFailure()
            }
            let existing = self.readSessions()
            var merged = Dictionary(existing.map { ($0.sessionId, $0) }, uniquingKeysWith: { _, last in last })
            sessions.forEach { merged[$0.sessionId] = $0 }
            let sorted = merged.values
                .sorted { $0.sessionId > $1.sessionId }
                .prefix(Self.maxSessions)
            let result = Array(sorted)
            if result != existing {
                guard self.writeEncodable(result, to: self.sessionsURL) else { return onFailure() }
                self.cachedSessions = result
            }
            if let checkpoint, self.readSyncState().lastSyncedSessionId != checkpoint {
                let state = PlaybackHistorySyncState(lastSyncedSessionId: checkpoint)
                guard self.writeEncodable(state, to: self.syncStateURL) else { return onFailure() }
            }
            completion(result)
        }
    }

    func saveSyncState(_ state: PlaybackHistorySyncState) {
        queue.async {
            self.writeEncodable(state, to: self.syncStateURL)
        }
    }

    func saveStats(_ stats: PlaybackStatsSnapshot) {
        queue.async {
            self.writeEncodable(stats, to: self.statsURL(range: stats.range))
        }
    }

    func clearChecked(completion: @escaping (Bool) -> Void) {
        queue.async {
            self.cachedSessions = nil
            let urls = [self.syncStateURL, self.sessionsURL] +
                ["TODAY", "WEEK", "MONTH"].map { self.statsURL(range: $0) }
            do {
                for url in urls where self.fileManager.fileExists(atPath: url.path) {
                    try self.fileManager.removeItem(at: url)
                }
                completion(true)
            } catch {
                completion(false)
            }
        }
    }

    func clear(completion: @escaping () -> Void) {
        clearChecked { _ in completion() }
    }

    private func ensureDirectory() {
        try? fileManager.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
    }

    private func readSessions() -> [PlaybackHistorySession] {
        if let cachedSessions { return cachedSessions }
        guard let rows = readDecodable([PlaybackHistorySession].self, from: sessionsURL) else { return [] }
        cachedSessions = rows
        return rows
    }

    private func readSyncState() -> PlaybackHistorySyncState {
        readDecodable(PlaybackHistorySyncState.self, from: syncStateURL) ??
            PlaybackHistorySyncState()
    }

    private func readDecodable<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    @discardableResult
    private func writeEncodable<T: Encodable>(_ value: T, to url: URL) -> Bool {
        ensureDirectory()
        do {
            try JSONEncoder().encode(value).write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
