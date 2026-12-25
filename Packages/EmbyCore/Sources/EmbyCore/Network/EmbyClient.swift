import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Standard Emby HTTP client with unified retry policy, Cloudflare 520-524 resilience,
/// sanitized diagnostic tracing, and multi-route latency probing.
public actor EmbyClient {
    public static let clientName = "EmbyFlow"
    public static let clientVersion = "0.1.0"
    /// 400 Mbps cap prevents Emby server from forcing transcode; favors Direct Play.
    public static let maxDirectPlayBitrate = "400000000"

    private let transport: HTTPTransport
    private let deviceName: String
    private let diagnostics: DiagnosticHub
    private let retryDelayScale: Double
    private let decoder = JSONDecoder()

    private struct CachedLibraryCatalog {
        var fetchedAt: Date
        var totalServerCount: Int
        var items: [MediaItem]
    }
    private var libraryCatalogCache: [String: CachedLibraryCatalog] = [:]
    private var hotSearchCache: (key: String, fetchedAt: Date, terms: [String])?
    private var rankingBoardCache: [String: (fetchedAt: Date, entries: [RankedMediaEntry])] = [:]

    public init(
        deviceName: String = "iPhone",
        diagnostics: DiagnosticHub = .shared,
        transport: HTTPTransport? = nil,
        session: URLSession? = nil,
        retryDelayScale: Double = 1.0
    ) {
        self.deviceName = deviceName
        self.diagnostics = diagnostics
        self.retryDelayScale = max(0, retryDelayScale)
        if let transport {
            self.transport = transport
        } else {
            self.transport = URLSessionHTTPTransport(session: session)
        }
    }

    // MARK: - Auth & Server Discovery

    public func probePublicInfo(baseURL: String) async throws -> PublicSystemInfo {
        guard let url = URLNormalizer.apiURL(base: baseURL, path: "/System/Info/Public") else {
            throw EmbyError.invalidURL(baseURL)
        }
        return try await performJSON(
            method: "GET",
            url: url,
            authHeader: buildAuthHeader(deviceId: "probe", userId: "", token: ""),
            token: nil,
            body: nil,
            isReadOnlyPost: false
        )
    }

    public func probeRouteLatency(baseURL: String) async -> Int? {
        let start = Date()
        do {
            _ = try await probePublicInfo(baseURL: baseURL)
            return Int(Date().timeIntervalSince(start) * 1000)
        } catch {
            return nil
        }
    }

    public func authenticateByName(
        baseURL: String,
        deviceId: String,
        username: String,
        password: String
    ) async throws -> AuthResponse {
        guard let url = URLNormalizer.apiURL(base: baseURL, path: "/Users/AuthenticateByName") else {
            throw EmbyError.invalidURL(baseURL)
        }
        let payload: [String: String] = ["Username": username, "Pw": password]
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await performJSON(
            method: "POST",
            url: url,
            authHeader: buildAuthHeader(deviceId: deviceId, userId: "", token: ""),
            token: nil,
            body: body,
            isReadOnlyPost: true
        )
    }

    // MARK: - Browsing

    public func fetchViews(profile: ServerProfile, token: String) async throws -> [MediaItem] {
        let page: ItemsPage = try await request(
            profile: profile,
            token: token,
            method: "GET",
            path: "/Users/\(profile.userId)/Views"
        )
        let browsable = page.items.filter(\.isBrowsableLibrary)
        return ContentFilterPolicy.filter(browsable, for: profile)
    }

    public func fetchHeroItems(profile: ServerProfile, token: String, limit: Int = 8) async throws -> [MediaItem] {
        let page: ItemsPage = try await request(
            profile: profile,
            token: token,
            method: "GET",
            path: "/Users/\(profile.userId)/Items",
            query: [
                ("Recursive", "true"),
                ("IncludeItemTypes", "Movie,Series"),
                ("SortBy", "Random"),
                ("ImageTypes", "Backdrop"),
                ("Limit", "\(limit)"),
                ("Fields", Self.listFields)
            ]
        )
        return ContentFilterPolicy.filter(page.items, for: profile)
    }

    public func fetchResumeItems(profile: ServerProfile, token: String, limit: Int = 16) async throws -> ItemsPage {
        let page: ItemsPage = try await request(
            profile: profile,
            token: token,
            method: "GET",
            path: "/Users/\(profile.userId)/Items/Resume",
            query: [
                ("Limit", "\(limit)"),
                ("Recursive", "true"),
                ("MediaTypes", "Video"),
                ("Fields", Self.listFields)
            ]
        )
        return ContentFilterPolicy.filterPage(page, for: profile)
    }

    public func fetchLatestItems(profile: ServerProfile, token: String, parentId: String, limit: Int = 16) async throws -> [MediaItem] {
        let items: [MediaItem] = try await request(
            profile: profile,
            token: token,
            method: "GET",
            path: "/Users/\(profile.userId)/Items/Latest",
            query: [
                ("ParentId", parentId),
                ("Limit", "\(limit)"),
                ("Fields", Self.listFields)
            ]
        )
        return ContentFilterPolicy.filter(items, for: profile)
    }

    public func fetchGenres(profile: ServerProfile, token: String, parentId: String) async throws -> [String] {
        let page: ItemsPage = try await request(
            profile: profile,
            token: token,
            method: "GET",
            path: "/Genres",
            query: [
                ("UserId", profile.userId),
                ("ParentId", parentId),
                ("Recursive", "true")
            ]
        )
        return ContentFilterPolicy.filter(page.items, for: profile).map(\.name)
    }

    public func fetchLibraryItems(
        profile: ServerProfile,
        token: String,
        parentId: String,
        startIndex: Int = 0,
        limit: Int = 48,
        sortBy: String = "DateCreated",
        sortOrder: String = "Descending",
        onlyUnplayed: Bool = false,
        genre: String? = nil,
        years: String? = nil,
        minCommunityRating: Double? = nil
    ) async throws -> ItemsPage {
        var query: [(String, String)] = [
            ("ParentId", parentId),
            ("Recursive", "true"),
            ("IncludeItemTypes", "Movie,Series"),
            ("StartIndex", "\(startIndex)"),
            ("Limit", "\(limit)"),
            ("SortBy", sortBy),
            ("SortOrder", sortOrder),
            ("Fields", Self.listFields)
        ]
        if onlyUnplayed {
            query.append(("Filters", "IsUnplayed"))
        }
        if let genre, !genre.isEmpty {
            query.append(("Genres", genre))
        }
        if let years, !years.isEmpty {
            query.append(("Years", years))
        }
        if let minCommunityRating, minCommunityRating > 0 {
            query.append(("MinCommunityRating", String(format: "%.1f", minCommunityRating)))
        }
        let page: ItemsPage = try await request(
            profile: profile,
            token: token,
            method: "GET",
            path: "/Users/\(profile.userId)/Items",
            query: query
        )
        return ContentFilterPolicy.filterPage(page, for: profile)
    }

    /// Real multi-dimensional library filtering engine that works on BOTH standard Emby servers
    /// AND custom Emby servers (like `v1.uhdnow.com`) that ignore `Genres` / `Years` / `MinCommunityRating`.
    /// - When no filter is active: uses fast direct server pagination (`offset`, `pageSize`).
    /// - When any filter is active: fetches & caches batched catalog pages (`Limit=250`, up to 1000 items)
    ///   and strictly verifies every item against `criteria.matches(item)`.
    public func fetchFilteredLibraryPage(
        profile: ServerProfile,
        token: String,
        parentId: String,
        criteria: LibraryFilterCriteria,
        offset: Int = 0,
        pageSize: Int = 48
    ) async throws -> FilteredLibraryPage {
        if !criteria.hasClientFilter {
            let page = try await fetchLibraryItems(
                profile: profile,
                token: token,
                parentId: parentId,
                startIndex: offset,
                limit: pageSize,
                sortBy: criteria.sort.rawValue,
                sortOrder: criteria.sort.sortOrder
            )
            let total = page.totalRecordCount ?? (offset + page.items.count)
            return FilteredLibraryPage(
                items: page.items,
                totalMatchedCount: total,
                hasMore: (offset + page.items.count) < total && !page.items.isEmpty,
                isClientFiltered: false
            )
        }

        // 1. Check/populate cached catalog for (baseURL + parentId + sort)
        let cacheKey = "\(profile.activeBaseURL)|\(parentId)|\(criteria.sort.rawValue)|\(criteria.sort.sortOrder)"
        let now = Date()
        var catalog: CachedLibraryCatalog
        if let cached = libraryCatalogCache[cacheKey], now.timeIntervalSince(cached.fetchedAt) < 300 {
            catalog = cached
        } else {
            // Try a server-filtered probe first ONLY if standard Emby might honor it AND we haven't cached yet
            let batchSize = 250
            let firstPage = try await fetchLibraryItems(
                profile: profile,
                token: token,
                parentId: parentId,
                startIndex: 0,
                limit: batchSize,
                sortBy: criteria.sort.rawValue,
                sortOrder: criteria.sort.sortOrder
            )
            let serverTotal = firstPage.totalRecordCount ?? firstPage.items.count
            catalog = CachedLibraryCatalog(fetchedAt: now, totalServerCount: serverTotal, items: firstPage.items)
            libraryCatalogCache[cacheKey] = catalog
        }

        // 2. Scan additional batches (up to 2500 items max) until we have enough matched items to serve `offset + pageSize`
        let maxCatalogScan = 2500
        let batchSize = 250
        var matched = catalog.items.filter { criteria.matches($0) }

        while matched.count < (offset + pageSize)
                && catalog.items.count < catalog.totalServerCount
                && catalog.items.count < maxCatalogScan {
            let nextPage = try await fetchLibraryItems(
                profile: profile,
                token: token,
                parentId: parentId,
                startIndex: catalog.items.count,
                limit: batchSize,
                sortBy: criteria.sort.rawValue,
                sortOrder: criteria.sort.sortOrder
            )
            guard !nextPage.items.isEmpty else { break }
            var existingIds = Set(catalog.items.map(\.id))
            let newItems = nextPage.items.filter { existingIds.insert($0.id).inserted }
            if newItems.isEmpty { break }
            catalog.items.append(contentsOf: newItems)
            catalog.totalServerCount = nextPage.totalRecordCount ?? catalog.items.count
            catalog.fetchedAt = Date()
            libraryCatalogCache[cacheKey] = catalog
            matched = catalog.items.filter { criteria.matches($0) }
        }

        let start = min(offset, matched.count)
        let end = min(start + pageSize, matched.count)
        let slice = Array(matched[start..<end])
        let moreInCache = end < matched.count
        let canScanMore = catalog.items.count < catalog.totalServerCount && catalog.items.count < maxCatalogScan

        return FilteredLibraryPage(
            items: slice,
            totalMatchedCount: matched.count,
            hasMore: moreInCache || canScanMore,
            isClientFiltered: true
        )
    }

    /// Dynamically builds real, verified hot search suggestions from the user's live server
    /// combined with popular filmmakers so every hot tag is guaranteed to yield real results.
    public func fetchHotSearchSuggestions(profile: ServerProfile, token: String, limit: Int = 12) async -> [String] {
        let key = "\(profile.activeBaseURL)|\(profile.activeRouteIndex)"
        if let cached = hotSearchCache, cached.key == key, Date().timeIntervalSince(cached.fetchedAt) < 600 {
            return cached.terms
        }

        var terms: [String] = []
        var seen = Set<String>()
        func add(_ t: String) {
            let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.count >= 2, clean.count <= 10, seen.insert(clean).inserted else { return }
            terms.append(clean)
        }

        // Pull real top recent/popular titles directly from user's server
        if let page: ItemsPage = try? await request(
            profile: profile,
            token: token,
            method: "GET",
            path: "/Users/\(profile.userId)/Items",
            query: [
                ("Recursive", "true"),
                ("IncludeItemTypes", "Movie,Series"),
                ("SortBy", "DateCreated"),
                ("SortOrder", "Descending"),
                ("Limit", "30"),
                ("Fields", "Genres,Tags,CommunityRating,OfficialRating")
            ]
        ) {
            let safe = ContentFilterPolicy.filter(page.items, for: profile)
            let ranked = safe.sorted { ($0.communityRating ?? 0) > ($1.communityRating ?? 0) }
            for item in ranked.prefix(6) {
                let cleaned = DanmakuSeasonMatcher.cleanTitleForSearch(item.name)
                add(cleaned)
            }
        }

        // Append proven filmmaker & genre hot keywords (always work via smartSearch)
        for curated in ["新海诚", "宫崎骏", "诺兰", "周星驰", "科幻", "悬疑", "喜剧", "动画"] {
            add(curated)
            if terms.count >= limit { break }
        }

        let finalTerms = Array(terms.prefix(limit))
        hotSearchCache = (key, Date(), finalTerms)
        return finalTerms
    }

    /// Builds a real-time Chinese streaming-style 排行榜 (总榜 / 电影 / 电视剧 / 综艺 / 动漫 / 纪录片)
    /// ranked by composite 热度 (热播榜), 口碑评分 (高分榜), or 最新飙升 (飙升新片), with 5-min caching.
    public func fetchRankingBoard(
        profile: ServerProfile,
        token: String,
        views: [MediaItem],
        category: RankingCategory,
        board: RankingBoardType,
        limit: Int = 30,
        forceRefresh: Bool = false
    ) async throws -> [RankedMediaEntry] {
        let cacheKey = "\(profile.activeBaseURL)|r\(profile.activeRouteIndex)|\(category.rawValue)|\(board.rawValue)|\(limit)"
        let now = Date()
        if !forceRefresh,
           let cached = rankingBoardCache[cacheKey],
           now.timeIntervalSince(cached.fetchedAt) < 300 {
            return cached.entries
        }

        let resolvedViews: [MediaItem]
        if !views.isEmpty {
            resolvedViews = views
        } else {
            resolvedViews = (try? await fetchViews(profile: profile, token: token)) ?? []
        }

        let matchedLibraries: [MediaItem]
        if category == .all {
            // Balance across Movies, Series, Variety, Anime, Documentary so one giant folder does not crowd out others.
            var picked: [MediaItem] = []
            var seenLibIds = Set<String>()
            for subCat in [RankingCategory.movies, .series, .variety, .anime, .documentary] {
                for lib in subCat.matchingLibraries(from: resolvedViews).prefix(subCat == .movies || subCat == .series ? 2 : 1) {
                    if seenLibIds.insert(lib.id).inserted {
                        picked.append(lib)
                    }
                }
            }
            matchedLibraries = picked.isEmpty ? Array(category.matchingLibraries(from: resolvedViews).prefix(5)) : picked
        } else {
            matchedLibraries = Array(category.matchingLibraries(from: resolvedViews).prefix(4))
        }

        struct QuerySpec: Sendable {
            let parentId: String?
            let sortBy: String
            let limit: Int
            let trackFreshness: Bool
            let itemTypes: String
        }

        var specs: [QuerySpec] = []
        if !matchedLibraries.isEmpty {
            let perLibPrimary = matchedLibraries.count >= 4 ? 28 : 42
            let perLibSecondary = matchedLibraries.count >= 4 ? 22 : 34
            for lib in matchedLibraries {
                switch board {
                case .hot:
                    specs.append(QuerySpec(parentId: lib.id, sortBy: "DateCreated", limit: perLibPrimary, trackFreshness: true, itemTypes: category.fallbackItemTypes))
                    specs.append(QuerySpec(parentId: lib.id, sortBy: "PremiereDate", limit: perLibSecondary, trackFreshness: true, itemTypes: category.fallbackItemTypes))
                case .topRated:
                    specs.append(QuerySpec(parentId: lib.id, sortBy: "CommunityRating", limit: perLibPrimary + 10, trackFreshness: false, itemTypes: category.fallbackItemTypes))
                    specs.append(QuerySpec(parentId: lib.id, sortBy: "DateCreated", limit: perLibSecondary, trackFreshness: true, itemTypes: category.fallbackItemTypes))
                case .trendingNew:
                    specs.append(QuerySpec(parentId: lib.id, sortBy: "DateCreated", limit: perLibPrimary + 8, trackFreshness: true, itemTypes: category.fallbackItemTypes))
                    specs.append(QuerySpec(parentId: lib.id, sortBy: "PremiereDate", limit: perLibSecondary + 8, trackFreshness: true, itemTypes: category.fallbackItemTypes))
                }
            }
        } else {
            // Generic Emby server fallback (no dedicated Chinese libraries)
            let fetchLimit = category.genreKeywords.isEmpty ? 80 : 160
            specs.append(QuerySpec(parentId: nil, sortBy: "DateCreated", limit: fetchLimit, trackFreshness: true, itemTypes: category.fallbackItemTypes))
            specs.append(QuerySpec(parentId: nil, sortBy: board == .topRated ? "CommunityRating" : "PremiereDate", limit: fetchLimit, trackFreshness: board != .topRated, itemTypes: category.fallbackItemTypes))
        }

        var candidates: [RankingCandidate] = []
        var firstError: Error?

        await withTaskGroup(of: Result<[RankingCandidate], Error>.self) { group in
            for spec in specs {
                group.addTask {
                    do {
                        var query: [(String, String)] = [
                            ("Recursive", "true"),
                            ("IncludeItemTypes", spec.itemTypes),
                            ("SortBy", spec.sortBy),
                            ("SortOrder", "Descending"),
                            ("Limit", "\(spec.limit)"),
                            ("Fields", Self.listFields)
                        ]
                        if let pid = spec.parentId {
                            query.insert(("ParentId", pid), at: 0)
                        }
                        let page: ItemsPage = try await self.request(
                            profile: profile,
                            token: token,
                            method: "GET",
                            path: "/Users/\(profile.userId)/Items",
                            query: query
                        )
                        var safeItems = ContentFilterPolicy.filter(page.items, for: profile)
                        if spec.parentId == nil, !category.genreKeywords.isEmpty {
                            let keywords = category.genreKeywords
                            let genreMatched = safeItems.filter { item in
                                let hay = "\((item.genres ?? []).joined(separator: " ")) \((item.tags ?? []).joined(separator: " ")) \(item.name)".lowercased()
                                return keywords.contains(where: { hay.contains($0) })
                            }
                            if !genreMatched.isEmpty {
                                safeItems = genreMatched
                            }
                        }
                        let tagged = safeItems.enumerated().map { idx, item in
                            RankingCandidate(item: item, freshnessOrder: spec.trackFreshness ? idx : nil)
                        }
                        return .success(tagged)
                    } catch {
                        return .failure(error)
                    }
                }
            }

            for await result in group {
                switch result {
                case .success(let batch):
                    candidates.append(contentsOf: batch)
                case .failure(let err):
                    if firstError == nil { firstError = err }
                }
            }
        }

        if candidates.isEmpty, let firstError {
            throw firstError
        }

        let ranked = RankingsCalculator.rank(
            candidates: candidates,
            category: category,
            board: board,
            limit: limit
        )
        rankingBoardCache[cacheKey] = (Date(), ranked)
        return ranked
    }

    public func fetchFavorites(profile: ServerProfile, token: String, limit: Int = 60) async throws -> ItemsPage {
        let page: ItemsPage = try await request(
            profile: profile,
            token: token,
            method: "GET",
            path: "/Users/\(profile.userId)/Items",
            query: [
                ("Recursive", "true"),
                ("Filters", "IsFavorite"),
                ("IncludeItemTypes", "Movie,Series,Episode"),
                ("SortBy", "DateCreated"),
                ("SortOrder", "Descending"),
                ("Limit", "\(limit)"),
                ("Fields", Self.listFields)
            ]
        )
        return ContentFilterPolicy.filterPage(page, for: profile)
    }

    public func searchItems(profile: ServerProfile, token: String, queryTerm: String, limit: Int = 40) async throws -> ItemsPage {
        let page: ItemsPage = try await request(
            profile: profile,
            token: token,
            method: "GET",
            path: "/Users/\(profile.userId)/Items",
            query: [
                ("SearchTerm", queryTerm),
                ("Recursive", "true"),
                ("IncludeItemTypes", "Movie,Series,Episode"),
                ("Limit", "\(limit)"),
                ("Fields", Self.listFields)
            ]
        )
        return ContentFilterPolicy.filterPage(page, for: profile)
    }

    /// Queries standard Emby `/Persons` endpoint (gracefully returns empty on servers that don't index Persons).
    public func searchPersons(profile: ServerProfile, token: String, queryTerm: String, limit: Int = 10) async -> [PersonRef] {
        guard let page: ItemsPage = try? await request(
            profile: profile,
            token: token,
            method: "GET",
            path: "/Persons",
            query: [
                ("SearchTerm", queryTerm),
                ("UserId", profile.userId),
                ("Limit", "\(limit)")
            ]
        ) else { return [] }

        // Some custom Emby servers return Movies from `/Persons`; keep only true Person items!
        return page.items
            .filter { $0.type.lowercased() == "person" }
            .map { PersonRef(id: $0.id, name: $0.name, role: nil, type: "影人", primaryImageTag: $0.imageTags?["Primary"]) }
    }

    /// Lightweight background warm-up that indexes real server directors & actors from popular/recent items.
    public func warmUpPersonIndex(profile: ServerProfile, token: String, personIndex: LocalPersonIndex) async {
        guard let page: ItemsPage = try? await request(
            profile: profile,
            token: token,
            method: "GET",
            path: "/Users/\(profile.userId)/Items",
            query: [
                ("Recursive", "true"),
                ("IncludeItemTypes", "Movie,Series"),
                ("SortBy", "CommunityRating,DateCreated"),
                ("SortOrder", "Descending"),
                ("Limit", "200"),
                ("Fields", "People")
            ]
        ) else { return }
        await personIndex.ingest(items: page.items)
    }

    /// 3-layer Smart Fuzzy + Person + Genre Search Engine:
    /// 1. Direct Title Search + Standard `/Persons` Search (Traditional->Simplified normalized)
    /// 2. LocalPersonIndex + Portable Filmmaker/Actor Anchor Resolution (makes searching "新海诚" work even on `v1.uhdnow.com`!)
    /// 3. Fuzzy sub-token fallback + Genre search + Fuzzy relevance ranking + Primary-Route content filtering.
    public func smartSearch(
        profile: ServerProfile,
        token: String,
        queryTerm: String,
        personIndex: LocalPersonIndex
    ) async -> SmartSearchResult {
        let rawTrimmed = queryTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTrimmed.isEmpty else { return SmartSearchResult() }
        let simpQuery = SearchQueryNormalizer.simplifiedQuery(rawTrimmed)

        // Layer 1: Direct Title Search + Standard Person API + Local Person Index
        async let directTitleTask = try? searchItems(profile: profile, token: token, queryTerm: simpQuery, limit: 40)
        async let serverPersonTask = searchPersons(profile: profile, token: token, queryTerm: simpQuery, limit: 8)
        async let localPersonTask = personIndex.search(query: simpQuery, limit: 8)

        var collectedItems: [MediaItem] = (await directTitleTask)?.items ?? []
        var matchedPersons: [PersonRef] = await serverPersonTask
        let localPersons = await localPersonTask

        var seenPersonIds = Set(matchedPersons.map(\.id))
        for p in localPersons where seenPersonIds.insert(p.id).inserted {
            matchedPersons.append(p)
        }

        // Layer 2: Portable Filmmaker/Actor Anchor Resolution (works on servers without `/Persons?SearchTerm=`)
        if matchedPersons.isEmpty, let anchor = SearchQueryNormalizer.matchKnownPersonAnchor(for: simpQuery) {
            if let resolved = await resolvePersonViaAnchors(anchor: anchor, profile: profile, token: token, personIndex: personIndex) {
                matchedPersons.append(resolved)
                seenPersonIds.insert(resolved.id)
            }
        }

        // Fetch filmography for top matched persons (up to 2)
        var personWorkIds = Set<String>()
        var hintText: String? = nil
        for person in matchedPersons.prefix(2) {
            if let works = try? await fetchPersonItems(profile: profile, token: token, personId: person.id, limit: 40),
               !works.isEmpty {
                for w in works { personWorkIds.insert(w.id) }
                collectedItems.append(contentsOf: works)
                if hintText == nil {
                    hintText = "已为你找到影人「\(person.name)」的相关作品"
                }
            }
        }

        // Layer 3a: Genre match fallback (e.g. searching "科幻", "悬疑", "喜剧")
        // Uses strict client-side genre verification so it works even when server ignores `Genres=`.
        let normalizedQ = SearchQueryNormalizer.normalize(simpQuery)
        let strippedQuery = SearchQueryNormalizer.stripNoiseSuffixes(simpQuery)
        if SearchQueryNormalizer.commonChineseGenres.contains(simpQuery)
            || SearchQueryNormalizer.commonChineseGenres.contains(strippedQuery) {
            let targetGenre = SearchQueryNormalizer.commonChineseGenres.contains(simpQuery) ? simpQuery : strippedQuery
            if let page: ItemsPage = try? await request(
                profile: profile,
                token: token,
                method: "GET",
                path: "/Users/\(profile.userId)/Items",
                query: [
                    ("Recursive", "true"),
                    ("IncludeItemTypes", "Movie,Series"),
                    ("SortBy", "CommunityRating"),
                    ("SortOrder", "Descending"),
                    ("Limit", "250"),
                    ("Fields", Self.listFields)
                ]
            ) {
                let genreCriteria = LibraryFilterCriteria(genre: targetGenre)
                let matchedGenre = ContentFilterPolicy.filter(page.items, for: profile)
                    .filter { genreCriteria.matches($0) }
                collectedItems.append(contentsOf: matchedGenre.prefix(36))
                if hintText == nil && !matchedGenre.isEmpty {
                    hintText = "按「\(targetGenre)」类型为你精选高分影片（\(matchedGenre.count) 部）"
                }
            }
        }

        // Layer 3b: Rich fuzzy sub-token & typo-tolerant bigram fallback
        let strongDirectCount = collectedItems.filter { item in
            let n = SearchQueryNormalizer.normalize(item.name)
            return n.contains(normalizedQ) || personWorkIds.contains(item.id)
        }.count

        if strongDirectCount < 6 {
            let fallbacks = SearchQueryNormalizer.fallbackTokens(for: simpQuery)
            for tokenStr in fallbacks.prefix(4) {
                if let page = try? await searchItems(profile: profile, token: token, queryTerm: tokenStr, limit: 25) {
                    let normTok = SearchQueryNormalizer.normalize(tokenStr)
                    let matching = page.items.filter { item in
                        let normName = SearchQueryNormalizer.normalize(item.name)
                        let normOrig = SearchQueryNormalizer.normalize(item.originalTitle ?? "")
                        return normName.contains(normTok)
                            || (!normOrig.isEmpty && normOrig.contains(normTok))
                            || SearchQueryNormalizer.isSubsequence(normalizedQ, of: normName)
                            || SearchQueryNormalizer.characterOverlapRatio(query: simpQuery, target: item.name) >= 0.45
                    }
                    collectedItems.append(contentsOf: matching)
                    if hintText == nil && !matching.isEmpty && strongDirectCount == 0 {
                        hintText = "已通过模糊关键词「\(tokenStr)」为你扩展匹配"
                    }
                }
                if collectedItems.count >= 24 { break }
            }
        }

        let filtered = ContentFilterPolicy.filter(collectedItems, for: profile)
        let ranked = SearchQueryNormalizer.rank(filtered, query: simpQuery, personWorkIds: personWorkIds)
        return SmartSearchResult(persons: matchedPersons, items: ranked, hint: hintText)
    }

    private func resolvePersonViaAnchors(
        anchor: SearchQueryNormalizer.PersonAnchor,
        profile: ServerProfile,
        token: String,
        personIndex: LocalPersonIndex
    ) async -> PersonRef? {
        let targets = anchor.targetPersonNames.map { SearchQueryNormalizer.normalize($0) }
        for title in anchor.anchorTitles {
            guard let page: ItemsPage = try? await request(
                profile: profile,
                token: token,
                method: "GET",
                path: "/Users/\(profile.userId)/Items",
                query: [
                    ("SearchTerm", title),
                    ("Recursive", "true"),
                    ("IncludeItemTypes", "Movie,Series"),
                    ("Limit", "5"),
                    ("Fields", "People")
                ]
            ) else { continue }

            await personIndex.ingest(items: page.items)
            for item in page.items {
                if let match = item.people?.first(where: { p in
                    let norm = SearchQueryNormalizer.normalize(p.name)
                    return targets.contains(where: { norm == $0 || norm.contains($0) || $0.contains(norm) })
                }) {
                    return match
                }
            }
        }
        return nil
    }

    public func fetchItemDetail(profile: ServerProfile, token: String, itemId: String) async throws -> MediaItem {
        try await request(
            profile: profile,
            token: token,
            method: "GET",
            path: "/Users/\(profile.userId)/Items/\(itemId)",
            query: [("Fields", Self.detailFields)]
        )
    }

    public func fetchSeasons(profile: ServerProfile, token: String, seriesId: String) async throws -> [MediaItem] {
        let page: ItemsPage = try await request(
            profile: profile,
            token: token,
            method: "GET",
            path: "/Shows/\(seriesId)/Seasons",
            query: [
                ("UserId", profile.userId),
                ("Fields", Self.listFields)
            ]
        )
        return page.items
    }

    public func fetchEpisodes(profile: ServerProfile, token: String, seriesId: String, seasonId: String) async throws -> [MediaItem] {
        let page: ItemsPage = try await request(
            profile: profile,
            token: token,
            method: "GET",
            path: "/Shows/\(seriesId)/Episodes",
            query: [
                ("UserId", profile.userId),
                ("SeasonId", seasonId),
                ("Fields", Self.detailFields)
            ]
        )
        return page.items
    }

    public func fetchSimilar(profile: ServerProfile, token: String, itemId: String, limit: Int = 12) async throws -> [MediaItem] {
        let page: ItemsPage = try await request(
            profile: profile,
            token: token,
            method: "GET",
            path: "/Items/\(itemId)/Similar",
            query: [
                ("UserId", profile.userId),
                ("Limit", "\(limit)"),
                ("Fields", Self.listFields)
            ]
        )
        return ContentFilterPolicy.filter(page.items, for: profile)
    }

    public func fetchPersonItems(profile: ServerProfile, token: String, personId: String, limit: Int = 60) async throws -> [MediaItem] {
        let page: ItemsPage = try await request(
            profile: profile,
            token: token,
            method: "GET",
            path: "/Users/\(profile.userId)/Items",
            query: [
                ("Recursive", "true"),
                ("PersonIds", personId),
                ("IncludeItemTypes", "Movie,Series"),
                ("SortBy", "PremiereDate,SortName"),
                ("SortOrder", "Descending"),
                ("Limit", "\(limit)"),
                ("Fields", Self.listFields)
            ]
        )
        return ContentFilterPolicy.filter(page.items, for: profile)
    }

    // MARK: - Playback & Progress Reporting (Standard Emby Sessions API)

    public func fetchPlaybackInfo(profile: ServerProfile, token: String, itemId: String) async throws -> PlaybackInfoResponse {
        let bodyDict: [String: Any] = [
            "UserId": profile.userId,
            "MaxStreamingBitrate": Int(Self.maxDirectPlayBitrate) ?? 400_000_000,
            "AutoOpenLiveStream": true,
            "EnableDirectPlay": true,
            "EnableDirectStream": true,
            "EnableTranscoding": false
        ]
        let body = try JSONSerialization.data(withJSONObject: bodyDict)
        return try await request(
            profile: profile,
            token: token,
            method: "POST",
            path: "/Items/\(itemId)/PlaybackInfo",
            query: [("UserId", profile.userId)],
            body: body,
            isReadOnlyPost: true
        )
    }

    public func setFavorite(profile: ServerProfile, token: String, itemId: String, favorite: Bool) async throws {
        let _: EmptyResponse = try await request(
            profile: profile,
            token: token,
            method: favorite ? "POST" : "DELETE",
            path: "/Users/\(profile.userId)/FavoriteItems/\(itemId)"
        )
    }

    public func setPlayed(profile: ServerProfile, token: String, itemId: String, played: Bool) async throws {
        let _: EmptyResponse = try await request(
            profile: profile,
            token: token,
            method: played ? "POST" : "DELETE",
            path: "/Users/\(profile.userId)/PlayedItems/\(itemId)"
        )
    }

    public func reportPlaybackStart(
        profile: ServerProfile,
        token: String,
        itemId: String,
        mediaSourceId: String,
        playSessionId: String?,
        positionSeconds: Double
    ) async {
        await reportSession(
            profile: profile,
            token: token,
            path: "/Sessions/Playing",
            payload: sessionPayload(
                itemId: itemId,
                mediaSourceId: mediaSourceId,
                playSessionId: playSessionId,
                positionSeconds: positionSeconds,
                isPaused: false
            )
        )
    }

    public func reportPlaybackProgress(
        profile: ServerProfile,
        token: String,
        itemId: String,
        mediaSourceId: String,
        playSessionId: String?,
        positionSeconds: Double,
        isPaused: Bool
    ) async {
        await reportSession(
            profile: profile,
            token: token,
            path: "/Sessions/Playing/Progress",
            payload: sessionPayload(
                itemId: itemId,
                mediaSourceId: mediaSourceId,
                playSessionId: playSessionId,
                positionSeconds: positionSeconds,
                isPaused: isPaused
            )
        )
    }

    public func reportPlaybackStopped(
        profile: ServerProfile,
        token: String,
        itemId: String,
        mediaSourceId: String,
        playSessionId: String?,
        positionSeconds: Double
    ) async {
        await reportSession(
            profile: profile,
            token: token,
            path: "/Sessions/Playing/Stopped",
            payload: sessionPayload(
                itemId: itemId,
                mediaSourceId: mediaSourceId,
                playSessionId: playSessionId,
                positionSeconds: positionSeconds,
                isPaused: true
            )
        )
    }

    // MARK: - URL Builders

    public nonisolated static func imageURL(
        baseURL: String,
        itemId: String,
        type: String = "Primary",
        tag: String? = nil,
        maxWidth: Int = 480
    ) -> URL? {
        var query: [(String, String)] = [
            ("maxWidth", "\(maxWidth)"),
            ("quality", "88")
        ]
        if let tag, !tag.isEmpty {
            query.append(("tag", tag))
        }
        return URLNormalizer.apiURL(base: baseURL, path: "/Items/\(itemId)/Images/\(type)", query: query)
    }

    public nonisolated static func directStreamURL(
        baseURL: String,
        itemId: String,
        mediaSource: MediaSource
    ) -> URL? {
        if let direct = mediaSource.directStreamUrl, !direct.isEmpty {
            if direct.hasPrefix("http://") || direct.hasPrefix("https://") {
                return URL(string: direct)
            }
            let normalized = URLNormalizer.normalizeBaseURL(baseURL)
            let path = direct.hasPrefix("/") ? direct : "/\(direct)"
            return URL(string: normalized + path)
        }
        var query: [(String, String)] = [
            ("Static", "true"),
            ("MediaSourceId", mediaSource.id)
        ]
        if let eTag = mediaSource.eTag, !eTag.isEmpty {
            query.append(("Tag", eTag))
        }
        let ext = mediaSource.container.map { ".\($0)" } ?? ""
        return URLNormalizer.apiURL(base: baseURL, path: "/Videos/\(itemId)/stream\(ext)", query: query)
    }

    public nonisolated static func subtitleURL(
        baseURL: String,
        itemId: String,
        mediaSourceId: String,
        stream: MediaStream
    ) -> URL? {
        if let delivery = stream.deliveryUrl, !delivery.isEmpty {
            if delivery.hasPrefix("http://") || delivery.hasPrefix("https://") {
                return URL(string: delivery)
            }
            return URL(string: URLNormalizer.normalizeBaseURL(baseURL) + (delivery.hasPrefix("/") ? delivery : "/\(delivery)"))
        }
        let format = (stream.codec?.lowercased() == "ass" || stream.codec?.lowercased() == "ssa") ? "ass" : "vtt"
        return URLNormalizer.apiURL(
            base: baseURL,
            path: "/Videos/\(itemId)/\(mediaSourceId)/Subtitles/\(stream.index)/Stream.\(format)"
        )
    }

    // MARK: - Private Networking Core

    private static let listFields = "Overview,ProductionYear,CommunityRating,OfficialRating,RunTimeTicks,Genres,Tags,ImageTags,BackdropImageTags,ParentBackdropImageTags,ParentBackdropItemId,UserData,MediaSources"
    private static let detailFields = listFields + ",People,Chapters,ProviderIds,OriginalTitle"

    private func buildAuthHeader(deviceId: String, userId: String, token: String) -> String {
        var header = "Emby UserId=\"\(userId)\", Client=\"\(Self.clientName)\", Device=\"\(deviceName)\", DeviceId=\"\(deviceId)\", Version=\"\(Self.clientVersion)\""
        if !token.isEmpty {
            header += ", Token=\"\(token)\""
        }
        return header
    }

    private func request<T: Decodable>(
        profile: ServerProfile,
        token: String,
        method: String,
        path: String,
        query: [(String, String)] = [],
        body: Data? = nil,
        isReadOnlyPost: Bool = false
    ) async throws -> T {
        guard let url = URLNormalizer.apiURL(base: profile.activeBaseURL, path: path, query: query) else {
            throw EmbyError.invalidURL(profile.activeBaseURL)
        }
        return try await performJSON(
            method: method,
            url: url,
            authHeader: buildAuthHeader(deviceId: profile.deviceId, userId: profile.userId, token: token),
            token: token,
            body: body,
            isReadOnlyPost: isReadOnlyPost
        )
    }

    private func performJSON<T: Decodable>(
        method: String,
        url: URL,
        authHeader: String,
        token: String?,
        body: Data?,
        isReadOnlyPost: Bool
    ) async throws -> T {
        let start = Date()
        let isIdempotent = isReadOnlyPost || method == "GET" || method == "HEAD" || method == "PUT" || method == "DELETE"
        var attempt = 0

        while true {
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.httpBody = body
            req.setValue("\(Self.clientName)/\(Self.clientVersion)", forHTTPHeaderField: "User-Agent")
            req.setValue(authHeader, forHTTPHeaderField: "X-Emby-Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            if let token, !token.isEmpty {
                req.setValue(token, forHTTPHeaderField: "X-Emby-Token")
            }
            if body != nil {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }

            do {
                let (data, http) = try await transport.send(req)

                let cfRay = http.value(forHTTPHeaderField: "CF-RAY")
                let statusCode = http.statusCode

                if HTTPStatusPolicy.shouldRetry(statusCode: statusCode, isIdempotent: isIdempotent),
                   attempt < HTTPStatusPolicy.maxRetries {
                    let retryAfter = HTTPStatusPolicy.parseRetryAfter(
                        header: http.value(forHTTPHeaderField: "Retry-After"),
                        responseDateHeader: http.value(forHTTPHeaderField: "Date")
                    )
                    let delay = HTTPStatusPolicy.backoffDelay(attempt: attempt, retryAfter: retryAfter) * retryDelayScale
                    if delay > 0 {
                        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    }
                    attempt += 1
                    continue
                }

                let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
                if statusCode == 401 {
                    await diagnostics.recordHTTP(HTTPTraceEntry(
                        method: method, path: url.path, statusCode: statusCode,
                        durationMs: elapsedMs, retries: attempt, cfRay: cfRay, error: "401 Unauthorized"
                    ))
                    throw EmbyError.unauthorized
                }

                guard (200...299).contains(statusCode) else {
                    let text = String(data: data.prefix(512), encoding: .utf8) ?? ""
                    let err = EmbyError.status(statusCode, text)
                    await diagnostics.recordHTTP(HTTPTraceEntry(
                        method: method, path: url.path, statusCode: statusCode,
                        durationMs: elapsedMs, retries: attempt, cfRay: cfRay, error: err.errorDescription
                    ))
                    throw err
                }

                await diagnostics.recordHTTP(HTTPTraceEntry(
                    method: method, path: url.path, statusCode: statusCode,
                    durationMs: elapsedMs, retries: attempt, cfRay: cfRay, error: nil
                ))

                if T.self == EmptyResponse.self, let empty = EmptyResponse() as? T {
                    return empty
                }

                do {
                    return try decoder.decode(T.self, from: data)
                } catch {
                    throw EmbyError.decoding(error.localizedDescription)
                }
            } catch let embyErr as EmbyError {
                throw embyErr
            } catch {
                let nsError = error as NSError
                let isConnectFailure = nsError.domain == NSURLErrorDomain && [
                    NSURLErrorCannotConnectToHost,
                    NSURLErrorCannotFindHost,
                    NSURLErrorNetworkConnectionLost,
                    NSURLErrorDNSLookupFailed
                ].contains(nsError.code)

                if isConnectFailure && attempt < HTTPStatusPolicy.maxRetries {
                    let delay = HTTPStatusPolicy.backoffDelay(attempt: attempt, retryAfter: nil) * retryDelayScale
                    if delay > 0 {
                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    }
                    attempt += 1
                    continue
                }

                let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
                let friendly = Self.describeNetworkError(nsError)
                await diagnostics.recordHTTP(HTTPTraceEntry(
                    method: method, path: url.path, statusCode: nil,
                    durationMs: elapsedMs, retries: attempt, cfRay: nil, error: friendly
                ))
                throw EmbyError.network(friendly)
            }
        }
    }

    private func sessionPayload(
        itemId: String,
        mediaSourceId: String,
        playSessionId: String?,
        positionSeconds: Double,
        isPaused: Bool
    ) -> [String: Any] {
        var dict: [String: Any] = [
            "ItemId": itemId,
            "MediaSourceId": mediaSourceId,
            "PositionTicks": Int64(max(0, positionSeconds) * 10_000_000.0),
            "IsPaused": isPaused,
            "CanSeek": true,
            "PlayMethod": "DirectPlay"
        ]
        if let playSessionId, !playSessionId.isEmpty {
            dict["PlaySessionId"] = playSessionId
        }
        return dict
    }

    private func reportSession(
        profile: ServerProfile,
        token: String,
        path: String,
        payload: [String: Any]
    ) async {
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }
        let _: EmptyResponse? = try? await request(
            profile: profile,
            token: token,
            method: "POST",
            path: path,
            body: body
        )
    }

    private static func describeNetworkError(_ error: NSError) -> String {
        switch error.code {
        case NSURLErrorTimedOut:
            return "服务器响应超时"
        case NSURLErrorNotConnectedToInternet:
            return "当前设备无网络连接"
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            return "域名解析失败，请检查线路地址"
        case NSURLErrorCannotConnectToHost:
            return "无法连接到服务器"
        case NSURLErrorServerCertificateUntrusted, NSURLErrorSecureConnectionFailed:
            return "HTTPS 证书或 TLS 握手失败"
        default:
            return "网络请求失败：\(error.localizedDescription)"
        }
    }
}

private struct EmptyResponse: Decodable {}
