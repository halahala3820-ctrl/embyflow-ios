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

public struct DanmakuMatchCandidate: Codable, Identifiable, Sendable {
    public var id: Int { episodeId }
    public let episodeId: Int
    public let animeId: Int
    public let animeTitle: String
    public let episodeTitle: String?
    public let typeDescription: String?
}

/// Per-series custom skip intro / outro timer (in seconds), matching Chinese video apps.
public struct SeriesSkipConfig: Codable, Equatable, Sendable {
    public var introSeconds: Double
    public var outroSeconds: Double

    public init(introSeconds: Double = 0, outroSeconds: Double = 0) {
        self.introSeconds = max(0, introSeconds)
        self.outroSeconds = max(0, outroSeconds)
    }

    public var isActive: Bool {
        introSeconds > 0 || outroSeconds > 0
    }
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

    /// Strips noisy edition/quality/year suffixes from Emby titles before auto-matching DanDanPlay.
    /// Example: "星际穿越 (4K HDR 收藏版)" -> "星际穿越"
    public static func cleanTitleForSearch(_ raw: String) -> String {
        var title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Drop bracketed metadata such as "(2024)", "（4K HDR）", "[1080P]", "【收藏版】"
        let patterns = [
            "\\([^)]*\\)", "（[^）]*）", "\\[[^\\]]*\\]", "【[^】]*】",
            "(?i)\\b(2160p|1080p|720p|4k|uhd|hdr10|hdr|dovi|dolby\\s*vision|remux|bluray|web-dl)\\b",
            "(收藏版|典藏版|未删减版|导演剪辑版|加长版|高码版|洗版|国粤双语|中英双字)"
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(title.startIndex..., in: title)
                title = regex.stringByReplacingMatches(in: title, range: range, withTemplate: "")
            }
        }
        let cleaned = title
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-·.:：")))
        return cleaned.isEmpty ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : cleaned
    }

    /// Builds a clean synthetic filename for `POST /api/v2/match` (e.g. "狂飙 S01E01.mkv" or "星际穿越 (2014).mkv").
    public static func buildMatchFileName(
        title: String,
        year: Int?,
        seasonNumber: Int?,
        episodeNumber: Int?,
        isEpisode: Bool
    ) -> String {
        let clean = cleanTitleForSearch(title)
        if isEpisode {
            let s = max(1, seasonNumber ?? 1)
            let e = max(1, episodeNumber ?? 1)
            return String(format: "%@ S%02dE%02d.mkv", clean, s, e)
        }
        if let year, year > 1900 {
            return "\(clean) \(year).mkv"
        }
        return "\(clean).mkv"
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

    /// Parses standard Bilibili XML danmaku (`<d p="time,mode,fontSize,colorRGB,...">text</d>`).
    public static func parseBilibiliXML(from data: Data) -> [DanmakuComment] {
        guard let xml = String(data: data, encoding: .utf8), !xml.isEmpty else { return [] }
        guard let regex = try? NSRegularExpression(pattern: "<d\\s+p=\"([^\"]+)\">([^<]*)</d>", options: []) else {
            return []
        }
        let nsXML = xml as NSString
        let matches = regex.matches(in: xml, range: NSRange(location: 0, length: nsXML.length))
        var result: [DanmakuComment] = []
        result.reserveCapacity(matches.count)

        for (idx, match) in matches.enumerated() {
            guard match.numberOfRanges >= 3 else { continue }
            let pAttr = nsXML.substring(with: match.range(at: 1))
            let rawText = nsXML.substring(with: match.range(at: 2))
            let parts = pAttr.split(separator: ",")
            guard parts.count >= 4,
                  let time = Double(parts[0]),
                  let rawMode = Int(parts[1]),
                  let color = UInt32(parts[3]) else { continue }

            let text = unescapeXML(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let mode = DanmakuMode(rawValue: rawMode) ?? .scroll
            let cid = parts.count >= 8 ? String(parts[7]) : "\(Int(time * 100))-\(idx)"
            result.append(DanmakuComment(id: cid, time: time, mode: mode, colorRGB: color, text: text))
        }
        return result.sorted { $0.time < $1.time }
    }

    private static func unescapeXML(_ s: String) -> String {
        guard s.contains("&") else { return s }
        return s
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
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

/// Pre-allocated, jitter-free timeline layout with O(log N) binary-search window lookup.
/// Allocates stable lanes ONCE per style/viewport change so flying comments never jump vertically,
/// and handles 10,000+ comments at 120Hz with minimal CPU.
public struct DanmakuTimelineLayout: Sendable {
    public let items: [DanmakuActiveItem]
    public let maxDuration: Double

    public init(comments: [DanmakuComment], style: DanmakuStyle, viewportWidth: Double, viewportHeight: Double) {
        let clamped = style.clamped()
        let prepared = DanmakuProcessor.prepare(comments: comments, style: clamped)
        let duration = clamped.scrollDurationSeconds
        self.maxDuration = max(duration, 4.0)

        guard !prepared.isEmpty else {
            self.items = []
            return
        }

        let width = max(320.0, viewportWidth)
        let height = max(240.0, viewportHeight)
        let fontSize = 18.0 * clamped.fontScale
        let laneHeight = fontSize * 1.45
        let usableHeight = max(laneHeight, height * clamped.areaRatio - 44.0)
        let laneCount = max(1, Int(usableHeight / laneHeight))

        var scrollScheduler = DanmakuLaneScheduler(laneCount: laneCount, viewportWidth: width)
        var topScheduler = DanmakuLaneScheduler(laneCount: max(1, laneCount / 2), viewportWidth: width)
        var bottomScheduler = DanmakuLaneScheduler(laneCount: max(1, laneCount / 2), viewportWidth: width)

        var layout: [DanmakuActiveItem] = []
        layout.reserveCapacity(prepared.count)

        for comment in prepared {
            let assigned: DanmakuActiveItem?
            switch comment.mode {
            case .scroll:
                assigned = scrollScheduler.assignLane(for: comment, at: comment.time, duration: duration, charWidth: fontSize * 0.92)
            case .top:
                assigned = topScheduler.assignLane(for: comment, at: comment.time, duration: 4.0, charWidth: fontSize * 0.92)
            case .bottom:
                assigned = bottomScheduler.assignLane(for: comment, at: comment.time, duration: 4.0, charWidth: fontSize * 0.92)
            }
            if let assigned {
                layout.append(assigned)
            }
        }
        self.items = layout
    }

    /// Returns all currently visible active items at `shiftedTime` using O(log N) binary search.
    public func visibleItems(at shiftedTime: Double) -> [DanmakuActiveItem] {
        guard !items.isEmpty else { return [] }
        let windowStart = shiftedTime - maxDuration
        let windowEnd = shiftedTime + 0.1

        var lo = 0
        var hi = items.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if items[mid].startTime < windowStart {
                lo = mid + 1
            } else {
                hi = mid
            }
        }

        var visible: [DanmakuActiveItem] = []
        var idx = lo
        while idx < items.count {
            let active = items[idx]
            if active.startTime > windowEnd { break }
            idx += 1
            let elapsed = shiftedTime - active.startTime
            if elapsed >= 0 && elapsed <= active.duration {
                visible.append(active)
            }
        }
        return visible
    }
}

/// Network client & 24h file cache supporting BOTH:
/// 1. Any DanDanPlay `/api/v2` compatible aggregator (such as `danmu_api` multi-platform iQIYI+Tencent+Youku+Bilibili).
/// 2. Built-in China-direct Bilibili fallback (`builtin://bilibili`).
public actor DanmakuService {
    /// Safe open default source when no custom `/api/v2` aggregator URL is injected or configured.
    public static let defaultPublicAPIBase = "builtin://bilibili"
    /// Built-in direct Bilibili fallback preset.
    public static let builtinBilibiliSource = "builtin://bilibili"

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

    private func isBuiltinSource(_ apiBase: String) -> Bool {
        apiBase.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == Self.builtinBilibiliSource
    }

    /// One-shot `/api/v2/match` automatic episode matcher (works accurately for both Movies and Series episodes).
    public func autoMatch(
        apiBase: String,
        fileName: String,
        durationSeconds: Double
    ) async throws -> [DanmakuMatchCandidate] {
        guard !isBuiltinSource(apiBase),
              let url = buildURL(apiBase: apiBase, path: "/match") else {
            return []
        }
        let payload: [String: Any] = [
            "fileName": fileName,
            "fileHash": "00000000000000000000000000000000",
            "fileSize": 0,
            "videoDuration": max(0, Int(durationSeconds.rounded())),
            "matchMode": "fileNameOnly"
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, http) = try await transport.send(req)
        guard (200...299).contains(http.statusCode) else { return [] }
        struct MatchResp: Decodable {
            let isMatched: Bool?
            let matches: [DanmakuMatchCandidate]?
        }
        let decoded = try? JSONDecoder().decode(MatchResp.self, from: data)
        let raw = decoded?.matches ?? []
        return raw.sorted { Self.sourcePriority(for: $0.animeTitle) > Self.sourcePriority(for: $1.animeTitle) }
    }

    private static func sourcePriority(for title: String) -> Int {
        let lower = title.lowercased()
        if lower.contains("bilibili") || lower.contains("bili") { return 50 }
        if lower.contains("tencent") || lower.contains("qq") { return 45 }
        if lower.contains("iqiyi") || lower.contains("qiyi") { return 45 }
        if lower.contains("youku") { return 40 }
        if lower.contains("mango") || lower.contains("mgtv") { return 35 }
        if lower.contains("migu") { return 10 }
        return 25
    }

    private func bilibiliRequest(url: URL) -> URLRequest {
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
        req.setValue("buvid3=embyflow-ios-guest-0001infoc", forHTTPHeaderField: "Cookie")
        return req
    }

    public func searchAnime(apiBase: String, keyword: String) async throws -> [DanmakuAnimeSearchResult] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        if isBuiltinSource(apiBase) {
            return await searchBilibiliPGC(keyword: trimmed)
        }

        guard let url = buildURL(apiBase: apiBase, path: "/search/anime", query: [("keyword", trimmed)]) else {
            return []
        }
        let (data, _) = try await transport.send(URLRequest(url: url))
        struct Resp: Decodable { let animes: [DanmakuAnimeSearchResult]? }
        let raw = (try? JSONDecoder().decode(Resp.self, from: data).animes) ?? []
        return raw.sorted { Self.sourcePriority(for: $0.animeTitle) > Self.sourcePriority(for: $1.animeTitle) }
    }

    public func fetchEpisodes(apiBase: String, animeId: Int) async throws -> [DanmakuEpisodeOption] {
        if isBuiltinSource(apiBase) {
            return try await fetchBilibiliSeasonEpisodes(seasonId: animeId)
        }

        guard let url = buildURL(apiBase: apiBase, path: "/bangumi/\(animeId)") else { return [] }
        let (data, _) = try await transport.send(URLRequest(url: url))
        struct Resp: Decodable {
            struct Bangumi: Decodable { let episodes: [DanmakuEpisodeOption]? }
            let bangumi: Bangumi?
        }
        return (try? JSONDecoder().decode(Resp.self, from: data).bangumi?.episodes) ?? []
    }

    public func fetchComments(apiBase: String, episodeId: Int) async throws -> [DanmakuComment] {
        let builtin = isBuiltinSource(apiBase)
        let cacheExt = builtin ? "xml" : "json"
        let cacheFile = cacheDirectory.appendingPathComponent("ep_\(episodeId).\(cacheExt)")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: cacheFile.path),
           let modDate = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(modDate) < freshTTL,
           let cached = try? Data(contentsOf: cacheFile) {
            return builtin ? DanmakuProcessor.parseBilibiliXML(from: cached) : DanmakuProcessor.parseAPIComments(from: cached)
        }

        let req: URLRequest
        if builtin {
            guard let url = URL(string: "https://comment.bilibili.com/\(episodeId).xml") else { return [] }
            req = bilibiliRequest(url: url)
        } else {
            guard let url = buildURL(apiBase: apiBase, path: "/comment/\(episodeId)", query: [("withRelated", "true"), ("chConvert", "1")]) else {
                return []
            }
            req = URLRequest(url: url)
        }

        do {
            let (data, http) = try await transport.send(req)
            if (200...299).contains(http.statusCode) {
                try? data.write(to: cacheFile, options: .atomic)
                pruneStaleCache()
                return builtin ? DanmakuProcessor.parseBilibiliXML(from: data) : DanmakuProcessor.parseAPIComments(from: data)
            }
        } catch {
            // Fall back to stale cache if API is temporarily unreachable
            if let stale = try? Data(contentsOf: cacheFile) {
                return builtin ? DanmakuProcessor.parseBilibiliXML(from: stale) : DanmakuProcessor.parseAPIComments(from: stale)
            }
            throw error
        }

        if let stale = try? Data(contentsOf: cacheFile) {
            return builtin ? DanmakuProcessor.parseBilibiliXML(from: stale) : DanmakuProcessor.parseAPIComments(from: stale)
        }
        return []
    }

    // MARK: - Built-in Bilibili PGC / Movie / Drama / Anime Auto-Matcher

    private func searchBilibiliPGC(keyword: String) async -> [DanmakuAnimeSearchResult] {
        struct BiliSearchResp: Decodable {
            struct DataBox: Decodable {
                struct Entry: Decodable {
                    let season_id: Int?
                    let title: String?
                    let media_type: Int?
                    let season_type_name: String?
                    let eps: [EpStub]?
                }
                struct EpStub: Decodable { let id: Int? }
                let result: [Entry]?
            }
            let data: DataBox?
        }

        var collected: [(score: Int, result: DanmakuAnimeSearchResult)] = []
        var seenSeasonIds = Set<Int>()
        let normQ = SearchQueryNormalizer.normalize(keyword)

        for searchType in ["media_ft", "media_bangumi"] {
            var comp = URLComponents(string: "https://api.bilibili.com/x/web-interface/search/type")
            comp?.queryItems = [
                URLQueryItem(name: "search_type", value: searchType),
                URLQueryItem(name: "keyword", value: keyword)
            ]
            guard let url = comp?.url,
                  let (data, http) = try? await transport.send(bilibiliRequest(url: url)),
                  (200...299).contains(http.statusCode),
                  let parsed = try? JSONDecoder().decode(BiliSearchResp.self, from: data),
                  let entries = parsed.data?.result else {
                continue
            }

            for entry in entries {
                guard let seasonId = entry.season_id, seasonId > 0, seenSeasonIds.insert(seasonId).inserted else { continue }
                let cleanTitle = Self.stripHTMLTags(entry.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanTitle.isEmpty else { continue }
                let normTitle = SearchQueryNormalizer.normalize(cleanTitle)
                // Strict title similarity gate: prevents false positives like "狂飙" -> "弹速狂飙" or "三体" -> "体内怪物"
                let isExact = normTitle == normQ
                let isPrefix = normTitle.hasPrefix(normQ) && normTitle.count <= normQ.count + 6
                let isContained = normQ.count >= 3 && normTitle.contains(normQ)
                guard isExact || isPrefix || isContained else { continue }

                var score = isExact ? 1000 : (isPrefix ? 820 : 640)
                // Strongly prefer entries that already have released episodes
                if (entry.eps?.count ?? 0) > 0 { score += 250 }
                let item = DanmakuAnimeSearchResult(
                    animeId: seasonId,
                    animeTitle: cleanTitle,
                    typeDescription: entry.season_type_name ?? (searchType == "media_bangumi" ? "番剧" : "影视")
                )
                collected.append((score, item))
            }
        }

        return collected.sorted { $0.score > $1.score }.map(\.result)
    }

    private func fetchBilibiliSeasonEpisodes(seasonId: Int) async throws -> [DanmakuEpisodeOption] {
        struct SeasonResp: Decodable {
            struct ResultBox: Decodable {
                struct Ep: Decodable {
                    let cid: Int?
                    let title: String?
                    let long_title: String?
                    let badge: String?
                }
                let episodes: [Ep]?
            }
            let result: ResultBox?
        }

        guard let url = URL(string: "https://api.bilibili.com/pgc/view/web/season?season_id=\(seasonId)") else {
            return []
        }
        let (data, _) = try await transport.send(bilibiliRequest(url: url))
        guard let parsed = try? JSONDecoder().decode(SeasonResp.self, from: data),
              let eps = parsed.result?.episodes else {
            return []
        }
        return eps.compactMap { ep in
            guard let cid = ep.cid, cid > 0 else { return nil }
            let main = [ep.title, ep.long_title]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            return DanmakuEpisodeOption(episodeId: cid, episodeTitle: main.isEmpty ? "正片" : main)
        }
    }

    private static func stripHTMLTags(_ raw: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "<[^>]+>") else { return raw }
        let range = NSRange(raw.startIndex..., in: raw)
        return regex.stringByReplacingMatches(in: raw, range: range, withTemplate: "")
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

    public nonisolated static func buildEndpointURL(apiBase: String, path: String, query: [(String, String)] = []) -> URL? {
        let base = apiBase.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !base.isEmpty else { return nil }
        let normalizedBase = base.hasSuffix("/api/v2") ? base : "\(base)/api/v2"
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        let full = normalizedBase + normalizedPath
        if query.isEmpty {
            return URL(string: full)
        }
        var comp = URLComponents()
        comp.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let encodedQuery = comp.percentEncodedQuery else { return URL(string: full) }
        let sep = full.contains("?") ? "&" : "?"
        return URL(string: "\(full)\(sep)\(encodedQuery)")
    }

    private func buildURL(apiBase: String, path: String, query: [(String, String)] = []) -> URL? {
        Self.buildEndpointURL(apiBase: apiBase, path: path, query: query)
    }
}
