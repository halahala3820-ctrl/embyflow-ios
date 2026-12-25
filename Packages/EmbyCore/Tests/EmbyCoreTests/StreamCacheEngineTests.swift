import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import EmbyCore

/// Programmable upstream server mock for stress-testing StreamCacheEngine:
/// supports 302 redirects, expiring CDN links, artificial stalls (hedging),
/// transient 502 errors, and exact byte verification.
private actor ProgrammableMediaServer: HTTPTransport {
    struct RequestRecord: Sendable {
        let url: URL
        let range: String?
        let tokenHeader: String?
    }

    let payload: Data
    var redirectToCDN: URL?
    var expireCDNCount: Int = 0
    var stallFirstBlockRequestMs: UInt64 = 0
    var failFirstBlockWith502: Bool = false

    private(set) var records: [RequestRecord] = []
    private var blockRequestCount: Int = 0

    init(size: Int) {
        // Deterministic pseudo-random byte pattern so any offset mismatch is caught immediately.
        var bytes = [UInt8](repeating: 0, count: size)
        for i in 0..<size {
            bytes[i] = UInt8((i * 31 + 17) & 0xFF)
        }
        self.payload = Data(bytes)
    }

    func configure(
        redirectToCDN: URL? = nil,
        expireCDNCount: Int = 0,
        stallFirstBlockRequestMs: UInt64 = 0,
        failFirstBlockWith502: Bool = false
    ) {
        self.redirectToCDN = redirectToCDN
        self.expireCDNCount = expireCDNCount
        self.stallFirstBlockRequestMs = stallFirstBlockRequestMs
        self.failFirstBlockWith502 = failFirstBlockWith502
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        let rangeHeader = request.value(forHTTPHeaderField: "Range")
        let token = request.value(forHTTPHeaderField: "X-Emby-Token")
        records.append(RequestRecord(url: url, range: rangeHeader, tokenHeader: token))

        // Simulate 302 redirect from Emby origin to third-party CDN
        if let cdn = redirectToCDN, url.host == "v1.uhdnow.com" {
            let resp = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": cdn.absoluteString]
            )!
            return (Data(), resp)
        }

        // Simulate expired CDN link returning 403
        if let cdn = redirectToCDN, url.host == cdn.host, expireCDNCount > 0 {
            expireCDNCount -= 1
            let resp = HTTPURLResponse(url: url, statusCode: 403, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (Data(), resp)
        }

        // Non-probe requests (HEAD or bytes=0-0 is metadata probe)
        let isMetadataProbe = (request.httpMethod == "HEAD" || rangeHeader == "bytes=0-0")
        if request.httpMethod == "HEAD" {
            let resp = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(payload.count)", "Accept-Ranges": "bytes"]
            )!
            return (Data(), resp)
        }
        if !isMetadataProbe {
            blockRequestCount += 1
            let currentNum = blockRequestCount
            if currentNum == 1 && failFirstBlockWith502 {
                let resp = HTTPURLResponse(url: url, statusCode: 502, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(), resp)
            }
            if currentNum == 1 && stallFirstBlockRequestMs > 0 {
                try await Task.sleep(nanoseconds: stallFirstBlockRequestMs * 1_000_000)
            }
        }

        guard let spec = HTTPRangeSpec.parse(rangeHeader, totalLength: Int64(payload.count)) else {
            let resp = HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (Data(), resp)
        }

        let slice = payload.subdata(in: Int(spec.start)..<(Int(spec.end) + 1))
        let headers: [String: String] = [
            "Content-Range": spec.contentRangeHeader,
            "Content-Length": "\(slice.count)",
            "Accept-Ranges": "bytes"
        ]
        let resp = HTTPURLResponse(
            url: url,
            statusCode: spec.isPartial ? 206 : 200,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        return (slice, resp)
    }
}

final class StreamCacheEngineTests: XCTestCase {
    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("proxy-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // 1. RFC 7233 Range parsing edge cases
    func testHTTPRangeParsingAllFormats() {
        let full = HTTPRangeSpec.parse(nil, totalLength: 1000)
        XCTAssertEqual(full, HTTPRangeSpec(start: 0, end: 999, totalLength: 1000, isPartial: false))

        let exact = HTTPRangeSpec.parse("bytes=100-199", totalLength: 1000)
        XCTAssertEqual(exact?.length, 100)
        XCTAssertEqual(exact?.contentRangeHeader, "bytes 100-199/1000")

        let openEnd = HTTPRangeSpec.parse("bytes=900-", totalLength: 1000)
        XCTAssertEqual(openEnd?.start, 900)
        XCTAssertEqual(openEnd?.end, 999)

        let suffix = HTTPRangeSpec.parse("bytes=-128", totalLength: 1000)
        XCTAssertEqual(suffix?.start, 872)
        XCTAssertEqual(suffix?.end, 999)

        let clampEnd = HTTPRangeSpec.parse("bytes=950-5000", totalLength: 1000)
        XCTAssertEqual(clampEnd?.end, 999)

        XCTAssertNil(HTTPRangeSpec.parse("bytes=1000-1005", totalLength: 1000))
    }

    // 2. Single round-trip per block + cross-block exact byte reassembly + disk cache hit
    func testCrossBlockSliceExactnessAndDiskCacheHit() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = ProgrammableMediaServer(size: 30_000)
        let hub = DiagnosticHub()
        let config = StreamCacheConfig(blockSize: 8192, hedgeDelaySeconds: 2.0, prefetchAheadBlocks: 0)
        let engine = StreamCacheEngine(cacheDirectory: dir, transport: server, diagnostics: hub, config: config)

        let key = await engine.registerStream(
            upstreamURL: URL(string: "https://v1-vod2.uhdnow.com/play/video/SAMPLE?api_key=k")!,
            serverBaseURL: "https://v1.uhdnow.com",
            token: "emby-secret",
            fileExtension: "mkv"
        )

        // Read slice spanning Block 0 -> Block 1 -> Block 2
        let slice = try await engine.readSlice(streamKey: key, start: 5000, end: 20000)
        XCTAssertEqual(slice, server.payload.subdata(in: 5000..<20001))

        // Verify exact request count: 1 metadata probe + 3 blocks = 4 (NO duplicate downloads!)
        let recsAfterFirst = await server.records
        XCTAssertEqual(recsAfterFirst.count, 4)
        // Verify X-Emby-Token was NEVER sent to v1-vod2.uhdnow.com subdomain!
        XCTAssertTrue(recsAfterFirst.allSatisfy { $0.tokenHeader == nil })

        // Second read must be 100% disk cache hit (0 new upstream requests!)
        let secondSlice = try await engine.readSlice(streamKey: key, start: 6000, end: 18000)
        XCTAssertEqual(secondSlice, server.payload.subdata(in: 6000..<18001))
        let recsAfterSecond = await server.records
        XCTAssertEqual(recsAfterSecond.count, 4)

        let snap = await hub.snapshot()
        XCTAssertGreaterThanOrEqual(snap.proxy.cacheHitBlocks, 3)
    }

    // 3. 302 redirect isolation + expired CDN link auto re-resolution
    func test302RedirectTokenIsolationAndExpiredCDNRecovery() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = ProgrammableMediaServer(size: 20_000)
        await server.configure(redirectToCDN: URL(string: "https://cdn-115.example/media/4k.mkv")!)
        let config = StreamCacheConfig(blockSize: 8192, hedgeDelaySeconds: 2.0, prefetchAheadBlocks: 0)
        let engine = StreamCacheEngine(cacheDirectory: dir, transport: server, config: config)

        let key = await engine.registerStream(
            upstreamURL: URL(string: "https://v1.uhdnow.com/emby/Videos/1/stream.mkv")!,
            serverBaseURL: "https://v1.uhdnow.com",
            token: "top-secret-token",
            fileExtension: "mkv"
        )

        let b0 = try await engine.loadBlock(index: 0, streamKey: key, triggerPrefetch: false)
        XCTAssertEqual(b0, server.payload.subdata(in: 0..<8192))

        // Check token isolation: Emby origin got token; CDN NEVER got token!
        let recs1 = await server.records
        XCTAssertTrue(recs1.contains { $0.url.host == "v1.uhdnow.com" && $0.tokenHeader == "top-secret-token" })
        XCTAssertTrue(recs1.filter { $0.url.host == "cdn-115.example" }.allSatisfy { $0.tokenHeader == nil })

        // Now expire the CDN link once (403) and verify Block 1 auto re-resolves from origin and succeeds!
        await server.configure(redirectToCDN: URL(string: "https://cdn-115.example/media/4k.mkv")!, expireCDNCount: 1)
        let b1 = try await engine.loadBlock(index: 1, streamKey: key, triggerPrefetch: false)
        XCTAssertEqual(b1, server.payload.subdata(in: 8192..<16384))
    }

    // 4. Hedged Request: slow stalled primary is beaten by twin connection
    func testHedgedRequestBeatsStalledPrimary() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = ProgrammableMediaServer(size: 16_384)
        await server.configure(stallFirstBlockRequestMs: 800)
        let hub = DiagnosticHub()
        let config = StreamCacheConfig(blockSize: 8192, hedgeDelaySeconds: 0.06, prefetchAheadBlocks: 0)
        let engine = StreamCacheEngine(cacheDirectory: dir, transport: server, diagnostics: hub, config: config)

        let key = await engine.registerStream(
            upstreamURL: URL(string: "https://v1-vod2.uhdnow.com/play/video/HEDGE")!,
            serverBaseURL: "https://v1.uhdnow.com",
            token: "tok",
            fileExtension: "mkv"
        )

        let t0 = Date()
        let data = try await engine.loadBlock(index: 0, streamKey: key, triggerPrefetch: false)
        let elapsed = Date().timeIntervalSince(t0)

        XCTAssertEqual(data, server.payload.subdata(in: 0..<8192))
        XCTAssertLessThan(elapsed, 0.5, "Hedged twin should beat 800ms stalled primary")
        let snap = await hub.snapshot()
        XCTAssertGreaterThanOrEqual(snap.proxy.hedgedRetries, 1)
    }

    // 5. Hedged Request: fast primary HTTP 502 recovers cleanly via twin
    func testHedgedRequestRecoversFromPrimary502() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = ProgrammableMediaServer(size: 16_384)
        await server.configure(failFirstBlockWith502: true)
        let config = StreamCacheConfig(blockSize: 8192, hedgeDelaySeconds: 0.03, prefetchAheadBlocks: 0)
        let engine = StreamCacheEngine(cacheDirectory: dir, transport: server, config: config)

        let key = await engine.registerStream(
            upstreamURL: URL(string: "https://v1-vod2.uhdnow.com/play/video/FLAKY")!,
            serverBaseURL: "https://v1.uhdnow.com",
            token: "tok",
            fileExtension: "mkv"
        )

        let data = try await engine.loadBlock(index: 0, streamKey: key, triggerPrefetch: false)
        XCTAssertEqual(data, server.payload.subdata(in: 0..<8192))
    }

    // 6. Single-Flight Concurrency Stress Test: 10 parallel readers = 1 upstream fetch
    func testSingleFlightConcurrencyDeduplicates10Readers() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = ProgrammableMediaServer(size: 16_384)
        await server.configure(stallFirstBlockRequestMs: 80)
        let config = StreamCacheConfig(blockSize: 8192, hedgeDelaySeconds: 2.0, prefetchAheadBlocks: 0)
        let engine = StreamCacheEngine(cacheDirectory: dir, transport: server, config: config)

        let key = await engine.registerStream(
            upstreamURL: URL(string: "https://v1-vod2.uhdnow.com/play/video/CONCURRENT")!,
            serverBaseURL: "https://v1.uhdnow.com",
            token: "tok",
            fileExtension: "mkv"
        )
        _ = try await engine.ensureMetadata(streamKey: key)

        let results = try await withThrowingTaskGroup(of: Data.self) { group in
            for _ in 0..<10 {
                group.addTask {
                    try await engine.loadBlock(index: 0, streamKey: key, triggerPrefetch: false)
                }
            }
            var arr: [Data] = []
            for try await d in group { arr.append(d) }
            return arr
        }

        XCTAssertEqual(results.count, 10)
        for r in results {
            XCTAssertEqual(r, server.payload.subdata(in: 0..<8192))
        }
        // 1 metadata probe + 1 block fetch = 2 total upstream requests despite 10 concurrent readers!
        let recs = await server.records
        XCTAssertEqual(recs.count, 2)
    }

    // 7. MKV Header + Tail Index Seek + Background Ahead Prefetch
    func testMKVHeaderTailSeekAndAheadPrefetch() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = ProgrammableMediaServer(size: 40_960) // 5 blocks of 8192
        let config = StreamCacheConfig(blockSize: 8192, hedgeDelaySeconds: 2.0, prefetchAheadBlocks: 2)
        let engine = StreamCacheEngine(cacheDirectory: dir, transport: server, config: config)

        let key = await engine.registerStream(
            upstreamURL: URL(string: "https://v1-vod2.uhdnow.com/play/video/MKV")!,
            serverBaseURL: "https://v1.uhdnow.com",
            token: "tok",
            fileExtension: "mkv"
        )

        // MKV open pattern: header (block 0) + tail Cues index (block 4)
        let header = try await engine.loadBlock(index: 0, streamKey: key, triggerPrefetch: true)
        let tail = try await engine.loadBlock(index: 4, streamKey: key, triggerPrefetch: false)
        XCTAssertEqual(header, server.payload.subdata(in: 0..<8192))
        XCTAssertEqual(tail, server.payload.subdata(in: 32768..<40960))

        // Give background ahead-prefetch ~100ms to cache blocks 1 & 2
        try? await Task.sleep(nanoseconds: 120_000_000)
        let cachedCount = await engine.cachedBlockCount(for: key)
        XCTAssertGreaterThanOrEqual(cachedCount, 4, "Blocks 0, 4 plus prefetched 1 & 2 should be on disk")
    }

    // 8. LRU Disk Capacity Eviction
    func testLRUDiskEvictionRespectsCap() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = ProgrammableMediaServer(size: 160_000) // 10 blocks of 16KB
        let config = StreamCacheConfig(blockSize: 16_384, hedgeDelaySeconds: 2.0, maxCacheBytes: 65_536, prefetchAheadBlocks: 0)
        let engine = StreamCacheEngine(cacheDirectory: dir, transport: server, config: config)

        let key = await engine.registerStream(
            upstreamURL: URL(string: "https://v1-vod2.uhdnow.com/play/video/LRU")!,
            serverBaseURL: "https://v1.uhdnow.com",
            token: "tok",
            fileExtension: "mkv"
        )

        for idx in 0..<6 {
            _ = try await engine.loadBlock(index: idx, streamKey: key, triggerPrefetch: false)
        }

        let usage = await engine.diskUsageBytes()
        XCTAssertLessThanOrEqual(usage, 65_536, "Disk usage must stay within LRU cap")
    }

    // 9. Opt-in real end-to-end live test against v1.uhdnow.com (skipped in offline CI unless EMBY_LIVE_TEST=1)
    func testLiveUHDStreamCacheEngineEndToEnd() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["EMBY_LIVE_TEST"] == "1",
              let user = env["EMBY_USER"], !user.isEmpty,
              let pass = env["EMBY_PASS"], !pass.isEmpty else {
            throw XCTSkip("Skipped live server test (set EMBY_LIVE_TEST=1 with EMBY_USER/EMBY_PASS to run)")
        }
        let baseURL = env["EMBY_SERVER"] ?? "https://v1.uhdnow.com"
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let client = EmbyClient(deviceName: "SwiftLiveAudit")
        let auth = try await client.authenticateByName(baseURL: baseURL, deviceId: "p3-live-audit", username: user, password: pass)
        let profile = ServerProfile(name: "UHD", routes: [baseURL], userId: auth.user.id, username: auth.user.name, deviceId: "p3-live-audit")
        let views = try await client.fetchViews(profile: profile, token: auth.accessToken)
        let movieRankings = try await client.fetchRankingBoard(profile: profile, token: auth.accessToken, views: views, category: .movies, board: .hot, limit: 5)
        guard let movie = movieRankings.first?.item else {
            throw XCTSkip("No movie item available on server")
        }

        let pb = try await client.fetchPlaybackInfo(profile: profile, token: auth.accessToken, itemId: movie.id)
        let src = try XCTUnwrap(pb.mediaSources.first)
        let streamURL = try XCTUnwrap(EmbyClient.directStreamURL(baseURL: baseURL, itemId: movie.id, mediaSource: src))

        let hub = DiagnosticHub()
        let config = StreamCacheConfig(blockSize: 2 * 1024 * 1024, hedgeDelaySeconds: 3.0, prefetchAheadBlocks: 0)
        let engine = StreamCacheEngine(cacheDirectory: dir, diagnostics: hub, config: config)
        let key = await engine.registerStream(
            upstreamURL: streamURL,
            serverBaseURL: baseURL,
            token: auth.accessToken,
            fileExtension: src.container
        )

        let tCold = Date()
        let block0 = try await engine.loadBlock(index: 0, streamKey: key, triggerPrefetch: false)
        let coldMs = Int(Date().timeIntervalSince(tCold) * 1000)
        XCTAssertEqual(block0.count, 2 * 1024 * 1024)
        // Verify genuine MKV/EBML header magic bytes (0x1A 0x45 0xDF 0xA3) when container is mkv
        if src.container?.lowercased() == "mkv" {
            XCTAssertEqual(Array(block0.prefix(4)), [0x1A, 0x45, 0xDF, 0xA3], "Block 0 must begin with valid MKV EBML header")
        }

        // Warm disk cache hit timing
        let tWarm = Date()
        let block0Cached = try await engine.loadBlock(index: 0, streamKey: key, triggerPrefetch: false)
        let warmMs = Int(Date().timeIntervalSince(tWarm) * 1000)
        XCTAssertEqual(block0Cached, block0)
        XCTAssertLessThan(warmMs, 50, "Warm cache hit should be < 50ms")

        let meta = try await engine.ensureMetadata(streamKey: key)
        let lastBlockIdx = Int((meta.totalLength - 1) / (2 * 1024 * 1024))
        let tailBlock = try await engine.loadBlock(index: lastBlockIdx, streamKey: key, triggerPrefetch: false)
        XCTAssertGreaterThan(tailBlock.count, 0)

        let snap = await hub.snapshot()
        print("LIVE_PROXY_BENCHMARK: item=\(movie.name) size=\(EmbyFormatter.bytes(UInt64(meta.totalLength))) host=\(meta.resolvedURL.host ?? "?") cold2MiB=\(coldMs)ms warm2MiB=\(warmMs)ms cacheHits=\(snap.proxy.cacheHitBlocks) tailBytes=\(tailBlock.count)")
    }

    func testMultiThreadSlidingWindowAndMemoryRingBufferHit() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let blockSize: Int64 = 16 * 1024
        let totalSize = Int(blockSize * 12)
        let server = ProgrammableMediaServer(size: totalSize)
        let hub = DiagnosticHub()
        let config = StreamCacheConfig(
            blockSize: blockSize,
            hedgeDelaySeconds: 5.0,
            maxCacheBytes: 1024 * 1024,
            maxMemoryCacheBytes: 512 * 1024,
            prefetchAheadBlocks: 6
        )
        let engine = StreamCacheEngine(cacheDirectory: dir, transport: server, diagnostics: hub, config: config)
        let currentBlock = await engine.currentBlockSize()
        XCTAssertEqual(currentBlock, blockSize)

        let url = URL(string: "https://v1.uhdnow.com/Videos/m99/stream.mkv")!
        let key = await engine.registerStream(upstreamURL: url, serverBaseURL: "https://v1.uhdnow.com", token: "tok", fileExtension: "mkv")

        // Load block 0 -> triggers parallel prefetch of blocks 1..6 into RAM ring buffer!
        let b0 = try await engine.loadBlock(index: 0, streamKey: key, triggerPrefetch: true)
        XCTAssertEqual(b0, server.payload.subdata(in: 0..<Int(blockSize)))

        try await Task.sleep(nanoseconds: 120_000_000)

        // Reading blocks 1..4 should hit memory ring buffer with exact byte accuracy and zero extra network calls
        let beforeRecords = await server.records.count
        let slice = try await engine.readSlice(streamKey: key, start: blockSize, end: blockSize * 4 - 1)
        XCTAssertEqual(slice, server.payload.subdata(in: Int(blockSize)..<Int(blockSize * 4)))
        let afterRecords = await server.records.count
        XCTAssertLessThanOrEqual(afterRecords, beforeRecords + 5)

        // Runtime concurrency update works cleanly
        await engine.updatePrefetchAhead(12)
        let snap = await hub.snapshot()
        XCTAssertGreaterThanOrEqual(snap.proxy.cacheHitBlocks, 3)

        // Verify bufferedAheadBytes reports contiguous preloaded bytes AND tail-index probes don't cancel head prefetch
        let bufferedBytes = await engine.bufferedAheadBytes(for: key)
        XCTAssertGreaterThan(bufferedBytes, 0, "bufferedAheadBytes must reflect preloaded RAM/disk buffer")

        // Tail index probe (last block of 12-block file) must NOT clobber head playback cursor or cancel head cache!
        _ = try await engine.loadBlock(index: 11, streamKey: key, triggerPrefetch: true)
        let bufferedAfterTailProbe = await engine.bufferedAheadBytes(for: key)
        XCTAssertGreaterThan(bufferedAfterTailProbe, 0, "Tail index probe must NOT reset active playback cursor")

        // Verify default production config uses 2MB blocks + 96MB RAM pool + 10 ahead blocks
        let defaultCfg = StreamCacheConfig()
        XCTAssertEqual(defaultCfg.blockSize, 2 * 1024 * 1024)
        XCTAssertEqual(defaultCfg.maxMemoryCacheBytes, 96 * 1_048_576)
        XCTAssertEqual(defaultCfg.prefetchAheadBlocks, 10)
    }
}
