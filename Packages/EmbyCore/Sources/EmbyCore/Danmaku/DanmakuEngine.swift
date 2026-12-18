import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum DanmakuMode: Int, Codable, Sendable {
    case scroll = 1
    case bottom = 4
    case top = 5
}

public struct DanmakuComment: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let time: Double
    public let mode: DanmakuMode
    public let colorRGB: UInt32
    public let text: String
    public var repeatCount: Int

    public init(
        id: String = UUID().uuidString,
        time: Double,
        mode: DanmakuMode,
        colorRGB: UInt32,
        text: String,
        repeatCount: Int = 1
    ) {
        self.id = id
        self.time = time
        self.mode = mode
        self.colorRGB = colorRGB
        self.text = text
        self.repeatCount = repeatCount
    }

    public var isColored: Bool {
        colorRGB != 0xFFFFFF && colorRGB != 0x000000
    }
}

public struct DanmakuStyle: Codable, Equatable, Sendable {
    public var enabled: Bool = true
    public var opacity: Double = 0.82
    public var areaRatio: Double = 0.50
    public var fontScale: Double = 1.0
    public var speedStep: Int = 3
    public var bold: Bool = true
    public var mergeDuplicates: Bool = true
    public var hideScroll: Bool = false
    public var hideTop: Bool = false
    public var hideBottom: Bool = false
    public var hideColor: Bool = false
    public var timeOffsetSeconds: Double = 0.0
    public var blockedWords: [String] = []

    public init() {}

    public func clamped() -> DanmakuStyle {
        var copy = self
        copy.opacity = min(1.0, max(0.1, copy.opacity.isFinite ? copy.opacity : 0.82))
        copy.areaRatio = min(1.0, max(0.25, copy.areaRatio.isFinite ? copy.areaRatio : 0.5))
        copy.fontScale = min(2.0, max(0.5, copy.fontScale.isFinite ? copy.fontScale : 1.0))
        copy.speedStep = min(5, max(1, copy.speedStep))
        return copy
    }

    /// Scroll duration across viewport width in seconds (speed 1 slowest -> 5 fastest).
    public var scrollDurationSeconds: Double {
        let table: [Double] = [11.5, 9.5, 7.8, 6.2, 4.8]
        return table[max(0, min(4, speedStep - 1))]
    }
}

/// Persisted manual match for a season: remembers which anime ID + episode offset to reuse automatically.
public struct DanmakuSeasonPick: Codable, Equatable, Sendable {
    public let animeId: Int
    public let animeTitle: String
    public let episodeOffset: Int

    public init(animeId: Int, animeTitle: String, episodeOffset: Int = 0) {
        self.animeId = animeId
        self.animeTitle = animeTitle
        self.episodeOffset = episodeOffset
    }
}

public struct DanmakuAnimeSearchResult: Codable, Identifiable, Sendable {
    public var id: Int { animeId }
    public let animeId: Int
    public let animeTitle: String
    public let typeDescription: String?
}

public struct DanmakuEpisodeOption: Codable, Identifiable, Sendable {
    public var id: Int { episodeId }
    public let episodeId: Int
    public let episodeTitle: String
}

/// Computes stable season keys, episode offsets for manual danmaku matches,
/// and multi-delimiter blocked keyword parsing (absorbing embymini/danmaku.rs).
public enum DanmakuSeasonMatcher {
    public static func seasonKey(seriesId: String?, seasonId: String?, itemId: String) -> String {
        if let seriesId, !seriesId.isEmpty {
            if let seasonId, !seasonId.isEmpty {
                return "series:\(seriesId):season:\(seasonId)"
            }
            return "series:\(seriesId)"
        }
        return "item:\(itemId)"
    }

    /// Given the Emby episode number (1-based) and the chosen 0-based index in the danmaku bangumi list,
    /// returns the offset to store so subsequent episodes resolve automatically.
    public static func computeOffset(embyEpisodeNumber: Int?, chosenDanmakuIndex: Int) -> Int {
        let ep = max(1, embyEpisodeNumber ?? 1)
        return chosenDanmakuIndex - (ep - 1)
    }

    /// Resolves the 0-based index in a danmaku episode array for a given Emby episode number and saved offset.
    public static func resolveEpisodeIndex(embyEpisodeNumber: Int?, offset: Int, totalEpisodes: Int) -> Int? {
        guard totalEpisodes > 0 else { return nil }
        let idx = (max(1, embyEpisodeNumber ?? 1) - 1) + offset
        guard idx >= 0 && idx < totalEpisodes else { return nil }
        return idx
    }

    /// Splits user-entered blocked words separated by newlines, English commas, or Chinese commas.
    public static func parseBlockedWords(_ raw: String) -> [String] {
        let separators = CharacterSet(charactersIn: "\n\r,，;；")
        return raw
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

/// Pure-Swift `/api/v2` (DanDanPlay compatible) parser, duplicate merger, filter, and lane allocator.
public enum DanmakuProcessor {
    /// Parses DanDanPlay `/api/v2/comment/{episodeId}` `p` attribute: `"time,mode,color,userId"`.
    public static func parseAPIComments(from jsonData: Data) -> [DanmakuComment] {
        struct Payload: Decodable {
            struct RawComment: Decodable {
                let cid: Int64?
                let p: String
                let m: String
            }
            let comments: [RawComment]
        }

        guard let payload = try? JSONDecoder().decode(Payload.self, from: jsonData) else {
            return []
        }

        var result: [DanmakuComment] = []
        result.reserveCapacity(payload.comments.count)

        for raw in payload.comments {
            let parts = raw.p.split(separator: ",")
            guard parts.count >= 3,
                  let time = Double(parts[0]),
                  let rawMode = Int(parts[1]),
                  let color = UInt32(parts[2]) else {
                continue
            }
            let mode = DanmakuMode(rawValue: rawMode) ?? .scroll
            let text = raw.m.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let id = raw.cid.map(String.init) ?? "\(time)-\(result.count)"
            result.append(DanmakuComment(id: id, time: time, mode: mode, colorRGB: color, text: text))
        }
        return result.sorted { $0.time < $1.time }
    }

    /// Filters comments by style toggles & blocked keywords, and merges nearby identical comments.
    public static func prepare(
        comments: [DanmakuComment],
        style: DanmakuStyle,
        mergeWindowSeconds: Double = 3.0
    ) -> [DanmakuComment] {
        let clamped = style.clamped()
        let blocked = clamped.blockedWords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }

        var filtered: [DanmakuComment] = []
        filtered.reserveCapacity(comments.count)

        for item in comments {
            if clamped.hideScroll && item.mode == .scroll { continue }
            if clamped.hideTop && item.mode == .top { continue }
            if clamped.hideBottom && item.mode == .bottom { continue }
            if clamped.hideColor && item.isColored { continue }
            if !blocked.isEmpty {
                let lower = item.text.lowercased()
                if blocked.contains(where: { lower.contains($0) }) { continue }
            }
            filtered.append(item)
        }

        guard clamped.mergeDuplicates else { return filtered }

        var merged: [DanmakuComment] = []
        var lastIndexByKey: [String: Int] = [:]

        for item in filtered {
            let key = "\(item.mode.rawValue)|\(item.text.lowercased())"
            if let existingIdx = lastIndexByKey[key],
               item.time - merged[existingIdx].time <= mergeWindowSeconds {
                merged[existingIdx].repeatCount += 1
            } else {
                lastIndexByKey[key] = merged.count
                merged.append(item)
            }
        }
        return merged
    }
}

/// Deterministic lane allocator used by the 120Hz ProMotion renderer to prevent overlapping danmaku.
public struct DanmakuActiveItem: Identifiable, Sendable {
    public let id: String
    public let comment: DanmakuComment
    public let lane: Int
    public let startTime: Double
    public let duration: Double
    public let estimatedWidth: Double

    public var displayText: String {
        comment.repeatCount > 1 ? "\(comment.text) ×\(comment.repeatCount)" : comment.text
    }
}

public struct DanmakuLaneScheduler: Sendable {
    public let laneCount: Int
    public let viewportWidth: Double
    private var laneFreeTime: [Double]

    public init(laneCount: Int, viewportWidth: Double) {
        self.laneCount = max(1, laneCount)
        self.viewportWidth = max(320, viewportWidth)
        self.laneFreeTime = Array(repeating: -1000, count: max(1, laneCount))
    }

    public mutating func assignLane(for comment: DanmakuComment, at time: Double, duration: Double, charWidth: Double = 18.0) -> DanmakuActiveItem? {
        let width = Double(comment.text.count) * charWidth + 24.0
        for lane in 0..<laneCount {
            if time >= laneFreeTime[lane] {
                if comment.mode == .scroll {
                    // Lane becomes free once the tail enters the screen with small gap.
                    let speed = (viewportWidth + width) / max(0.5, duration)
                    let enterTime = (width + 28.0) / speed
                    laneFreeTime[lane] = time + enterTime
                } else {
                    laneFreeTime[lane] = time + 4.0
                }
                return DanmakuActiveItem(
                    id: comment.id,
                    comment: comment,
                    lane: lane,
                    startTime: time,
                    duration: comment.mode == .scroll ? duration : 4.0,
                    estimatedWidth: width
                )
            }
        }
        return nil
    }
}

/// Network client & 24h file cache for `/api/v2` danmaku endpoints.
public actor DanmakuService {
    private let cacheDirectory: URL
    private let transport: HTTPTransport
    private let freshTTL: TimeInterval
    private let evictTTL: TimeInterval = 7 * 24 * 3600

    public init(
        cacheDirectory: URL,
        transport: HTTPTransport = URLSessionHTTPTransport(),
        freshTTL: TimeInterval = 24 * 3600
    ) {
        self.cacheDirectory = cacheDirectory
        self.transport = transport
        self.freshTTL = freshTTL
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    public func searchAnime(apiBase: String, keyword: String) async throws -> [DanmakuAnimeSearchResult] {
        guard let url = buildURL(apiBase: apiBase, path: "/search/anime", query: [("keyword", keyword)]) else {
            return []
        }
        let (data, _) = try await transport.send(URLRequest(url: url))
        struct Resp: Decodable { let animes: [DanmakuAnimeSearchResult]? }
        return (try? JSONDecoder().decode(Resp.self, from: data).animes) ?? []
    }

    public func fetchEpisodes(apiBase: String, animeId: Int) async throws -> [DanmakuEpisodeOption] {
        guard let url = buildURL(apiBase: apiBase, path: "/bangumi/\(animeId)") else { return [] }
        let (data, _) = try await transport.send(URLRequest(url: url))
        struct Resp: Decodable {
            struct Bangumi: Decodable { let episodes: [DanmakuEpisodeOption]? }
            let bangumi: Bangumi?
        }
        return (try? JSONDecoder().decode(Resp.self, from: data).bangumi?.episodes) ?? []
    }

    public func fetchComments(apiBase: String, episodeId: Int) async throws -> [DanmakuComment] {
        let cacheFile = cacheDirectory.appendingPathComponent("ep_\(episodeId).json")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: cacheFile.path),
           let modDate = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(modDate) < freshTTL,
           let cached = try? Data(contentsOf: cacheFile) {
            return DanmakuProcessor.parseAPIComments(from: cached)
        }

        guard let url = buildURL(apiBase: apiBase, path: "/comment/\(episodeId)", query: [("withRelated", "true"), ("chConvert", "1")]) else {
            return []
        }

        do {
            let (data, http) = try await transport.send(URLRequest(url: url))
            if (200...299).contains(http.statusCode) {
                try? data.write(to: cacheFile, options: .atomic)
                pruneStaleCache()
                return DanmakuProcessor.parseAPIComments(from: data)
            }
        } catch {
            // Fall back to stale cache if API is temporarily unreachable
            if let stale = try? Data(contentsOf: cacheFile) {
                return DanmakuProcessor.parseAPIComments(from: stale)
            }
            throw error
        }

        if let stale = try? Data(contentsOf: cacheFile) {
            return DanmakuProcessor.parseAPIComments(from: stale)
        }
        return []
    }

    public func cacheBytes() -> UInt64 {
        guard let files = try? FileManager.default.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        return files.reduce(0) { sum, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return sum + UInt64(size)
        }
    }

    public func clearCache() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil) else {
            return
        }
        for file in files {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func pruneStaleCache() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return
        }
        let now = Date()
        for file in files {
            if let mod = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               now.timeIntervalSince(mod) > evictTTL {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private func buildURL(apiBase: String, path: String, query: [(String, String)] = []) -> URL? {
        let base = apiBase.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !base.isEmpty else { return nil }
        let normalizedBase = base.hasSuffix("/api/v2") ? base : "\(base)/api/v2"
        guard var comp = URLComponents(string: normalizedBase + path) else { return nil }
        if !query.isEmpty {
            comp.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        }
        return comp.url
    }
}
