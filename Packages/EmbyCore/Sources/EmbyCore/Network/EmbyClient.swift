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
                ("Limit", "100"),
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
        let normalizedQ = SearchQueryNormalizer.normalize(simpQuery)
        if collectedItems.count < 5, SearchQueryNormalizer.commonChineseGenres.contains(simpQuery) {
            if let page: ItemsPage = try? await request(
                profile: profile,
                token: token,
                method: "GET",
                path: "/Users/\(profile.userId)/Items",
                query: [
                    ("Recursive", "true"),
                    ("IncludeItemTypes", "Movie,Series"),
                    ("Genres", simpQuery),
                    ("SortBy", "CommunityRating"),
                    ("SortOrder", "Descending"),
                    ("Limit", "30"),
                    ("Fields", Self.listFields)
                ]
            ) {
                collectedItems.append(contentsOf: ContentFilterPolicy.filter(page.items, for: profile))
                if hintText == nil { hintText = "按「\(simpQuery)」类型为你推荐高分影片" }
            }
        }

        // Layer 3b: Fuzzy sub-token fallback if results are still sparse (< 4 items)
        if collectedItems.count < 4 {
            let fallbacks = SearchQueryNormalizer.fallbackTokens(for: simpQuery)
            for tokenStr in fallbacks.prefix(2) {
                if let page = try? await searchItems(profile: profile, token: token, queryTerm: tokenStr, limit: 25) {
                    let matching = page.items.filter { item in
                        let normName = SearchQueryNormalizer.normalize(item.name)
                        let normOrig = SearchQueryNormalizer.normalize(item.originalTitle ?? "")
                        return normName.contains(SearchQueryNormalizer.normalize(tokenStr))
                            || SearchQueryNormalizer.isSubsequence(normalizedQ, of: normName)
                            || (!normOrig.isEmpty && normOrig.contains(SearchQueryNormalizer.normalize(tokenStr)))
                    }
                    collectedItems.append(contentsOf: matching)
                }
                if collectedItems.count >= 12 { break }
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
