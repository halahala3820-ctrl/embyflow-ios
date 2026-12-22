import Foundation

/// Pure-Swift helpers for search history deduplication and display-aware image thumbnail budgets.
public enum SearchHistoryManager {
    public static let maxEntries = 12

    public static func record(_ term: String, into existing: [String]) -> [String] {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return existing }
        var list = existing.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }
        list.insert(trimmed, at: 0)
        if list.count > maxEntries {
            list.removeSubrange(maxEntries..<list.count)
        }
        return list
    }

    public static func remove(_ term: String, from existing: [String]) -> [String] {
        existing.filter { $0.caseInsensitiveCompare(term) != .orderedSame }
    }
}

public enum ImageSizeTier: String, Sendable {
    case avatar      // 180px max edge
    case poster      // 420px max edge
    case wideCard    // 680px max edge
    case backdrop    // 1400px max edge

    public var maxPixelSize: Int {
        switch self {
        case .avatar: return 180
        case .poster: return 420
        case .wideCard: return 680
        case .backdrop: return 1400
        }
    }

    /// Infers an appropriate client-side ImageIO downsampling pixel cap from the Emby URL query (`maxWidth`).
    /// Critical for servers like v1.uhdnow.com that ignore `maxWidth` and serve ~1 MB full-res JPEGs.
    public static func infer(from url: URL) -> ImageSizeTier {
        if let comp = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let raw = comp.queryItems?.first(where: { $0.name.lowercased() == "maxwidth" })?.value,
           let w = Int(raw) {
            if w <= 240 { return .avatar }
            if w <= 480 { return .poster }
            if w <= 720 { return .wideCard }
            return .backdrop
        }
        if url.path.lowercased().contains("/backdrop") {
            return .backdrop
        }
        return .poster
    }

    /// Deterministic safe filename for compressed thumbnail disk caching.
    public static func cacheFilename(for url: URL, tier: ImageSizeTier) -> String {
        // Stable FNV-1a 64-bit hash so filenames are short, collision-free, and consistent across launches
        var hash: UInt64 = 14695981039346656037
        for byte in url.absoluteString.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return "\(tier.rawValue)_\(String(hash, radix: 16)).jpg"
    }
}

// MARK: - Persistent Local Watch History (retains completed titles, matching Chinese video apps)

public struct WatchHistoryEntry: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: String { seriesId ?? itemId }
    public let itemId: String
    public let seriesId: String?
    public let title: String
    public let subtitle: String?
    public let imageItemId: String
    public let imageTag: String?
    public let positionSeconds: Double
    public let durationSeconds: Double
    public let watchedAt: Date

    public init(
        itemId: String,
        seriesId: String?,
        title: String,
        subtitle: String?,
        imageItemId: String,
        imageTag: String?,
        positionSeconds: Double,
        durationSeconds: Double,
        watchedAt: Date = Date()
    ) {
        self.itemId = itemId
        self.seriesId = seriesId
        self.title = title
        self.subtitle = subtitle
        self.imageItemId = imageItemId
        self.imageTag = imageTag
        self.positionSeconds = max(0, positionSeconds)
        self.durationSeconds = max(0, durationSeconds)
        self.watchedAt = watchedAt
    }

    public var progressFraction: Double {
        guard durationSeconds > 0 else { return 0 }
        return min(1.0, max(0.0, positionSeconds / durationSeconds))
    }

    public var isCompleted: Bool {
        progressFraction >= 0.92
    }
}

public enum WatchHistoryManager {
    public static let maxEntries = 40

    public static func record(_ entry: WatchHistoryEntry, into existing: [WatchHistoryEntry]) -> [WatchHistoryEntry] {
        var list = existing.filter { $0.id != entry.id }
        list.insert(entry, at: 0)
        if list.count > maxEntries {
            list.removeSubrange(maxEntries..<list.count)
        }
        return list
    }

    public static func remove(id: String, from existing: [WatchHistoryEntry]) -> [WatchHistoryEntry] {
        existing.filter { $0.id != id }
    }
}

// MARK: - Long-Series Episode Range Segmentation & Ordering

public struct EpisodeRangeSegment: Identifiable, Equatable, Sendable {
    public let id: Int
    public let startIndex: Int
    public let endIndex: Int // exclusive
    public let title: String
}

public enum EpisodeListOrganizer {
    /// Splits large episode arrays (> 24 episodes) into clean Chinese range tabs ("1-20", "21-40", ...).
    public static func segments(totalCount: Int, chunkSize: Int = 20) -> [EpisodeRangeSegment] {
        guard totalCount > 24, chunkSize > 0 else { return [] }
        var result: [EpisodeRangeSegment] = []
        var start = 0
        var idx = 0
        while start < totalCount {
            let end = min(totalCount, start + chunkSize)
            result.append(EpisodeRangeSegment(
                id: idx,
                startIndex: start,
                endIndex: end,
                title: "\(start + 1)-\(end)"
            ))
            start = end
            idx += 1
        }
        return result
    }

    /// Returns sliced (originalIndex, item) pairs for the selected segment and sort direction.
    public static func visibleEpisodes<T>(
        from episodes: [T],
        segmentIndex: Int,
        descending: Bool,
        chunkSize: Int = 20
    ) -> [(index: Int, item: T)] {
        let indexed = episodes.enumerated().map { (index: $0.offset, item: $0.element) }
        let ordered = descending ? Array(indexed.reversed()) : indexed
        let segs = segments(totalCount: ordered.count, chunkSize: chunkSize)
        guard !segs.isEmpty else { return ordered }
        let safeIdx = max(0, min(segs.count - 1, segmentIndex))
        let seg = segs[safeIdx]
        return Array(ordered[seg.startIndex..<seg.endIndex])
    }
}

// MARK: - Danmaku Platform Label & Area Presets

public enum DanmakuPlatformHelper {
    public static func platformBadge(for title: String, typeDescription: String? = nil) -> String? {
        let combined = "\(title) \(typeDescription ?? "")".lowercased()
        if combined.contains("bilibili") || combined.contains("b站") || combined.contains("哔哩") { return "B站" }
        if combined.contains("iqiyi") || combined.contains("爱奇艺") { return "爱奇艺" }
        if combined.contains("qq") || combined.contains("tencent") || combined.contains("腾讯") { return "腾讯" }
        if combined.contains("youku") || combined.contains("优酷") { return "优酷" }
        if combined.contains("mgtv") || combined.contains("芒果") { return "芒果" }
        if combined.contains("migu") || combined.contains("咪咕") { return "咪咕" }
        return nil
    }

    public static func areaPresetTitle(for ratio: Double) -> String {
        if ratio <= 0.30 { return "顶部 1/4" }
        if ratio <= 0.55 { return "半屏" }
        if ratio <= 0.80 { return "3/4 屏" }
        return "全屏（防挡字幕）"
    }
}
