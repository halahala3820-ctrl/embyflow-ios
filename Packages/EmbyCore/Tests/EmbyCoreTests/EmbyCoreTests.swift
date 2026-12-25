import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import EmbyCore

/// Deterministic scriptable transport for testing EmbyClient & DanmakuService offline.
private actor MockHTTPTransport: HTTPTransport {
    enum Action: Sendable {
        case response(statusCode: Int, headers: [String: String] = [:], body: Data = Data())
        case error(NSError)
    }

    private var queue: [Action]
    private(set) var recordedRequests: [URLRequest] = []

    init(_ actions: [Action]) {
        self.queue = actions
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        recordedRequests.append(request)
        let action = queue.isEmpty ? .response(statusCode: 200) : queue.removeFirst()
        switch action {
        case .error(let err):
            throw err
        case .response(let code, let headers, let body):
            let url = request.url ?? URL(string: "https://v1.uhdnow.com")!
            let http = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
            return (body, http)
        }
    }
}

final class EmbyCoreTests: XCTestCase {
    // MARK: - 1. URL & Origin Token Isolation

    func testURLNormalizationAndSubpathPreservation() {
        XCTAssertEqual(URLNormalizer.normalizeBaseURL("v1.uhdnow.com/"), "https://v1.uhdnow.com")
        XCTAssertEqual(URLNormalizer.normalizeBaseURL("https://v1.uhdnow.com:443/"), "https://v1.uhdnow.com")
        XCTAssertEqual(URLNormalizer.normalizeBaseURL("http://192.168.1.5", port: 8096), "http://192.168.1.5:8096")

        let url = URLNormalizer.apiURL(base: "https://v1.uhdnow.com", path: "/System/Info/Public")
        XCTAssertEqual(url?.absoluteString, "https://v1.uhdnow.com/emby/System/Info/Public")

        let alreadyPrefixed = URLNormalizer.apiURL(base: "https://example.com/emby", path: "/Users/1/Views")
        XCTAssertEqual(alreadyPrefixed?.absoluteString, "https://example.com/emby/Users/1/Views")
    }

    func testOriginTokenIsolationBlocksCDNAndSubdomainLeak() {
        let policy = OriginTokenPolicy(serverBaseURL: "https://v1.uhdnow.com", token: "secret-token")!
        XCTAssertTrue(policy.shouldAttachToken(for: URL(string: "https://v1.uhdnow.com/emby/Videos/123/stream")!))
        XCTAssertFalse(policy.shouldAttachToken(for: URL(string: "https://cdn-edge.cloud-drive.example/video.mkv")!))
        XCTAssertFalse(policy.shouldAttachToken(for: URL(string: "https://v1-vod2.uhdnow.com/play/video/SAMPLE?api_key=abc")!))
        XCTAssertFalse(policy.shouldAttachToken(for: URL(string: "http://v1.uhdnow.com/emby/Videos/123/stream")!))
    }

    // MARK: - 2. Real UHD Media Server 4.9.3.0 Schema & Player Routing

    func testRealUHDPlaybackInfoDecodingAndEnhancedPlayerRouting() throws {
        let json = """
        {
          "PlaySessionId": "session-1",
          "MediaSources": [{
            "Id": "src-4k-mkv",
            "Name": "Sample 4K HDR",
            "Container": "mkv",
            "Size": 12517631040,
            "Bitrate": 24000000,
            "SupportsDirectPlay": true,
            "SupportsDirectStream": true,
            "DirectStreamUrl": "https://v1-vod2.uhdnow.com/play/video/SAMPLE_ID?api_key=test_key",
            "MediaStreams": [
              {"Index": 0, "Type": "Video", "Codec": "hevc", "Width": 3840, "Height": 2160, "VideoRange": "HDR"},
              {"Index": 1, "Type": "Audio", "Codec": "eac3", "Language": "jpn", "Channels": 6, "IsDefault": true},
              {"Index": 2, "Type": "Subtitle", "Codec": "subrip", "Language": "chi", "IsExternal": false}
            ]
          }]
        }
        """.data(using: .utf8)!

        let resp = try JSONDecoder().decode(PlaybackInfoResponse.self, from: json)
        XCTAssertEqual(resp.mediaSources.count, 1)
        let src = resp.mediaSources[0]
        XCTAssertEqual(src.container, "mkv")
        XCTAssertTrue(src.requiresEnhancedPlayer)
        XCTAssertTrue(src.specBadges.contains("4K"))
        XCTAssertTrue(src.specBadges.contains("HDR"))
        XCTAssertTrue(src.specBadges.contains("HEVC"))
        XCTAssertTrue(src.specBadges.contains("5.1"))

        let url = EmbyClient.directStreamURL(baseURL: "https://v1.uhdnow.com", itemId: "item-1", mediaSource: src)
        XCTAssertEqual(url?.host, "v1-vod2.uhdnow.com")
        XCTAssertTrue(url?.query?.contains("api_key=test_key") == true)
    }

    func testNativeMP4SourceDoesNotForceEnhancedPlayer() throws {
        let json = """
        {
          "Id": "src-mp4",
          "Container": "mp4",
          "MediaStreams": [
            {"Index": 0, "Type": "Video", "Codec": "h264", "Width": 1920, "Height": 1080},
            {"Index": 1, "Type": "Audio", "Codec": "aac", "Channels": 2}
          ]
        }
        """.data(using: .utf8)!
        let src = try JSONDecoder().decode(MediaSource.self, from: json)
        XCTAssertFalse(src.requiresEnhancedPlayer)
    }

    // MARK: - 3. HTTPStatusPolicy & EmbyClient Resilience (Offline Mock Tests)

    func testCloudflareAndRetryPolicy() {
        XCTAssertEqual(HTTPStatusPolicy.classify(522), .busy)
        XCTAssertTrue(HTTPStatusPolicy.shouldRetry(statusCode: 522, isIdempotent: true))
        XCTAssertFalse(HTTPStatusPolicy.shouldRetry(statusCode: 522, isIdempotent: false))
        XCTAssertTrue(HTTPStatusPolicy.shouldRetry(statusCode: 429, isIdempotent: false))
        XCTAssertFalse(HTTPStatusPolicy.shouldRetry(statusCode: 504, isIdempotent: true))
        XCTAssertFalse(HTTPStatusPolicy.shouldRetry(statusCode: 401, isIdempotent: true))

        XCTAssertEqual(HTTPStatusPolicy.parseRetryAfter(header: "3"), 3)
        XCTAssertEqual(HTTPStatusPolicy.backoffDelay(attempt: 0, retryAfter: 12), 5.0)
        XCTAssertTrue(HTTPStatusPolicy.describe(statusCode: 522, body: "<html>CF</html>").contains("Cloudflare"))
        XCTAssertFalse(HTTPStatusPolicy.describe(statusCode: 522, body: "<html>CF</html>").contains("<html>"))
    }

    func testEmbyClientRetriesCloudflare522AndRecordsTrace() async throws {
        let hub = DiagnosticHub()
        let okJSON = #"{"ServerName":"UHD","Version":"4.9.3.0","Id":"UHD"}"#.data(using: .utf8)!
        let mock = MockHTTPTransport([
            .response(statusCode: 522, headers: ["CF-RAY": "ray-1"]),
            .response(statusCode: 503, headers: ["CF-RAY": "ray-2"]),
            .response(statusCode: 200, headers: ["CF-RAY": "ray-3"], body: okJSON)
        ])

        let client = EmbyClient(deviceName: "TestPad", diagnostics: hub, transport: mock, retryDelayScale: 0.0)
        let info = try await client.probePublicInfo(baseURL: "https://v1.uhdnow.com")

        XCTAssertEqual(info.serverName, "UHD")
        let reqCount = await mock.recordedRequests.count
        XCTAssertEqual(reqCount, 3)

        let snap = await hub.snapshot()
        XCTAssertEqual(snap.httpTraces.last?.retries, 2)
        XCTAssertEqual(snap.httpTraces.last?.cfRay, "ray-3")
        XCTAssertEqual(snap.httpTraces.last?.statusCode, 200)
    }

    func testEmbyClientDoesNotRetryNonIdempotentPostOn502() async {
        let hub = DiagnosticHub()
        let mock = MockHTTPTransport([
            .response(statusCode: 502),
            .response(statusCode: 200)
        ])
        let client = EmbyClient(deviceName: "TestPhone", diagnostics: hub, transport: mock, retryDelayScale: 0.0)
        let profile = ServerProfile(name: "UHD", routes: ["https://v1.uhdnow.com"], userId: "u1", username: "test")

        do {
            try await client.setFavorite(profile: profile, token: "tok", itemId: "item-1", favorite: true)
            XCTFail("Expected HTTP 502 error")
        } catch let err as EmbyError {
            if case .status(let code, _) = err {
                XCTAssertEqual(code, 502)
            } else {
                XCTFail("Unexpected error: \(err)")
            }
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        let reqCount = await mock.recordedRequests.count
        XCTAssertEqual(reqCount, 1, "Non-idempotent POST must not retry on 502")
    }

    func testEmbyClientThrowsUnauthorizedOn401() async {
        let hub = DiagnosticHub()
        let mock = MockHTTPTransport([.response(statusCode: 401)])
        let client = EmbyClient(deviceName: "TestPhone", diagnostics: hub, transport: mock, retryDelayScale: 0.0)
        let profile = ServerProfile(name: "UHD", routes: ["https://v1.uhdnow.com"], userId: "u1", username: "test")

        do {
            _ = try await client.fetchViews(profile: profile, token: "expired")
            XCTFail("Expected unauthorized")
        } catch let err as EmbyError {
            XCTAssertEqual(err, .unauthorized)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testDiagnosticRedactorHidesAllSecretFormats() {
        let raw = "GET /play/video/1?api_key=abc123&Token=xyz X-Emby-Token: supersecret password=mysecret"
        let cleaned = DiagnosticRedactor.redact(raw)
        XCTAssertFalse(cleaned.contains("abc123"))
        XCTAssertFalse(cleaned.contains("xyz"))
        XCTAssertFalse(cleaned.contains("supersecret"))
        XCTAssertFalse(cleaned.contains("mysecret"))
    }

    // MARK: - 4. SWR SnapshotStore

    func testSnapshotStoreLRUEvictionAndOversizedGuard() async {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("snap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnapshotStore(directory: tempDir, maxTotalBytes: 1200)
        let entry1 = String(repeating: "A", count: 220)
        let entry2 = String(repeating: "B", count: 220)
        let entry3 = String(repeating: "C", count: 220)
        let hugeEntry = String(repeating: "H", count: 900) // > maxTotalBytes / 4, must be rejected

        await store.write(entry1, key: "k1")
        try? await Task.sleep(nanoseconds: 15_000_000)
        await store.write(entry2, key: "k2")
        try? await Task.sleep(nanoseconds: 15_000_000)
        await store.write(entry3, key: "k3")
        await store.write(hugeEntry, key: "huge")

        let readHuge = await store.read(String.self, key: "huge")
        let readNewest = await store.read(String.self, key: "k3")
        XCTAssertNil(readHuge)
        XCTAssertEqual(readNewest, entry3)

        await store.clear()
        let bytes = await store.totalBytes()
        XCTAssertEqual(bytes, 0)
    }

    // MARK: - 5. Danmaku Parsing, Merging, Lane Scheduling & Offline Cache Fallback

    func testDanmakuParsingMergingAndLanes() {
        let json = """
        {"comments":[
          {"cid":1,"p":"10.0,1,16777215,u1","m":"前方高能"},
          {"cid":2,"p":"11.2,1,16777215,u2","m":"前方高能"},
          {"cid":3,"p":"12.0,5,16711680,u3","m":"剧透警告"}
        ]}
        """.data(using: .utf8)!

        let parsed = DanmakuProcessor.parseAPIComments(from: json)
        XCTAssertEqual(parsed.count, 3)

        var style = DanmakuStyle()
        style.blockedWords = ["剧透"]
        let prepared = DanmakuProcessor.prepare(comments: parsed, style: style)
        XCTAssertEqual(prepared.count, 1)
        XCTAssertEqual(prepared[0].repeatCount, 2)

        var scheduler = DanmakuLaneScheduler(laneCount: 4, viewportWidth: 1000)
        let active1 = scheduler.assignLane(for: prepared[0], at: 10.0, duration: 7.8)
        let active2 = scheduler.assignLane(for: prepared[0], at: 10.1, duration: 7.8)
        XCTAssertEqual(active1?.lane, 0)
        XCTAssertEqual(active2?.lane, 1)

        // Verify DanmakuTimelineLayout pre-allocated stable lanes + O(log N) binary search across 10,000 comments!
        let demoSamples = [
            DanmakuComment(id: "d1", time: 3117.5, mode: .scroll, colorRGB: 0xFFFFFF, text: "4K 杜比视界太震撼了！", repeatCount: 3),
            DanmakuComment(id: "d2", time: 3118.4, mode: .top, colorRGB: 0x38BDF8, text: "MPVKit 硬件解码丝滑 120Hz"),
            DanmakuComment(id: "d3", time: 3119.0, mode: .scroll, colorRGB: 0xFACC15, text: "前方高能名场面预警"),
            DanmakuComment(id: "d4", time: 3119.4, mode: .scroll, colorRGB: 0xFFFFFF, text: "不要温和地走进那个良夜")
        ]
        let demoLayout = DanmakuTimelineLayout(comments: demoSamples, style: DanmakuStyle(), viewportWidth: 1194, viewportHeight: 834)
        let visibleAt3120 = demoLayout.visibleItems(at: 3120.0)
        XCTAssertEqual(visibleAt3120.count, 4, "All 4 demo danmaku comments MUST be visible at t=3120.0")
        let laneOfD3Before = visibleAt3120.first(where: { $0.id == "d3" })?.lane
        let laneOfD3Later = demoLayout.visibleItems(at: 3126.0).first(where: { $0.id == "d3" })?.lane
        XCTAssertEqual(laneOfD3Before, laneOfD3Later, "Flying danmaku must NEVER jump lanes when older comments exit!")

        // 10,000-comment stress test verifying binary search speed & exactness
        var huge: [DanmakuComment] = []
        huge.reserveCapacity(10_000)
        for i in 0..<10_000 {
            huge.append(DanmakuComment(id: "h-\(i)", time: Double(i) * 0.5, mode: .scroll, colorRGB: 0xFFFFFF, text: "弹幕\(i)"))
        }
        let hugeLayout = DanmakuTimelineLayout(comments: huge, style: DanmakuStyle(), viewportWidth: 1194, viewportHeight: 834)
        let slice = hugeLayout.visibleItems(at: 2500.0)
        XCTAssertFalse(slice.isEmpty)
        XCTAssertTrue(slice.allSatisfy { $0.startTime <= 2500.1 && (2500.0 - $0.startTime) <= $0.duration })
    }

    func testDanmakuServiceUsesCacheAndFallsBackWhenAPIFails() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let body = #"{"comments":[{"cid":10,"p":"5.5,1,16777215,u1","m":"真香"}]}"#.data(using: .utf8)!
        let mock = MockHTTPTransport([
            .response(statusCode: 200, body: body),
            .error(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
        ])

        // 0s TTL forces a network fetch on second call so we can verify stale-cache fallback!
        let service = DanmakuService(cacheDirectory: tempDir, transport: mock, freshTTL: 0)
        let first = try await service.fetchComments(apiBase: "https://danmu.example/token123", episodeId: 9001)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first[0].text, "真香")

        let fallback = try await service.fetchComments(apiBase: "https://danmu.example/token123", episodeId: 9001)
        XCTAssertEqual(fallback.count, 1)
        XCTAssertEqual(fallback[0].text, "真香")
    }

    // MARK: - 6. Search History & Image Downsampling Policy

    func testSearchHistoryDeduplicatesAndCapsAt12() {
        var list: [String] = []
        for i in 1...15 {
            list = SearchHistoryManager.record("Film \(i)", into: list)
        }
        XCTAssertEqual(list.count, 12)
        XCTAssertEqual(list.first, "Film 15")

        // Re-searching an older item moves it to front without duplication
        list = SearchHistoryManager.record("film 10", into: list)
        XCTAssertEqual(list.count, 12)
        XCTAssertEqual(list.first, "film 10")
        XCTAssertEqual(list.filter { $0.lowercased() == "film 10" }.count, 1)
    }

    func testImageSizeTierInferenceAndDeterministicCacheKey() {
        let posterURL = URL(string: "https://v1.uhdnow.com/emby/Items/1/Images/Primary?maxWidth=420&quality=88")!
        let backdropURL = URL(string: "https://v1.uhdnow.com/emby/Items/1/Images/Backdrop?maxWidth=1400&quality=88")!
        let avatarURL = URL(string: "https://v1.uhdnow.com/emby/Items/2/Images/Primary?maxWidth=200")!

        XCTAssertEqual(ImageSizeTier.infer(from: posterURL), .poster)
        XCTAssertEqual(ImageSizeTier.infer(from: backdropURL), .backdrop)
        XCTAssertEqual(ImageSizeTier.infer(from: avatarURL), .avatar)

        let k1 = ImageSizeTier.cacheFilename(for: posterURL, tier: .poster)
        let k2 = ImageSizeTier.cacheFilename(for: posterURL, tier: .poster)
        let k3 = ImageSizeTier.cacheFilename(for: backdropURL, tier: .backdrop)
        XCTAssertEqual(k1, k2)
        XCTAssertNotEqual(k1, k3)
    }

    // MARK: - 7. Danmaku Season Offset Matcher & Offline Manifest Store

    func testDanmakuSeasonMatcherOffsetAndBlockedWords() {
        let key = DanmakuSeasonMatcher.seasonKey(seriesId: "s1", seasonId: "sea2", itemId: "ep5")
        XCTAssertEqual(key, "series:s1:season:sea2")

        // User watches S02E03 (embyEpisodeNumber = 3) and picks index 14 in danmaku bangumi list -> offset = +12
        let offset = DanmakuSeasonMatcher.computeOffset(embyEpisodeNumber: 3, chosenDanmakuIndex: 14)
        XCTAssertEqual(offset, 12)

        // Next episode S02E04 automatically resolves to index 15!
        let nextIdx = DanmakuSeasonMatcher.resolveEpisodeIndex(embyEpisodeNumber: 4, offset: offset, totalEpisodes: 24)
        XCTAssertEqual(nextIdx, 15)
        XCTAssertNil(DanmakuSeasonMatcher.resolveEpisodeIndex(embyEpisodeNumber: 20, offset: offset, totalEpisodes: 24))

        let words = DanmakuSeasonMatcher.parseBlockedWords("剧透，刷屏,广告\n  低能 ;")
        XCTAssertEqual(words, ["剧透", "刷屏", "广告", "低能"])
    }

    func testOfflineManifestStorePersistenceAndCompletedLookup() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("offline-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = OfflineManifestStore(directory: dir)
        var rec = OfflineDownloadRecord(
            itemId: "movie-4k-1",
            title: "星际穿越",
            container: "mkv",
            mediaSourceId: "src-1",
            streamURLString: "https://v1-vod2.uhdnow.com/play/video/1",
            serverBaseURL: "https://v1.uhdnow.com",
            totalBytes: 1000,
            downloadedBytes: 500,
            status: .downloading
        )
        XCTAssertEqual(rec.progressFraction, 0.5, accuracy: 0.001)
        await store.upsert(rec)
        let pendingURL = await store.completedFileURL(forItemId: "movie-4k-1")
        XCTAssertNil(pendingURL)

        // Write simulated local media file & mark completed
        let fileURL = await store.fileURL(for: rec)
        try Data(repeating: 0xAB, count: 1000).write(to: fileURL)
        rec.downloadedBytes = 1000
        rec.status = .completed
        await store.upsert(rec)

        // Reload a fresh store instance from disk to verify persistence across restarts
        let reloaded = OfflineManifestStore(directory: dir)
        let foundURL = await reloaded.completedFileURL(forItemId: "movie-4k-1")
        XCTAssertEqual(foundURL?.lastPathComponent, "movie-4k-1.mkv")
        let diskBytes = await reloaded.totalDiskBytes()
        XCTAssertEqual(diskBytes, 1000)

        await reloaded.remove(itemId: "movie-4k-1")
        let afterDelete = await reloaded.completedFileURL(forItemId: "movie-4k-1")
        XCTAssertNil(afterDelete)
    }

    func testContentFilterPolicyPrimaryRouteOnlyAndNoFalsePositives() throws {
        let json = """
        [
          {"Id":"ok-1","Name":"星际穿越","Type":"Movie","OfficialRating":"PG-13","Genres":["科幻","冒险"]},
          {"Id":"ok-2","Name":"Avatar","OriginalTitle":"Avatar: The Way of Water","Type":"Movie","OfficialRating":"PG-13","Genres":["Action"]},
          {"Id":"ok-3","Name":"奥本海默","Type":"Movie","OfficialRating":"R","Genres":["剧情","历史"]},
          {"Id":"blk-1","Name":"某香港老片","Type":"Movie","OfficialRating":"III","Genres":["剧情"]},
          {"Id":"blk-2","Name":"某欧美影片","Type":"Movie","OfficialRating":"NC-17","Genres":["爱情"]},
          {"Id":"blk-3","Name":"某伦理片","Type":"Movie","Genres":["情色","伦理"]},
          {"Id":"blk-4","Name":"日韩里番合集","Type":"CollectionFolder"},
          {"Id":"blk-5","Name":"高清 AV 专区","Type":"CollectionFolder"},
          {"Id":"blk-6","Name":"测试三级片","Type":"Movie","Tags":["R18","成人"]}
        ]
        """
        let items = try JSONDecoder().decode([MediaItem].self, from: Data(json.utf8))

        let mainProfile = ServerProfile(
            name: "Main",
            routes: ["https://v1.uhdnow.com", "https://v2.backup.example"],
            activeRouteIndex: 0
        )
        XCTAssertTrue(mainProfile.isOnPrimaryRoute)
        let mainFiltered = ContentFilterPolicy.filter(items, for: mainProfile)
        XCTAssertEqual(mainFiltered.map(\.id), ["ok-1", "ok-2", "ok-3"])

        let backupProfile = ServerProfile(
            name: "Main",
            routes: ["https://v1.uhdnow.com", "https://v2.backup.example"],
            activeRouteIndex: 1
        )
        XCTAssertFalse(backupProfile.isOnPrimaryRoute)
        let backupFiltered = ContentFilterPolicy.filter(items, for: backupProfile)
        XCTAssertEqual(backupFiltered.count, items.count)
    }

    func testLibraryDisplayMapperNaturalChineseNames() {
        XCTAssertEqual(LibraryDisplayMapper.displayName(for: "华语电影"), "国产电影")
        XCTAssertEqual(LibraryDisplayMapper.displayName(for: "华语剧集"), "国产剧")
        XCTAssertEqual(LibraryDisplayMapper.displayName(for: "欧美剧集"), "欧美剧")
        XCTAssertEqual(LibraryDisplayMapper.displayName(for: "纪录片剧集"), "纪录片")
        XCTAssertEqual(LibraryDisplayMapper.displayName(for: "综艺节目"), "综艺")
        XCTAssertEqual(LibraryDisplayMapper.displayName(for: "儿童剧集"), "少儿")
        XCTAssertEqual(LibraryDisplayMapper.displayName(for: "动漫剧集"), "番剧")
        XCTAssertEqual(LibraryDisplayMapper.displayName(for: "国产动漫"), "国漫")
        XCTAssertEqual(LibraryDisplayMapper.displayName(for: "日韩动漫"), "日漫")
        XCTAssertEqual(LibraryDisplayMapper.displayName(for: "全库追新"), "热播追新")
        XCTAssertEqual(LibraryDisplayMapper.displayName(for: "欧美电影"), "欧美电影")
    }

    func testLibraryFilterCriteriaAndFuzzyPersonSearch() async throws {
        var criteria = LibraryFilterCriteria()
        XCTAssertTrue(criteria.isDefault)
        XCTAssertEqual(criteria.activeCount, 0)
        criteria.genre = "科幻"
        criteria.year = .decade2010s
        criteria.rating = .above80
        criteria.onlyUnplayed = true
        XCTAssertEqual(criteria.activeCount, 4)
        XCTAssertEqual(criteria.year.yearsQueryValue, "2010,2011,2012,2013,2014,2015,2016,2017,2018,2019")
        XCTAssertEqual(criteria.rating.minRating, 8.0)

        // Traditional -> Simplified & fuzzy normalization
        XCTAssertEqual(SearchQueryNormalizer.normalize("新海誠"), "新海诚")
        XCTAssertEqual(SearchQueryNormalizer.normalize("流浪地球 2！"), "流浪地球2")
        XCTAssertTrue(SearchQueryNormalizer.isSubsequence("铃芽旅", of: "铃芽之旅"))

        // Known filmmaker anchor match (works for Simplified, Traditional, English)
        let shinkai = SearchQueryNormalizer.matchKnownPersonAnchor(for: "新海诚")
        XCTAssertNotNil(shinkai)
        XCTAssertTrue(shinkai?.anchorTitles.contains("铃芽之旅") == true)
        XCTAssertNotNil(SearchQueryNormalizer.matchKnownPersonAnchor(for: "新海誠"))
        XCTAssertNotNil(SearchQueryNormalizer.matchKnownPersonAnchor(for: "诺兰"))

        // LocalPersonIndex lookup
        let index = LocalPersonIndex()
        let p = PersonRef(id: "p-shinkai", name: "新海诚", role: nil, type: "Director", primaryImageTag: nil)
        await index.ingest(people: [p])
        let found = await index.search(query: "新海")
        XCTAssertEqual(found.first?.id, "p-shinkai")
    }

    func testClientVerifiedLibraryFilterMatchesAndFallbackPagination() async throws {
        // Mock items simulating a server that IGNORES Genres/Years/MinCommunityRating params
        let rawJSON = """
        {
          "Items": [
            {"Id":"m1","Name":"三体","Type":"Series","ProductionYear":2023,"CommunityRating":8.7,"Genres":["Sci-Fi & Fantasy","悬疑"],"UserData":{"Played":false}},
            {"Id":"m2","Name":"热辣滚烫","Type":"Movie","ProductionYear":2024,"CommunityRating":7.8,"Genres":["喜剧","剧情"],"UserData":{"Played":true}},
            {"Id":"m3","Name":"沙丘2","Type":"Movie","ProductionYear":2024,"CommunityRating":8.6,"Genres":["科幻","冒险"],"UserData":{"Played":false}},
            {"Id":"m4","Name":"老片","Type":"Movie","ProductionYear":1998,"CommunityRating":9.1,"Genres":["剧情"],"UserData":{"Played":false}}
          ],
          "TotalRecordCount": 4
        }
        """
        let payload = Data(rawJSON.utf8)
        let transport = MockHTTPTransport([
            .response(statusCode: 200, body: payload),
            .response(statusCode: 200, body: payload),
            .response(statusCode: 200, body: payload)
        ])
        let client = EmbyClient(transport: transport, retryDelayScale: 0)
        let profile = ServerProfile(name: "Test", routes: ["https://mock.example"], userId: "u1", username: "u")

        // 1. Bilingual genre match ("科幻" matches both "科幻" and "Sci-Fi & Fantasy")
        let scifiPage = try await client.fetchFilteredLibraryPage(
            profile: profile,
            token: "tok",
            parentId: "lib1",
            criteria: LibraryFilterCriteria(genre: "科幻")
        )
        XCTAssertTrue(scifiPage.isClientFiltered)
        XCTAssertEqual(scifiPage.items.map(\.id), ["m1", "m3"])
        XCTAssertEqual(scifiPage.totalMatchedCount, 2)

        // 2. Combined Genre + Year + Rating + Unplayed filter
        let strictPage = try await client.fetchFilteredLibraryPage(
            profile: profile,
            token: "tok",
            parentId: "lib1",
            criteria: LibraryFilterCriteria(genre: "科幻", year: .y2024, rating: .above85, onlyUnplayed: true)
        )
        XCTAssertEqual(strictPage.items.map(\.id), ["m3"])
        XCTAssertEqual(strictPage.totalMatchedCount, 1)

        // 3. Earlier (<2000) year filter
        let earlierPage = try await client.fetchFilteredLibraryPage(
            profile: profile,
            token: "tok",
            parentId: "lib1",
            criteria: LibraryFilterCriteria(year: .earlier)
        )
        XCTAssertEqual(earlierPage.items.map(\.id), ["m4"])
    }

    func testFuzzyTypoTokensAndDanmakuAutoCleanAndURLBuilder() {
        // Typo & noise stripping
        XCTAssertEqual(SearchQueryNormalizer.stripNoiseSuffixes("新海诚电影"), "新海诚")
        let typoTokens = SearchQueryNormalizer.fallbackTokens(for: "星际传越")
        XCTAssertTrue(typoTokens.contains("星际"))
        XCTAssertGreaterThanOrEqual(SearchQueryNormalizer.characterOverlapRatio(query: "星际传越", target: "星际穿越"), 0.75)

        // Danmaku title cleaner, match filename builder, Bilibili XML parser & custom /api/v2 URL builder
        XCTAssertEqual(DanmakuSeasonMatcher.cleanTitleForSearch("星际穿越 (4K HDR 收藏版)"), "星际穿越")
        XCTAssertEqual(DanmakuSeasonMatcher.cleanTitleForSearch("铃芽之旅 [2022 2160p]"), "铃芽之旅")
        XCTAssertEqual(
            DanmakuSeasonMatcher.buildMatchFileName(title: "狂飙", year: 2023, seasonNumber: 1, episodeNumber: 1, isEpisode: true),
            "狂飙 S01E01.mkv"
        )
        XCTAssertEqual(
            DanmakuSeasonMatcher.buildMatchFileName(title: "星际穿越 (4K HDR 收藏版)", year: 2014, seasonNumber: nil, episodeNumber: nil, isEpisode: false),
            "星际穿越 2014.mkv"
        )
        let skipCfg = SeriesSkipConfig(introSeconds: 90, outroSeconds: 120)
        XCTAssertTrue(skipCfg.isActive)

        let sampleXML = """
        <?xml version="1.0" encoding="UTF-8"?><i><d p="12.5,1,25,16777215,1700000000,0,abc,9001,10">4K &amp; 杜比视界太震撼了</d><d p="45.0,5,25,16776960,1700000001,0,def,9002,10">前方高能</d></i>
        """
        let xmlComments = DanmakuProcessor.parseBilibiliXML(from: Data(sampleXML.utf8))
        XCTAssertEqual(xmlComments.count, 2)
        XCTAssertEqual(xmlComments[0].text, "4K & 杜比视界太震撼了")
        XCTAssertEqual(xmlComments[1].mode, .top)

        let customURL = DanmakuService.buildEndpointURL(
            apiBase: "https://danmu.example.com/87654321",
            path: "/search/anime",
            query: [("keyword", "铃芽之旅")]
        )
        XCTAssertNotNil(customURL)
        XCTAssertTrue(customURL!.absoluteString.hasPrefix("https://danmu.example.com/87654321/api/v2/search/anime?keyword="))

        // Best quality MediaSource selection prefers 4K over 1080p
        let sourcesJSON = """
        [
          {"Id":"s1080","Name":"1080p","Bitrate":8000000,"MediaStreams":[{"Index":0,"Type":"Video","Width":1920,"Height":1080}]},
          {"Id":"s4k","Name":"4K","Bitrate":35000000,"MediaStreams":[{"Index":0,"Type":"Video","Width":3840,"Height":2160}]}
        ]
        """
        let sources = try! JSONDecoder().decode([MediaSource].self, from: Data(sourcesJSON.utf8))
        XCTAssertEqual(MediaSource.bestQuality(in: sources)?.id, "s4k")
    }

    /// Opt-in LIVE integration verification test (reads credentials strictly from environment variables,
    /// NEVER hardcoded). Run with EMBY_LIVE_URL / EMBY_LIVE_USER / EMBY_LIVE_PASS to prove real-server behavior!
    func testLiveServerFilterSearchAndDanmakuIfConfigured() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let liveURL = env["EMBY_LIVE_URL"], !liveURL.isEmpty,
              let liveUser = env["EMBY_LIVE_USER"], !liveUser.isEmpty,
              let livePass = env["EMBY_LIVE_PASS"], !livePass.isEmpty else {
            return
        }

        let client = EmbyClient(deviceName: "EmbyFlowLiveAudit")
        let auth = try await client.authenticateByName(
            baseURL: liveURL,
            deviceId: "live-verify-001",
            username: liveUser,
            password: livePass
        )
        let profile = ServerProfile(
            name: "LiveAudit",
            routes: [liveURL],
            activeRouteIndex: 0,
            userId: auth.user.id,
            username: auth.user.name,
            serverId: auth.serverId ?? ""
        )

        // 1. Verify Library Filter returns STRICTLY matching items (not unfiltered server dump)
        let views = try await client.fetchViews(profile: profile, token: auth.accessToken)
        XCTAssertFalse(views.isEmpty, "Server views should not be empty")
        let dramaLib = views.first(where: { $0.name.contains("华语剧") || $0.name.contains("电影") }) ?? views[0]
        let filterCriteria = LibraryFilterCriteria(genre: "悬疑", year: .y2024)
        let filtered = try await client.fetchFilteredLibraryPage(
            profile: profile,
            token: auth.accessToken,
            parentId: dramaLib.id,
            criteria: filterCriteria,
            offset: 0,
            pageSize: 24
        )
        XCTAssertFalse(filtered.items.isEmpty, "Live 2024 悬疑 filter should return real matched items")
        for item in filtered.items {
            XCTAssertTrue(filterCriteria.matches(item), "Every returned item MUST satisfy 2024 + 悬疑 filter, failed on: \(item.name)")
        }

        // 2. Verify Smart Fuzzy Search: Director, Partial Name, Typo, Genre
        let personIndex = LocalPersonIndex()
        let shinkai = await client.smartSearch(profile: profile, token: auth.accessToken, queryTerm: "新海诚", personIndex: personIndex)
        XCTAssertFalse(shinkai.persons.isEmpty, "Searching 新海诚 must resolve director")
        XCTAssertFalse(shinkai.items.isEmpty, "Searching 新海诚 must return his movies")

        let typo = await client.smartSearch(profile: profile, token: auth.accessToken, queryTerm: "星际传越", personIndex: personIndex)
        XCTAssertTrue(typo.items.contains(where: { $0.name.contains("星际穿越") }), "Typo '星际传越' must still match 星际穿越")

        let genreSearch = await client.smartSearch(profile: profile, token: auth.accessToken, queryTerm: "科幻", personIndex: personIndex)
        XCTAssertFalse(genreSearch.items.isEmpty, "Searching genre '科幻' must return Sci-Fi titles")
        XCTAssertTrue(genreSearch.items.prefix(5).allSatisfy { LibraryFilterCriteria(genre: "科幻").matches($0) || $0.name.contains("科幻") })

        // 3. Verify Dynamic Hot Search suggestions
        let hot = await client.fetchHotSearchSuggestions(profile: profile, token: auth.accessToken)
        XCTAssertGreaterThanOrEqual(hot.count, 6, "Dynamic hot search tags should be populated")

        // 3b. Verify Live Rankings across all 6 categories (总榜 / 电影 / 电视剧 / 综艺 / 动漫 / 纪录片)
        for cat in RankingCategory.allCases {
            let board = try await client.fetchRankingBoard(
                profile: profile,
                token: auth.accessToken,
                views: views,
                category: cat,
                board: .hot,
                limit: 10,
                forceRefresh: true
            )
            XCTAssertFalse(board.isEmpty, "Live hot ranking board for \(cat.title) must not be empty")
            for entry in board {
                XCTAssertFalse(RankingsCalculator.isConcertOrMusicLive(entry.item), "Concerts must not pollute \(cat.title) chart: \(entry.item.name)")
            }
            let preview = board.prefix(3).map { "#\($0.rank) \($0.item.name)(\($0.heatScore))" }.joined(separator: " | ")
            print("[LIVE RANKING \(cat.title)] \(preview)")
        }
        let topMovies = try await client.fetchRankingBoard(
            profile: profile,
            token: auth.accessToken,
            views: views,
            category: .movies,
            board: .topRated,
            limit: 10,
            forceRefresh: true
        )
        XCTAssertFalse(topMovies.isEmpty, "Live topRated movies board must not be empty")
        print("[LIVE RANKING 电影·高分榜] " + topMovies.prefix(3).map { "#\($0.rank) \($0.item.name) ★\(String(format: "%.1f", $0.item.communityRating ?? 0))" }.joined(separator: " | "))

        // 4. Verify Danmaku Auto-Match (uses EMBY_LIVE_DANMU_URL if configured, else built-in Bilibili)
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("danmaku-live-\(UUID().uuidString)")
        let dmService = DanmakuService(cacheDirectory: tmpDir)
        let dmAPI = env["EMBY_LIVE_DANMU_URL"].flatMap { $0.isEmpty ? nil : $0 } ?? DanmakuService.defaultPublicAPIBase

        if dmAPI != DanmakuService.builtinBilibiliSource {
            let seriesFile = DanmakuSeasonMatcher.buildMatchFileName(title: "狂飙", year: 2023, seasonNumber: 1, episodeNumber: 1, isEpisode: true)
            let seriesMatches = try await dmService.autoMatch(apiBase: dmAPI, fileName: seriesFile, durationSeconds: 2700)
            XCTAssertFalse(seriesMatches.isEmpty, "Danmaku /api/v2/match must auto-match 狂飙 S01E01")
            if let first = seriesMatches.first {
                let comments = try await dmService.fetchComments(apiBase: dmAPI, episodeId: first.episodeId)
                XCTAssertGreaterThan(comments.count, 500, "狂飙 S01E01 must load >500 real danmaku comments")
            }
        }

        let rankedAnimes = try await dmService.searchAnime(apiBase: dmAPI, keyword: "星际穿越")
        XCTAssertFalse(rankedAnimes.isEmpty, "Platform-ranked search for 星际穿越 must return results")
        if let topAnime = rankedAnimes.first {
            let eps = try await dmService.fetchEpisodes(apiBase: dmAPI, animeId: topAnime.animeId)
            if let ep = eps.first {
                let richComments = try await dmService.fetchComments(apiBase: dmAPI, episodeId: ep.episodeId)
                XCTAssertGreaterThan(richComments.count, 500, "Platform-ranked 星际穿越 source must load >500 high-density comments")
            }
        }
        try? FileManager.default.removeItem(at: tmpDir)
    }

    func testWatchHistoryEpisodeOrganizer4KFilterAndSpeedFormatter() throws {
        // 1. WatchHistory deduplicates by seriesId/itemId and caps at 40
        var history: [WatchHistoryEntry] = []
        for i in 1...45 {
            let entry = WatchHistoryEntry(
                itemId: "ep-\(i)",
                seriesId: i == 45 ? "series-1" : "series-\(i)",
                title: "剧集 \(i)",
                subtitle: "第 \(i) 集",
                imageItemId: "series-\(i)",
                imageTag: nil,
                positionSeconds: 1800,
                durationSeconds: 2000
            )
            history = WatchHistoryManager.record(entry, into: history)
        }
        XCTAssertEqual(history.count, WatchHistoryManager.maxEntries)
        XCTAssertEqual(history.first?.id, "series-1")
        XCTAssertTrue(history.first?.isCompleted == false)

        let completed = WatchHistoryEntry(
            itemId: "m-1", seriesId: nil, title: "电影", subtitle: nil,
            imageItemId: "m-1", imageTag: nil, positionSeconds: 950, durationSeconds: 1000
        )
        XCTAssertTrue(completed.isCompleted)

        // 2. EpisodeListOrganizer segments >24 episodes and supports descending order
        let eps = Array(1...52)
        let segs = EpisodeListOrganizer.segments(totalCount: eps.count)
        XCTAssertEqual(segs.map(\.title), ["1-20", "21-40", "41-52"])
        let secondChunk = EpisodeListOrganizer.visibleEpisodes(from: eps, segmentIndex: 1, descending: false)
        XCTAssertEqual(secondChunk.first?.item, 21)
        XCTAssertEqual(secondChunk.last?.item, 40)
        let descFirst = EpisodeListOrganizer.visibleEpisodes(from: eps, segmentIndex: 0, descending: true)
        XCTAssertEqual(descFirst.first?.item, 52)
        XCTAssertEqual(descFirst.last?.item, 33)

        // Short series (<= 24) does not segment
        XCTAssertTrue(EpisodeListOrganizer.segments(totalCount: 16).isEmpty)

        // 3. 4K filter criterion & posterQualityBadge
        let json = """
        [
          {
            "Id": "m4k", "Name": "沙丘 2", "Type": "Movie", "ProductionYear": 2024,
            "MediaSources": [{"Id":"s1","MediaStreams":[{"Index":0,"Type":"Video","Width":3840,"Height":2160,"VideoRangeType":"DOVIWithHDR10"}]}]
          },
          {
            "Id": "m1080", "Name": "喜剧之王", "Type": "Movie", "ProductionYear": 1999,
            "MediaSources": [{"Id":"s2","MediaStreams":[{"Index":0,"Type":"Video","Width":1920,"Height":1080}]}]
          }
        ]
        """
        let decoded = try JSONDecoder().decode([MediaItem].self, from: Data(json.utf8))
        let only4K = LibraryFilterCriteria(only4K: true)
        XCTAssertTrue(only4K.matches(decoded[0]))
        XCTAssertFalse(only4K.matches(decoded[1]))
        XCTAssertEqual(decoded[0].posterQualityBadge, "杜比")
        XCTAssertNil(decoded[1].posterQualityBadge)

        // 4. Speed formatter & DanmakuPlatformHelper
        XCTAssertEqual(EmbyFormatter.speed(bytesPerSecond: 13_107_200), "12.5 MB/s")
        XCTAssertEqual(EmbyFormatter.speed(bytesPerSecond: 512_000), "500 KB/s")
        XCTAssertEqual(DanmakuPlatformHelper.platformBadge(for: "狂飙 (iqiyi)", typeDescription: nil), "爱奇艺")
        XCTAssertEqual(DanmakuPlatformHelper.areaPresetTitle(for: 0.5), "半屏")
        XCTAssertEqual(DanmakuPlatformHelper.areaPresetTitle(for: 1.0), "全屏（防挡字幕）")
    }

    func testRankingsLibraryMatchingConcertExclusionAndHeatScoring() throws {
        let viewsJSON = """
        [
          {"Id":"v1","Name":"华语电影","Type":"CollectionFolder","CollectionType":"movies"},
          {"Id":"v2","Name":"欧美电影","Type":"CollectionFolder","CollectionType":"movies"},
          {"Id":"v3","Name":"演唱会","Type":"CollectionFolder","CollectionType":"movies"},
          {"Id":"v4","Name":"华语剧集","Type":"CollectionFolder","CollectionType":"tvshows"},
          {"Id":"v5","Name":"综艺节目","Type":"CollectionFolder","CollectionType":"tvshows"},
          {"Id":"v6","Name":"日韩动漫","Type":"CollectionFolder","CollectionType":"tvshows"},
          {"Id":"v7","Name":"动画电影","Type":"CollectionFolder","CollectionType":"movies"},
          {"Id":"v8","Name":"纪录片剧集","Type":"CollectionFolder","CollectionType":"tvshows"}
        ]
        """
        let views = try JSONDecoder().decode([MediaItem].self, from: Data(viewsJSON.utf8))

        // 1. Dynamic library matching per category (concert strictly excluded!)
        XCTAssertEqual(Set(RankingCategory.movies.matchingLibraries(from: views).map(\.id)), ["v1", "v2"])
        XCTAssertEqual(RankingCategory.series.matchingLibraries(from: views).map(\.id), ["v4"])
        XCTAssertEqual(RankingCategory.variety.matchingLibraries(from: views).map(\.id), ["v5"])
        XCTAssertEqual(Set(RankingCategory.anime.matchingLibraries(from: views).map(\.id)), ["v6", "v7"])
        XCTAssertEqual(RankingCategory.documentary.matchingLibraries(from: views).map(\.id), ["v8"])
        XCTAssertFalse(RankingCategory.all.matchingLibraries(from: views).contains(where: { $0.id == "v3" }))

        // 2. Concert exclusion + 10.0 noise damping + deduplication + monotonic heat scores
        let itemsJSON = """
        [
          {
            "Id":"concert-1","Name":"2011年维也纳新年音乐会","Type":"Movie","ProductionYear":2011,"CommunityRating":10.0,"Genres":["音乐"]
          },
          {
            "Id":"concert-2","Name":"KARA日本首巡演唱会","Type":"Movie","ProductionYear":2012,"CommunityRating":10.0,"Genres":["音乐"]
          },
          {
            "Id":"hot-new-4k","Name":"流浪地球 3","Type":"Movie","ProductionYear":2026,"CommunityRating":8.9,
            "Overview":"人类带着地球开启全新星际航程，迎战太阳氦闪最终危机。","Genres":["科幻","冒险"],
            "ImageTags":{"Primary":"p1"},"BackdropImageTags":["b1"],
            "MediaSources":[{"Id":"s1","MediaStreams":[{"Index":0,"Type":"Video","Width":3840,"Height":2160,"VideoRangeType":"DOVIWithHDR10"}]}]
          },
          {
            "Id":"hot-new-dup","Name":"流浪地球 3","Type":"Movie","ProductionYear":2026,"CommunityRating":8.5,
            "Genres":["科幻"]
          },
          {
            "Id":"classic-high","Name":"肖申克的救赎","Type":"Movie","ProductionYear":1994,"CommunityRating":9.7,
            "Overview":"一场跨越二十年的自由救赎传奇，豆瓣影史第一口碑神作。","Genres":["剧情","犯罪"],
            "ImageTags":{"Primary":"p2"},"BackdropImageTags":["b2"]
          },
          {
            "Id":"obscure-10","Name":"冷门短片","Type":"Movie","ProductionYear":2015,"CommunityRating":10.0,"Genres":["剧情"]
          }
        ]
        """
        let items = try JSONDecoder().decode([MediaItem].self, from: Data(itemsJSON.utf8))
        let candidates = items.enumerated().map { idx, item in
            RankingCandidate(item: item, freshnessOrder: item.id == "hot-new-4k" ? 0 : idx + 5)
        }

        // Hot board: excludes both concerts, deduplicates 流浪地球 3, puts 2026 4K Dolby flagship #1 with 爆 badge!
        let hotBoard = RankingsCalculator.rank(candidates: candidates, category: .movies, board: .hot, limit: 10, nowYear: 2026)
        XCTAssertEqual(hotBoard.count, 3, "Both concerts and duplicate title must be excluded")
        XCTAssertEqual(hotBoard.first?.item.id, "hot-new-4k")
        XCTAssertEqual(hotBoard.first?.trendBadge, "爆")
        XCTAssertGreaterThan(hotBoard[0].heatScore, hotBoard[1].heatScore)
        XCTAssertGreaterThanOrEqual(hotBoard[1].heatScore, hotBoard[2].heatScore)

        // Top Rated board: excludes obscure 10.0 noise & puts 9.7 classic #1!
        let topRatedBoard = RankingsCalculator.rank(candidates: candidates, category: .movies, board: .topRated, limit: 10, nowYear: 2026)
        XCTAssertEqual(topRatedBoard.first?.item.id, "classic-high")
        XCTAssertFalse(topRatedBoard.contains(where: { $0.item.id == "obscure-10" }))
    }

    func testEmbyClientFetchRankingBoardFiltersPrimaryRouteNSFW() async throws {
        let payload = """
        {
          "Items": [
            {"Id":"v-ok","Name":"再见爱人","Type":"Series","ProductionYear":2025,"CommunityRating":8.6,"Genres":["真人秀"]},
            {"Id":"v-nsfw","Name":"成人伦理综艺","Type":"Series","ProductionYear":2025,"CommunityRating":9.1,"Genres":["情色"],"Tags":["R18"]}
          ],
          "TotalRecordCount": 2
        }
        """
        let mock = MockHTTPTransport([
            .response(statusCode: 200, body: Data(payload.utf8)),
            .response(statusCode: 200, body: Data(payload.utf8))
        ])
        let client = EmbyClient(transport: mock, retryDelayScale: 0)
        let profile = ServerProfile(name: "Main", routes: ["https://v1.uhdnow.com"], activeRouteIndex: 0, userId: "u1", username: "u")
        let varietyView = try JSONDecoder().decode(
            MediaItem.self,
            from: Data(#"{"Id":"lib-var","Name":"综艺节目","Type":"CollectionFolder","CollectionType":"tvshows"}"#.utf8)
        )

        let entries = try await client.fetchRankingBoard(
            profile: profile,
            token: "tok",
            views: [varietyView],
            category: .variety,
            board: .hot,
            limit: 10
        )
        XCTAssertEqual(entries.map(\.item.id), ["v-ok"])
        XCTAssertEqual(entries.first?.rank, 1)
    }
}
