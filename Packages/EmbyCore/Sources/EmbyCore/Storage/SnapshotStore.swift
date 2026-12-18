import Foundation

/// Stale-While-Revalidate (SWR) persistent snapshot cache with LRU eviction.
/// Absorbs the instant-startup design of embymini/snap.ts so the home screen,
/// library pages, and item details render immediately on launch while refreshing quietly.
public actor SnapshotStore {
    private struct IndexEntry: Codable {
        var updatedAt: TimeInterval
        var byteSize: Int
    }

    private let directory: URL
    private let maxTotalBytes: Int
    private let maxSingleEntryBytes: Int
    private let indexURL: URL
    private var index: [String: IndexEntry] = [:]

    public init(directory: URL, maxTotalBytes: Int = 8 * 1024 * 1024) {
        self.directory = directory
        self.maxTotalBytes = maxTotalBytes
        self.maxSingleEntryBytes = maxTotalBytes / 4
        self.indexURL = directory.appendingPathComponent("_index.json")

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: indexURL),
           let loaded = try? JSONDecoder().decode([String: IndexEntry].self, from: data) {
            self.index = loaded
        }
    }

    public func read<T: Decodable>(_ type: T.Type, key: String) -> T? {
        let file = fileURL(for: key)
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    public func write<T: Encodable>(_ value: T, key: String) {
        guard let data = try? JSONEncoder().encode(value),
              data.count <= maxSingleEntryBytes else {
            return
        }

        let safeKey = sanitizeKey(key)
        let file = directory.appendingPathComponent("\(safeKey).json")
        do {
            try data.write(to: file, options: .atomic)
        } catch {
            return
        }

        index[safeKey] = IndexEntry(updatedAt: Date().timeIntervalSince1970, byteSize: data.count)
        evictIfNeeded(protecting: safeKey)
        persistIndex()
    }

    public func totalBytes() -> UInt64 {
        UInt64(index.values.reduce(0) { $0 + $1.byteSize })
    }

    public func clear() {
        for key in index.keys {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(key).json"))
        }
        index.removeAll()
        try? FileManager.default.removeItem(at: indexURL)
    }

    private func evictIfNeeded(protecting protectedKey: String) {
        var total = index.values.reduce(0) { $0 + $1.byteSize }
        guard total > maxTotalBytes else { return }

        let oldestFirst = index.sorted { $0.value.updatedAt < $1.value.updatedAt }
        for (key, entry) in oldestFirst {
            if total <= maxTotalBytes { break }
            if key == protectedKey { continue }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(key).json"))
            total -= entry.byteSize
            index.removeValue(forKey: key)
        }
    }

    private func persistIndex() {
        if let data = try? JSONEncoder().encode(index) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }

    private func fileURL(for key: String) -> URL {
        directory.appendingPathComponent("\(sanitizeKey(key)).json")
    }

    private func sanitizeKey(_ key: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return key.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }.map(String.init).joined()
    }
}
