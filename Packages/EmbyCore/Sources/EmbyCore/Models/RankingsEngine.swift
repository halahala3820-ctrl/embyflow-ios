import Foundation

/// Top-level media categories supported by the Chinese streaming-style 排行榜.
public enum RankingCategory: String, CaseIterable, Identifiable, Hashable, Codable, Sendable {
    case all
    case movies
    case series
    case variety
    case anime
    case documentary

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "总榜"
        case .movies: return "电影"
        case .series: return "电视剧"
        case .variety: return "综艺"
        case .anime: return "动漫"
        case .documentary: return "纪录片"
        }
    }

    public var systemImage: String {
        switch self {
        case .all: return "flame.fill"
        case .movies: return "film"
        case .series: return "tv"
        case .variety: return "sparkles.tv"
        case .anime: return "wand.and.stars"
        case .documentary: return "globe.asia.australia"
        }
    }

    public var subtitle: String {
        switch self {
        case .all: return "全站院线大片、热播剧集与高能综艺综合热度"
        case .movies: return "院线热映、口碑佳片与 4K 视听大片"
        case .series: return "国产热剧、欧美大剧与日韩精选剧集"
        case .variety: return "热门真人秀、脱口秀与高能综艺节目"
        case .anime: return "新番追更、国漫精品与剧场版动画"
        case .documentary: return "豆瓣高分纪录片、人文自然与探索专题"
        }
    }

    /// Expected Emby `IncludeItemTypes` fallback when a server does not expose dedicated category folders.
    public var fallbackItemTypes: String {
        switch self {
        case .movies: return "Movie"
        case .series, .variety: return "Series"
        case .all, .anime, .documentary: return "Movie,Series"
        }
    }

    /// Genre keywords used when filtering generic servers without dedicated Chinese libraries.
    public var genreKeywords: [String] {
        switch self {
        case .variety:
            return ["综艺", "真人秀", "脱口秀", "访谈", "选秀", "reality", "talk", "game show", "variety"]
        case .anime:
            return ["动画", "动漫", "番剧", "anime", "animation"]
        case .documentary:
            return ["纪录", "记录", "documentary"]
        default:
            return []
        }
    }

    /// Dynamically matches real Emby `Views` folders for this ranking category without hardcoding IDs.
    public func matchingLibraries(from views: [MediaItem]) -> [MediaItem] {
        let nonConcertViews = views.filter { !Self.isExcludedLibrary($0) }

        switch self {
        case .all:
            // Prioritize flagship movie, series, variety, anime, documentary folders
            let ordered = nonConcertViews.filter { view in
                let hay = Self.libraryHaystack(view)
                return !hay.contains("儿童") && !hay.contains("少儿") && !hay.contains("短剧")
            }
            return ordered.isEmpty ? nonConcertViews : ordered

        case .movies:
            let named = nonConcertViews.filter { view in
                let hay = Self.libraryHaystack(view)
                if hay.contains("动画") || hay.contains("动漫") || hay.contains("纪录") || hay.contains("记录") || hay.contains("综艺") {
                    return false
                }
                return hay.contains("电影") || hay.contains("movie") || hay.contains("film")
                    || (view.collectionType?.lowercased() == "movies")
            }
            return named

        case .series:
            let dedicated = nonConcertViews.filter { view in
                let hay = Self.libraryHaystack(view)
                if hay.contains("动画") || hay.contains("动漫") || hay.contains("番剧")
                    || hay.contains("纪录") || hay.contains("记录")
                    || hay.contains("综艺") || hay.contains("儿童") || hay.contains("少儿")
                    || hay.contains("电影") || hay.contains("全库") || hay.contains("追新") {
                    return false
                }
                return hay.contains("剧集") || hay.contains("国产剧") || hay.contains("欧美剧")
                    || hay.contains("亚洲剧") || hay.contains("韩剧") || hay.contains("日剧")
                    || hay.contains("美剧") || hay.contains("tv") || hay.contains("series")
                    || (view.collectionType?.lowercased() == "tvshows")
            }
            if !dedicated.isEmpty { return dedicated }
            return nonConcertViews.filter { view in
                let hay = Self.libraryHaystack(view)
                return hay.contains("追新") && !hay.contains("动漫") && !hay.contains("动画")
            }

        case .variety:
            return nonConcertViews.filter { view in
                let hay = Self.libraryHaystack(view)
                return hay.contains("综艺") || hay.contains("真人秀") || hay.contains("晚会")
                    || hay.contains("variety") || hay.contains("talk")
            }

        case .anime:
            return nonConcertViews.filter { view in
                let hay = Self.libraryHaystack(view)
                return hay.contains("动漫") || hay.contains("动画") || hay.contains("番剧")
                    || hay.contains("国漫") || hay.contains("日漫") || hay.contains("anime")
            }

        case .documentary:
            return nonConcertViews.filter { view in
                let hay = Self.libraryHaystack(view)
                return hay.contains("纪录") || hay.contains("记录") || hay.contains("documentary")
            }
        }
    }

    private static func libraryHaystack(_ view: MediaItem) -> String {
        "\(view.name) \(view.localizedLibraryName)".lowercased()
    }

    private static func isExcludedLibrary(_ view: MediaItem) -> Bool {
        let hay = libraryHaystack(view)
        let excludedKeywords = ["演唱会", "音乐会", "concert", "music", "mv", "歌友会", "有声", "听书", "播客", "podcast"]
        return excludedKeywords.contains(where: { hay.contains($0) })
    }
}

/// Ranking sub-board mode (matching iQIYI / Tencent Video / Douban chart modes).
public enum RankingBoardType: String, CaseIterable, Identifiable, Hashable, Codable, Sendable {
    case hot
    case topRated
    case trendingNew

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .hot: return "热播榜"
        case .topRated: return "高分榜"
        case .trendingNew: return "飙升新片"
        }
    }

    public var shortDescription: String {
        switch self {
        case .hot: return "热度综合排行"
        case .topRated: return "口碑评分精选"
        case .trendingNew: return "最新上线飙升"
        }
    }
}

/// One ranked entry rendered in the 排行榜 UI.
public struct RankedMediaEntry: Identifiable, Hashable, Codable, Sendable {
    public var id: String { item.id }
    public let rank: Int
    public let item: MediaItem
    public let heatScore: Int
    public let trendBadge: String?
    public let reasonTag: String

    public init(rank: Int, item: MediaItem, heatScore: Int, trendBadge: String?, reasonTag: String) {
        self.rank = rank
        self.item = item
        self.heatScore = heatScore
        self.trendBadge = trendBadge
        self.reasonTag = reasonTag
    }

    /// Formatted Chinese heat text, e.g. "9860"
    public var heatLabel: String {
        "\(heatScore)"
    }
}

/// Candidate item tagged with its freshness index from server `DateCreated` / `PremiereDate` streams.
public struct RankingCandidate: Sendable {
    public let item: MediaItem
    /// 0 = newest / top arrival in server stream; nil if not from a freshness pool.
    public let freshnessOrder: Int?

    public init(item: MediaItem, freshnessOrder: Int? = nil) {
        self.item = item
        self.freshnessOrder = freshnessOrder
    }
}

/// Deterministic Chinese streaming-app heat & chart ranking calculator.
/// Eliminates obscure 10.0-rated concerts/music lives, deduplicates multi-library copies,
/// and computes realistic Chinese heat indices (e.g. 9860 热度) for 热播榜 / 高分榜 / 飙升新片.
public enum RankingsCalculator {
    /// Detects concert / symphony / live music items that pollute Movie/All rating charts on Emby servers.
    public static func isConcertOrMusicLive(_ item: MediaItem) -> Bool {
        let titleHay = "\(item.name) \(item.originalTitle ?? "")".lowercased()
        let concertTokens = [
            "演唱会", "音乐会", "巡回演唱", "首巡", "巡演", "歌友会", "跨年演唱",
            "维也纳新年", "交响乐团", "爱乐乐团", "现场音乐", "不插电",
            "奇妙游", "春节联欢晚会", "跨年晚会", "中秋晚会", "元宵晚会",
            "live tour", "world tour", "concert", "symphony", "philharmonic", "unplugged"
        ]
        if concertTokens.contains(where: { titleHay.contains($0) }) {
            return true
        }
        if item.type.lowercased() == "musicvideo" {
            return true
        }
        let genres = (item.genres ?? []).map { $0.lowercased() }
        if genres.contains("音乐") || genres.contains("music") {
            let liveHints = ["live", "tour", "现场", "演唱", "音乐节", "festival", "巡演", "专场"]
            if liveHints.contains(where: { titleHay.contains($0) }) {
                return true
            }
        }
        return false
    }

    /// Effective community rating that guards against 1-vote obscure 10.0 TMDB entries.
    public static func effectiveRating(for item: MediaItem, nowYear: Int) -> Double {
        guard let raw = item.communityRating, raw > 0 else { return 0 }
        // Real mainstream films/shows rarely sit at a flat 10.0; on Emby/TMDB 10.0 is almost always 1 obscure vote.
        if raw >= 9.95 {
            let hasRichOverview = (item.overview?.count ?? 0) >= 40
            let isRecent = (item.productionYear ?? 0) >= nowYear - 1
            return (hasRichOverview && isRecent) ? 8.5 : 8.1
        }
        return min(9.8, raw)
    }

    /// Computes a composite hotness raw score (roughly 35...110) before mapping into 6500...9980 热度.
    public static func rawHotnessScore(
        for candidate: RankingCandidate,
        board: RankingBoardType,
        nowYear: Int
    ) -> Double {
        let item = candidate.item
        let year = item.productionYear ?? (nowYear - 3)
        let effRating = effectiveRating(for: item, nowYear: nowYear)

        // 1. Recency score
        let recencyScore: Double
        if year >= nowYear {
            recencyScore = 34.0
        } else if year == nowYear - 1 {
            recencyScore = 29.0
        } else if year == nowYear - 2 {
            recencyScore = 21.0
        } else if year >= nowYear - 4 {
            recencyScore = 14.0
        } else if year >= nowYear - 9 {
            recencyScore = 8.0
        } else {
            recencyScore = 4.5
        }

        // 2. Rating quality score (unrated fresh Chinese shows/variety receive a realistic neutral baseline)
        let ratingScore: Double
        if effRating > 0 {
            ratingScore = effRating * 4.8
        } else {
            ratingScore = (year >= nowYear - 1) ? 31.0 : 22.0
        }

        // 3. Server arrival / freshness boost (when item appears near top of DateCreated / PremiereDate)
        let freshnessBoost: Double
        if let order = candidate.freshnessOrder {
            freshnessBoost = max(0, 14.0 - Double(order) * 0.35)
        } else {
            freshnessBoost = 0
        }

        // 4. Visual / technical richness (4K, Dolby Vision, artwork, synopsis, ongoing episodes)
        var qualityBonus = 0.0
        if item.posterQualityBadge == "杜比" {
            qualityBonus += 7.0
        } else if item.isLikely4K {
            qualityBonus += 5.5
        }
        if item.imageTags?["Primary"] != nil {
            qualityBonus += 2.5
        }
        if let backdrops = item.backdropImageTags, !backdrops.isEmpty {
            qualityBonus += 2.0
        }
        if (item.overview?.trimmingCharacters(in: .whitespacesAndNewlines).count ?? 0) >= 24 {
            qualityBonus += 2.5
        }
        if (item.genres?.count ?? 0) >= 2 {
            qualityBonus += 1.5
        }
        if (item.userData?.unplayedItemCount ?? 0) > 0 {
            qualityBonus += 2.0
        }

        switch board {
        case .hot:
            return recencyScore + ratingScore + freshnessBoost + qualityBonus
        case .topRated:
            // Rating strictly leads on 高分榜; recency & 4K only act as tie-breakers for equal ratings.
            let strictRating = effRating > 0 ? (effRating * 100.0) : 450.0
            return strictRating + (recencyScore * 0.08) + (qualityBonus * 0.15)
        case .trendingNew:
            // Freshness & newest premiere year dominate
            let newestYearBonus: Double = year >= nowYear ? 44.0 : (year == nowYear - 1 ? 34.0 : (year == nowYear - 2 ? 16.0 : 4.0))
            return newestYearBonus + (freshnessBoost * 2.2) + (ratingScore * 0.45) + qualityBonus
        }
    }

    /// Produces a clean, deduplicated, ranked leaderboard for any category and board mode.
    public static func rank(
        candidates: [RankingCandidate],
        category: RankingCategory,
        board: RankingBoardType,
        limit: Int = 30,
        nowYear: Int = Calendar.current.component(.year, from: Date())
    ) -> [RankedMediaEntry] {
        // 1. Deduplicate by itemId AND normalized (title + productionYear), preserving best freshnessOrder
        var bestByKey: [String: RankingCandidate] = [:]
        var seenIds = Set<String>()

        for cand in candidates {
            let item = cand.item
            guard item.type == "Movie" || item.type == "Series" else { continue }
            guard !isConcertOrMusicLive(item) else { continue }
            guard matchesCategoryType(item, category: category) else { continue }
            if !seenIds.insert(item.id).inserted {
                // Keep lower freshnessOrder if duplicate id
                let dedupeKey = dedupeSignature(for: item)
                if let existing = bestByKey[dedupeKey] {
                    let mergedOrder = minOptional(existing.freshnessOrder, cand.freshnessOrder)
                    bestByKey[dedupeKey] = RankingCandidate(item: existing.item, freshnessOrder: mergedOrder)
                }
                continue
            }

            let key = dedupeSignature(for: item)
            if let existing = bestByKey[key] {
                let mergedOrder = minOptional(existing.freshnessOrder, cand.freshnessOrder)
                // Prefer the copy with higher rating or 4K metadata
                let keepNew = (item.isLikely4K && !existing.item.isLikely4K)
                    || ((item.communityRating ?? 0) > (existing.item.communityRating ?? 0))
                bestByKey[key] = RankingCandidate(item: keepNew ? item : existing.item, freshnessOrder: mergedOrder)
            } else {
                bestByKey[key] = cand
            }
        }

        var pool = Array(bestByKey.values)

        // 2. Board-specific quality gates (with safe fallback if pool is small)
        if board == .topRated {
            let ratedPool = pool.filter { cand in
                let r = cand.item.communityRating ?? 0
                return r >= 7.0 && r < 9.95
            }
            if !ratedPool.isEmpty {
                pool = ratedPool
            } else {
                let anyRated = pool.filter { ($0.item.communityRating ?? 0) >= 6.5 }
                if !anyRated.isEmpty { pool = anyRated }
            }
        } else if board == .trendingNew {
            let recentPool = pool.filter { ($0.item.productionYear ?? 0) >= nowYear - 2 || $0.freshnessOrder != nil }
            if recentPool.count >= min(10, pool.count) {
                pool = recentPool
            }
        }

        // 3. Score and sort deterministically
        let scored: [(cand: RankingCandidate, score: Double)] = pool.map { cand in
            (cand, rawHotnessScore(for: cand, board: board, nowYear: nowYear))
        }.sorted { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.001 {
                return lhs.score > rhs.score
            }
            let lr = effectiveRating(for: lhs.cand.item, nowYear: nowYear)
            let rr = effectiveRating(for: rhs.cand.item, nowYear: nowYear)
            if abs(lr - rr) > 0.001 { return lr > rr }
            let ly = lhs.cand.item.productionYear ?? 0
            let ry = rhs.cand.item.productionYear ?? 0
            if ly != ry { return ly > ry }
            return lhs.cand.item.name < rhs.cand.item.name
        }

        let topSlice = Array(scored.prefix(max(1, limit)))
        guard let maxScore = topSlice.first?.score, let minScore = topSlice.last?.score else {
            return []
        }

        let scoreSpan = max(1.0, maxScore - minScore)

        return topSlice.enumerated().map { idx, pair in
            let rank = idx + 1
            let item = pair.cand.item
            // Map into familiar Chinese streaming heat values (e.g. #1 around 9880, tapering smoothly to ~6900)
            let normalized = (pair.score - minScore) / scoreSpan
            let rawHeat = 6900.0 + normalized * 2980.0 - Double(idx) * 14.0
            let heatScore = max(6200, min(9980, Int((rawHeat / 10.0).rounded()) * 10))

            let trendBadge = makeTrendBadge(rank: rank, item: item, board: board, nowYear: nowYear)
            let reasonTag = makeReasonTag(item: item, board: board, nowYear: nowYear)

            return RankedMediaEntry(
                rank: rank,
                item: item,
                heatScore: heatScore,
                trendBadge: trendBadge,
                reasonTag: reasonTag
            )
        }
    }

    private static func matchesCategoryType(_ item: MediaItem, category: RankingCategory) -> Bool {
        let lowerGenres = (item.genres ?? []).map { $0.lowercased() }
        switch category {
        case .movies:
            return item.type == "Movie"
        case .series:
            guard item.type == "Series" else { return false }
            let nonDramaGenres = ["动画", "动漫", "animation", "anime", "纪录", "记录", "documentary", "综艺", "真人秀", "reality", "talk"]
            return !lowerGenres.contains(where: { g in nonDramaGenres.contains(where: { g.contains($0) }) })
        case .all, .variety, .anime, .documentary:
            return item.type == "Movie" || item.type == "Series"
        }
    }

    private static func dedupeSignature(for item: MediaItem) -> String {
        let normTitle = SearchQueryNormalizer.normalize(DanmakuSeasonMatcher.cleanTitleForSearch(item.name))
        let year = item.productionYear ?? 0
        return "\(item.type)|\(normTitle)|\(year)"
    }

    private static func minOptional(_ a: Int?, _ b: Int?) -> Int? {
        switch (a, b) {
        case (.some(let x), .some(let y)): return min(x, y)
        case (.some(let x), .none): return x
        case (.none, .some(let y)): return y
        case (.none, .none): return nil
        }
    }

    private static func makeTrendBadge(rank: Int, item: MediaItem, board: RankingBoardType, nowYear: Int) -> String? {
        if rank == 1 && board == .hot { return "爆" }
        if rank <= 3 && board == .hot { return "热" }
        if board == .trendingNew && (item.productionYear ?? 0) >= nowYear - 1 { return "飙升" }
        if board == .topRated, let r = item.communityRating, r >= 8.5, r < 9.95 { return "高分" }
        if (item.productionYear ?? 0) >= nowYear { return "新" }
        if item.posterQualityBadge == "杜比" { return "杜比" }
        return nil
    }

    private static func makeReasonTag(item: MediaItem, board: RankingBoardType, nowYear: Int) -> String {
        var parts: [String] = []
        let year = item.productionYear ?? 0

        switch board {
        case .hot:
            if year >= nowYear {
                parts.append("\(year) 热播新上线")
            } else if let r = item.communityRating, r >= 8.5, r < 9.95 {
                parts.append("口碑热映 · \(String(format: "%.1f", r)) 分")
            } else if year >= nowYear - 1 {
                parts.append("近期高人气")
            } else {
                parts.append("经典必看")
            }
        case .topRated:
            if let r = item.communityRating, r > 0, r < 9.95 {
                parts.append("高分口碑 \(String(format: "%.1f", r))")
            } else {
                parts.append("精选口碑佳作")
            }
        case .trendingNew:
            if year >= nowYear {
                parts.append("\(year) 全新首播")
            } else if year == nowYear - 1 {
                parts.append("\(year) 热门新片")
            } else {
                parts.append("新近入库飙升")
            }
        }

        if let quality = item.posterQualityBadge {
            parts.append(quality == "杜比" ? "杜比视界" : "4K 超清")
        } else if let firstGenre = item.genres?.first, !firstGenre.isEmpty {
            parts.append(firstGenre)
        }

        return parts.joined(separator: " · ")
    }
}
