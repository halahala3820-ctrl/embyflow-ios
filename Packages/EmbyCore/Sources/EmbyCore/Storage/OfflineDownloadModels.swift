import Foundation

public enum OfflineDownloadStatus: Codable, Equatable, Sendable {
    case queued
    case downloading
    case paused
    case completed
    case failed(String)

    public var isTerminalSuccess: Bool {
        if case .completed = self { return true }
        return false
    }

    public var readableLabel: String {
        switch self {
        case .queued: return "等待下载"
        case .downloading: return "下载中"
        case .paused: return "已暂停"
        case .completed: return "已缓存"
        case .failed(let msg): return "失败：\(msg)"
        }
    }
}

public struct OfflineDownloadRecord: Codable, Identifiable, Equatable, Sendable {
    public let id: String            // Matches Emby item.id for 1-to-1 offline lookup
    public let itemId: String
    public let seriesId: String?
    public let title: String
    public let subtitle: String?
    public let container: String
    public let mediaSourceId: String
    public let streamURLString: String
    public let serverBaseURL: String
    public let runtimeTicks: Int64?
    public var totalBytes: Int64
    public var downloadedBytes: Int64
    public var localFilename: String
    public var status: OfflineDownloadStatus
    public let createdAt: Date

    public init(
        itemId: String,
        seriesId: String? = nil,
        title: String,
        subtitle: String? = nil,
        container: String,
        mediaSourceId: String,
        streamURLString: String,
        serverBaseURL: String,
        runtimeTicks: Int64? = nil,
        totalBytes: Int64 = 0,
        downloadedBytes: Int64 = 0,
        localFilename: String? = nil,
        status: OfflineDownloadStatus = .queued,
        createdAt: Date = Date()
    ) {
        self.id = itemId
        self.itemId = itemId
        self.seriesId = seriesId
        self.title = title
        self.subtitle = subtitle
        self.container = container.isEmpty ? "mkv" : container
        self.mediaSourceId = mediaSourceId
        self.streamURLString = streamURLString
        self.serverBaseURL = serverBaseURL
        self.runtimeTicks = runtimeTicks
        self.totalBytes = totalBytes
        self.downloadedBytes = downloadedBytes
        self.localFilename = localFilename ?? "\(itemId).\(self.container)"
        self.status = status
        self.createdAt = createdAt
    }

    public var progressFraction: Double {
        guard totalBytes > 0 else { return status.isTerminalSuccess ? 1.0 : 0.0 }
        return min(1.0, max(0.0, Double(downloadedBytes) / Double(totalBytes)))
    }
}

/// Pure-Swift offline download manifest persistence and local file resolver.
public actor OfflineManifestStore {
    private let directory: URL
    private let manifestURL: URL
    private var records: [String: OfflineDownloadRecord] = [:]

    public init(directory: URL) {
        self.directory = directory
        self.manifestURL = directory.appendingPathComponent("manifest.json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        if let data = try? Data(contentsOf: manifestURL),
           let list = try? JSONDecoder().decode([OfflineDownloadRecord].self, from: data) {
            for rec in list {
                records[rec.id] = rec
            }
        }
    }

    public func allRecords() -> [OfflineDownloadRecord] {
        records.values.sorted { $0.createdAt > $1.createdAt }
    }

    public func record(forItemId itemId: String) -> OfflineDownloadRecord? {
        records[itemId]
    }

    public func upsert(_ record: OfflineDownloadRecord) {
        records[record.id] = record
        persist()
    }

    public func remove(itemId: String) {
        if let rec = records.removeValue(forKey: itemId) {
            try? FileManager.default.removeItem(at: fileURL(for: rec))
        }
        persist()
    }

    public func fileURL(for record: OfflineDownloadRecord) -> URL {
        directory.appendingPathComponent(record.localFilename)
    }

    /// Returns the verified on-disk file URL when an item is completely downloaded and still exists.
    public func completedFileURL(forItemId itemId: String) -> URL? {
        guard let rec = records[itemId], rec.status.isTerminalSuccess else { return nil }
        let url = fileURL(for: rec)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    public func totalDiskBytes() -> UInt64 {
        var total: UInt64 = 0
        for rec in records.values where rec.status.isTerminalSuccess {
            let url = fileURL(for: rec)
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += UInt64(size)
            }
        }
        return total
    }

    private func persist() {
        let list = allRecords()
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: manifestURL, options: .atomic)
        }
    }
}
