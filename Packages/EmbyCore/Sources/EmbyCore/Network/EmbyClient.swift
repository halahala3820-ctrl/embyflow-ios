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

    public func fetchLibraryItems(
        profile: ServerProfile,
        token: String,
        parentId: String,
        startIndex: Int = 0,
        limit: Int = 48,
        sortBy: String = "DateCreated",
        sortOrder: String = "Descending",
        onlyUnplayed: Bool = false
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
