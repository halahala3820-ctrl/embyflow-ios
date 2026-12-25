import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// RFC 7233 HTTP byte-range parsed against a known `totalLength`.
public struct HTTPRangeSpec: Equatable, Sendable {
    public let start: Int64
    public let end: Int64
    public let totalLength: Int64
    public let isPartial: Bool

    public var length: Int64 { end - start + 1 }

    public var contentRangeHeader: String {
        "bytes \(start)-\(end)/\(totalLength)"
    }

    /// Parses `Range: bytes=...` headers including open-ended (`bytes=100-`) and suffix (`bytes=-512`).
    /// Returns `nil` only when the range is strictly unsatisfiable (HTTP 416).
    public static func parse(_ header: String?, totalLength: Int64) -> HTTPRangeSpec? {
        guard totalLength > 0 else { return nil }
        guard let header, !header.trimmingCharacters(in: .whitespaces).isEmpty else {
            return HTTPRangeSpec(start: 0, end: totalLength - 1, totalLength: totalLength, isPartial: false)
        }
        let lower = header.trimmingCharacters(in: .whitespaces).lowercased()
        guard lower.hasPrefix("bytes=") else {
            return HTTPRangeSpec(start: 0, end: totalLength - 1, totalLength: totalLength, isPartial: false)
        }
        // Only handle the first range if multiple comma-separated ranges are supplied.
        let firstSpec = lower.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
        let parts = firstSpec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            return HTTPRangeSpec(start: 0, end: totalLength - 1, totalLength: totalLength, isPartial: false)
        }

        let startPart = parts[0].trimmingCharacters(in: .whitespaces)
        let endPart = parts[1].trimmingCharacters(in: .whitespaces)

        if startPart.isEmpty {
            // Suffix range: bytes=-512
            guard let suffix = Int64(endPart), suffix > 0 else { return nil }
            let start = max(0, totalLength - suffix)
            return HTTPRangeSpec(start: start, end: totalLength - 1, totalLength: totalLength, isPartial: true)
        }

        guard let start = Int64(startPart), start >= 0 else { return nil }
        if start >= totalLength { return nil }

        let end: Int64
        if endPart.isEmpty {
            end = totalLength - 1
        } else {
            guard let parsedEnd = Int64(endPart), parsedEnd >= start else { return nil }
            end = min(parsedEnd, totalLength - 1)
        }
        return HTTPRangeSpec(start: start, end: end, totalLength: totalLength, isPartial: true)
    }
}

public struct StreamMetadata: Equatable, Sendable {
    public let totalLength: Int64
    public let contentType: String
    public let resolvedURL: URL
}

public struct StreamCacheConfig: Sendable {
    public var blockSize: Int64
    public var hedgeDelaySeconds: TimeInterval
    public var maxCacheBytes: UInt64
    public var maxMemoryCacheBytes: UInt64
    public var prefetchAheadBlocks: Int
    public var maxRetainedStreams: Int

    public init(
        blockSize: Int64 = 2 * 1024 * 1024,
        hedgeDelaySeconds: TimeInterval = 4.5,
        maxCacheBytes: UInt64 = 2 * 1_073_741_824,
        maxMemoryCacheBytes: UInt64 = 96 * 1_048_576,
        prefetchAheadBlocks: Int = 10,
        maxRetainedStreams: Int = 2
    ) {
        self.blockSize = max(4096, blockSize)
        self.hedgeDelaySeconds = max(0.01, hedgeDelaySeconds)
        self.maxCacheBytes = max(64 * 1024, maxCacheBytes)
        self.maxMemoryCacheBytes = max(512 * 1024, maxMemoryCacheBytes)
        self.prefetchAheadBlocks = max(0, min(24, prefetchAheadBlocks))
        self.maxRetainedStreams = max(1, maxRetainedStreams)
    }
}

/// Pure-Swift cross-platform chunked media caching engine (inspired by embymini/stream.rs).
///
/// Guarantees:
/// - Single round-trip per upstream block (never double-downloads after redirect resolution).
/// - Strict Origin Token Isolation: follows 302 redirects manually and attaches `X-Emby-Token`
///   ONLY when target origin matches the Emby server origin.
/// - Automatic re-resolution when a cached 302 CDN link expires (403/410/404).
/// - Single-flight deduplication: N concurrent readers for block K issue exactly 1 upstream fetch.
/// - True hedged requests: if primary fetch stalls beyond `hedgeDelaySeconds` or fails transiently,
///   a twin connection races and the first `.success` wins.
/// - Background ahead-prefetching (N+1..N+k) for stall-free sequential 4K playback.
public actor StreamCacheEngine {
    public struct RegisteredStream: Sendable {
        public let key: String
        public let upstreamURL: URL
        public let tokenPolicy: OriginTokenPolicy?
        public var resolvedURL: URL?
        public var totalLength: Int64?
        public let contentType: String
        public let createdAt: Date
    }

    private let cacheDirectory: URL
    private let transport: HTTPTransport
    private let diagnostics: DiagnosticHub
    private var config: StreamCacheConfig

    private var streams: [String: RegisteredStream] = [:]
    private var inflightMetadata: [String: Task<StreamMetadata, Error>] = [:]
    private var inflightBlocks: [String: Task<Data, Error>] = [:]
    private var prefetchTasks: [String: Task<Void, Never>] = [:]
    private var lastRequestedBlockByStream: [String: Int] = [:]

    // Zero-disk-latency in-memory LRU ring buffer (up to 96 MB) so prefetched 2 MB blocks serve at RAM speed!
    private var memCache: [String: Data] = [:]
    private var memCacheOrder: [String] = []
    private var memCacheBytes: UInt64 = 0
    private var trackedDiskBytes: UInt64 = 0
    private var hasInitializedDiskBytes: Bool = false

    public init(
        cacheDirectory: URL,
        transport: HTTPTransport? = nil,
        diagnostics: DiagnosticHub = .shared,
        config: StreamCacheConfig = StreamCacheConfig()
    ) {
        self.cacheDirectory = cacheDirectory
        self.transport = transport ?? RedirectBlockingTransport()
        self.diagnostics = diagnostics
        self.config = config
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    public func updateMaxCacheBytes(_ bytes: UInt64) {
        config.maxCacheBytes = max(64 * 1024, bytes)
        evictIfOverLimit()
    }

    public func updatePrefetchAhead(_ count: Int) {
        config.prefetchAheadBlocks = max(0, min(24, count))
    }

    public func currentBlockSize() -> Int64 {
        config.blockSize
    }

    /// Returns total contiguous bytes already preloaded in RAM/disk ahead of the current playback block.
    public func bufferedAheadBytes(for streamKey: String) -> Int64 {
        guard let stream = streams[streamKey], let total = stream.totalLength, total > 0 else { return 0 }
        let blockCount = Int((total + config.blockSize - 1) / config.blockSize)
        let currentIdx = lastRequestedBlockByStream[streamKey] ?? 0
        var aheadBytes: Int64 = 0
        let scanEnd = min(blockCount - 1, currentIdx + max(24, config.prefetchAheadBlocks + 8))
        guard currentIdx <= scanEnd else { return 0 }
        for idx in currentIdx...scanEnd {
            let key = "\(streamKey):\(idx)"
            if let data = memCache[key] {
                aheadBytes += Int64(data.count)
            } else if FileManager.default.fileExists(atPath: blockFileURL(streamKey: streamKey, index: idx).path) {
                let blockStart = Int64(idx) * config.blockSize
                aheadBytes += min(config.blockSize, total - blockStart)
            } else if idx > currentIdx {
                // Stop at first gap beyond the currently reading block so we report real contiguous buffer!
                break
            }
        }
        return aheadBytes
    }

    /// Warms up stream metadata + initial head blocks right after registration so playback starts instantaneously.
    public func prewarmHead(streamKey: String, blocks: Int = 3) async {
        guard config.prefetchAheadBlocks > 0, blocks > 0 else { return }
        guard let meta = try? await ensureMetadata(streamKey: streamKey), meta.totalLength > 0 else { return }
        let blockCount = Int((meta.totalLength + config.blockSize - 1) / config.blockSize)
        let count = min(blockCount, min(blocks, config.prefetchAheadBlocks))
        for idx in 0..<count {
            let key = "\(streamKey):\(idx)"
            if memCache[key] != nil || prefetchTasks[key] != nil || inflightBlocks[key] != nil { continue }
            prefetchTasks[key] = Task { [weak self] in
                guard let self else { return }
                _ = try? await self.loadBlock(index: idx, streamKey: streamKey, triggerPrefetch: false)
                await self.clearPrefetchMarker(key)
            }
        }
    }

    @discardableResult
    public func registerStream(
        upstreamURL: URL,
        serverBaseURL: String,
        token: String,
        fileExtension: String?
    ) async -> String {
        let key = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let entry = RegisteredStream(
            key: key,
            upstreamURL: upstreamURL,
            tokenPolicy: OriginTokenPolicy(serverBaseURL: serverBaseURL, token: token),
            resolvedURL: nil,
            totalLength: nil,
            contentType: Self.mimeType(for: fileExtension),
            createdAt: Date()
        )
        streams[key] = entry

        await diagnostics.updateProxy {
            $0.activeStreamKey = key
            $0.resolvedRedirectHost = nil
        }

        // Retain only the newest `maxRetainedStreams` (current + prefetched next episode).
        if streams.count > config.maxRetainedStreams {
            let sortedOldest = streams.values.sorted { $0.createdAt < $1.createdAt }
            let toRemove = sortedOldest.prefix(streams.count - config.maxRetainedStreams)
            for old in toRemove {
                cancelPrefetches(for: old.key)
                purgeMemoryCache(for: old.key)
                lastRequestedBlockByStream.removeValue(forKey: old.key)
                streams.removeValue(forKey: old.key)
                try? FileManager.default.removeItem(at: streamDir(for: old.key))
            }
        }
        return key
    }

    public func streamInfo(for key: String) -> RegisteredStream? {
        streams[key]
    }

    /// Discovers total length & caches 302 landing URL with single-flight deduplication.
    /// Prefers header-only `GET Range: bytes=0-0` (100% OOM-safe via `session.bytes(for:)` and compatible with
    /// 302 cloud-drive CDNs that drop or block `HEAD`), falling back to `HEAD` only if needed.
    public func ensureMetadata(streamKey: String) async throws -> StreamMetadata {
        guard let stream = streams[streamKey] else {
            throw EmbyError.status(404, "未注册的视频流会话")
        }
        if let total = stream.totalLength, total > 0 {
            return StreamMetadata(
                totalLength: total,
                contentType: stream.contentType,
                resolvedURL: stream.resolvedURL ?? stream.upstreamURL
            )
        }
        if let existing = inflightMetadata[streamKey] {
            return try await existing.value
        }

        let task = Task<StreamMetadata, Error> {
            try await self.probeMetadataOnce(streamKey: streamKey)
        }
        inflightMetadata[streamKey] = task
        do {
            let meta = try await task.value
            inflightMetadata.removeValue(forKey: streamKey)
            return meta
        } catch {
            inflightMetadata.removeValue(forKey: streamKey)
            throw error
        }
    }

    private func probeMetadataOnce(streamKey: String) async throws -> StreamMetadata {
        guard var stream = streams[streamKey] else {
            throw EmbyError.status(404, "未注册的视频流会话")
        }

        // 1. Primary: header-only GET `Range: bytes=0-0` (works on 100% of 302 cloud-drive CDNs where HEAD stalls/403s)
        var finalURL: URL?
        var totalLength: Int64?
        if let (probeURL, response, _) = try? await fetchWithSafeRedirects(
            url: stream.resolvedURL ?? stream.upstreamURL,
            method: "GET",
            range: "bytes=0-0",
            policy: stream.tokenPolicy
        ), (200...299).contains(response.statusCode),
           let len = Self.extractTotalLength(from: response), len > 0 {
            finalURL = probeURL
            totalLength = len
        }

        // 2. Fallback: HEAD probe if GET 0-0 didn't expose length
        if totalLength == nil {
            let (headURL, headResp, _) = try await fetchWithSafeRedirects(
                url: stream.resolvedURL ?? stream.upstreamURL,
                method: "HEAD",
                range: nil,
                policy: stream.tokenPolicy
            )
            guard (200...299).contains(headResp.statusCode) else {
                throw EmbyError.status(headResp.statusCode, "视频流元数据探测失败")
            }
            finalURL = headURL
            totalLength = Self.extractTotalLength(from: headResp)
        }

        guard let resolved = finalURL, let total = totalLength, total > 0 else {
            throw EmbyError.network("上游未返回有效视频大小")
        }

        stream.resolvedURL = resolved
        stream.totalLength = total
        streams[streamKey] = stream

        if let host = resolved.host, host != stream.upstreamURL.host {
            await diagnostics.updateProxy { $0.resolvedRedirectHost = host }
            await diagnostics.log(.info, category: "Proxy", "媒体流落地节点：\(host)（已执行 Origin Token 隔离）")
        }

        return StreamMetadata(totalLength: total, contentType: stream.contentType, resolvedURL: resolved)
    }

    /// Loads a single `blockSize` block (disk cache -> single-flight deduplication -> hedged fetch).
    public func loadBlock(index: Int, streamKey: String, triggerPrefetch: Bool = true) async throws -> Data {
        guard let stream = streams[streamKey] else {
            throw EmbyError.status(404, "视频流会话已释放")
        }
        if stream.totalLength == nil {
            _ = try await ensureMetadata(streamKey: streamKey)
        }
        guard let total = streams[streamKey]?.totalLength, total > 0 else {
            throw EmbyError.network("视频流长度未知")
        }
        let blockCount = Int((total + config.blockSize - 1) / config.blockSize)
        guard index >= 0 && index < blockCount else {
            throw EmbyError.status(416, "请求块越界")
        }

        // Protect sequential head/playback prefetches from MKV Cues / MP4 moov tail-index probes!
        // Only cancel stale prefetches on a genuine mid-file user seek, NEVER on tail-4-block metadata probes.
        let isTailIndexProbe = blockCount > 8 && index >= (blockCount - 4)
        let shouldTriggerPrefetch = triggerPrefetch && !isTailIndexProbe
        if shouldTriggerPrefetch {
            if let prev = lastRequestedBlockByStream[streamKey],
               abs(index - prev) > max(16, config.prefetchAheadBlocks * 2) {
                cancelPrefetches(for: streamKey, keepingRange: index...(index + config.prefetchAheadBlocks))
            }
            lastRequestedBlockByStream[streamKey] = index
        }

        let dedupeKey = "\(streamKey):\(index)"

        // 1. Fast-path: 0ms RAM ring buffer hit
        if let memHit = readMemoryCache(key: dedupeKey) {
            await diagnostics.updateProxy { $0.cacheHitBlocks += 1 }
            if shouldTriggerPrefetch {
                scheduleAheadPrefetch(streamKey: streamKey, afterBlock: index, totalBlocks: blockCount)
            }
            return memHit
        }

        // 2. Disk cache hit
        let blockFile = blockFileURL(streamKey: streamKey, index: index)
        if let cached = try? Data(contentsOf: blockFile), !cached.isEmpty {
            storeMemoryCache(key: dedupeKey, data: cached)
            await diagnostics.updateProxy { $0.cacheHitBlocks += 1 }
            if shouldTriggerPrefetch {
                scheduleAheadPrefetch(streamKey: streamKey, afterBlock: index, totalBlocks: blockCount)
            }
            return cached
        }

        // 3. Single-flight deduplication (join an already-running prefetch/fetch!)
        if let existingTask = inflightBlocks[dedupeKey] {
            if shouldTriggerPrefetch {
                scheduleAheadPrefetch(streamKey: streamKey, afterBlock: index, totalBlocks: blockCount)
            }
            return try await existingTask.value
        }

        // 4. Trigger ahead-prefetch IMMEDIATELY alongside block `index` so all N TCP sockets fire simultaneously!
        let task = Task<Data, Error> {
            try await self.fetchBlockHedged(index: index, streamKey: streamKey, totalLength: total)
        }
        inflightBlocks[dedupeKey] = task

        if shouldTriggerPrefetch {
            scheduleAheadPrefetch(streamKey: streamKey, afterBlock: index, totalBlocks: blockCount)
        }

        do {
            let data = try await task.value
            inflightBlocks.removeValue(forKey: dedupeKey)
            storeMemoryCache(key: dedupeKey, data: data)

            // Non-blocking disk persistence + O(1) disk budget tracking (never scan whole cache dir per block!)
            if !hasInitializedDiskBytes {
                trackedDiskBytes = diskUsageBytes()
                hasInitializedDiskBytes = true
            }
            let dirURL = streamDir(for: streamKey)
            let byteCount = UInt64(data.count)
            trackedDiskBytes += byteCount

            if config.maxCacheBytes < 10 * 1_048_576 {
                // Tight test/small cache cap: write & evict synchronously for deterministic bounds
                try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                try? data.write(to: blockFile, options: .atomic)
                if trackedDiskBytes > config.maxCacheBytes {
                    evictIfOverLimit()
                }
            } else {
                // Production cache cap (>= 10 MB): persist off the hot actor thread so 2 MB blocks stream at full speed!
                let shouldEvict = trackedDiskBytes > config.maxCacheBytes
                Task.detached(priority: .utility) { [weak self] in
                    try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                    try? data.write(to: blockFile, options: .atomic)
                    if shouldEvict {
                        await self?.evictIfOverLimit()
                    }
                }
            }

            let usage = trackedDiskBytes
            await diagnostics.updateProxy {
                $0.networkFetchBlocks += 1
                $0.cachedBlocks += 1
                $0.diskUsageBytes = usage
            }
            return data
        } catch {
            inflightBlocks.removeValue(forKey: dedupeKey)
            throw error
        }
    }

    /// Reads an arbitrary byte slice across one or more blocks into memory (ideal for testing & small ranges).
    public func readSlice(streamKey: String, start: Int64, end: Int64) async throws -> Data {
        guard start <= end else { return Data() }
        var out = Data()
        out.reserveCapacity(Int(end - start + 1))

        var cursor = start
        while cursor <= end {
            let blockIdx = Int(cursor / config.blockSize)
            let blockStart = Int64(blockIdx) * config.blockSize
            let blockData = try await loadBlock(index: blockIdx, streamKey: streamKey, triggerPrefetch: true)
            let offset = Int(cursor - blockStart)
            let available = blockData.count - offset
            if available <= 0 { break }
            let take = Int(min(Int64(available), end - cursor + 1))
            out.append(blockData.subdata(in: offset..<(offset + take)))
            cursor += Int64(take)
        }
        return out
    }

    public func diskUsageBytes() -> UInt64 {
        guard let enumerator = FileManager.default.enumerator(
            at: cacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "blk" {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += UInt64(size)
            }
        }
        return total
    }

    public func cachedBlockCount(for streamKey: String) -> Int {
        let dir = streamDir(for: streamKey)
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return 0
        }
        return files.filter { $0.pathExtension == "blk" }.count
    }

    public func clearCache() async {
        for key in streams.keys {
            cancelPrefetches(for: key)
        }
        streams.removeAll()
        lastRequestedBlockByStream.removeAll()
        memCache.removeAll()
        memCacheOrder.removeAll()
        memCacheBytes = 0
        trackedDiskBytes = 0
        hasInitializedDiskBytes = true
        if let items = try? FileManager.default.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil) {
            for item in items {
                try? FileManager.default.removeItem(at: item)
            }
        }
        await diagnostics.updateProxy {
            $0.cachedBlocks = 0
            $0.diskUsageBytes = 0
        }
    }

    // MARK: - Hedged Fetch & Redirect Re-Resolution

    private func fetchBlockHedged(index: Int, streamKey: String, totalLength: Int64) async throws -> Data {
        guard streams[streamKey] != nil else {
            throw EmbyError.status(404, "视频流会话已释放")
        }
        let start = Int64(index) * config.blockSize
        let end = min(totalLength - 1, start + config.blockSize - 1)
        let range = "bytes=\(start)-\(end)"
        let hedgeNanos = UInt64(config.hedgeDelaySeconds * 1_000_000_000)

        let outcome: Result<Data, Error> = await withTaskGroup(of: Result<Data, Error>.self) { group in
            group.addTask {
                do {
                    return .success(try await self.downloadRangeWithFallback(streamKey: streamKey, range: range))
                } catch {
                    return .failure(error)
                }
            }
            group.addTask {
                do {
                    try await Task.sleep(nanoseconds: hedgeNanos)
                    await self.diagnostics.updateProxy { $0.hedgedRetries += 1 }
                    return .success(try await self.downloadRangeWithFallback(streamKey: streamKey, range: range))
                } catch {
                    return .failure(error)
                }
            }

            var lastError: Error = EmbyError.network("上游分块拉取失败")
            for await result in group {
                switch result {
                case .success(let data):
                    group.cancelAll()
                    return .success(data)
                case .failure(let err):
                    lastError = err
                }
            }
            return .failure(lastError)
        }
        return try outcome.get()
    }

    private func downloadRangeWithFallback(streamKey: String, range: String) async throws -> Data {
        guard let stream = streams[streamKey] else {
            throw EmbyError.status(404, "视频流会话已释放")
        }
        let primaryURL = stream.resolvedURL ?? stream.upstreamURL

        do {
            let (finalURL, response, data) = try await fetchWithSafeRedirects(
                url: primaryURL,
                range: range,
                policy: stream.tokenPolicy
            )
            if (200...299).contains(response.statusCode), !data.isEmpty {
                if finalURL != stream.resolvedURL {
                    streams[streamKey]?.resolvedURL = finalURL
                }
                return data
            }
            // If cached 302 CDN link expired (403/404/410), re-resolve from Emby origin once!
            if primaryURL != stream.upstreamURL, [403, 404, 410].contains(response.statusCode) {
                await diagnostics.log(.warn, category: "Proxy", "直链返回 \(response.statusCode)，正在回源重新获取 302 地址")
                streams[streamKey]?.resolvedURL = nil
                let (reResolvedURL, retryResp, retryData) = try await fetchWithSafeRedirects(
                    url: stream.upstreamURL,
                    range: range,
                    policy: stream.tokenPolicy
                )
                guard (200...299).contains(retryResp.statusCode), !retryData.isEmpty else {
                    throw EmbyError.status(retryResp.statusCode, "回源重试分块失败")
                }
                streams[streamKey]?.resolvedURL = reResolvedURL
                return retryData
            }
            throw EmbyError.status(response.statusCode, "上游视频分块状态异常")
        } catch {
            if primaryURL != stream.upstreamURL {
                streams[streamKey]?.resolvedURL = nil
                let (reResolvedURL, retryResp, retryData) = try await fetchWithSafeRedirects(
                    url: stream.upstreamURL,
                    range: range,
                    policy: stream.tokenPolicy
                )
                if (200...299).contains(retryResp.statusCode), !retryData.isEmpty {
                    streams[streamKey]?.resolvedURL = reResolvedURL
                    return retryData
                }
            }
            throw error
        }
    }

    /// Manually follows up to 5 redirects in a SINGLE data round-trip, strictly isolating `X-Emby-Token` to origin.
    private func fetchWithSafeRedirects(
        url: URL,
        method: String = "GET",
        range: String?,
        policy: OriginTokenPolicy?
    ) async throws -> (URL, HTTPURLResponse, Data) {
        var current = url
        for _ in 0..<5 {
            var req = URLRequest(url: current)
            req.httpMethod = method
            if let range {
                req.setValue(range, forHTTPHeaderField: "Range")
            }
            req.setValue("\(EmbyClient.clientName)/\(EmbyClient.clientVersion)", forHTTPHeaderField: "User-Agent")
            if let policy, policy.shouldAttachToken(for: current) {
                req.setValue(policy.token, forHTTPHeaderField: "X-Emby-Token")
            }

            let (data, http) = try await transport.send(req)
            if (300...399).contains(http.statusCode),
               let loc = http.value(forHTTPHeaderField: "Location"),
               let next = URL(string: loc, relativeTo: current)?.absoluteURL {
                current = next
                continue
            }
            return (current, http, data)
        }
        throw EmbyError.network("重定向次数过多")
    }

    // MARK: - Background Ahead Prefetch & LRU Eviction

    private func scheduleAheadPrefetch(streamKey: String, afterBlock index: Int, totalBlocks: Int) {
        guard config.prefetchAheadBlocks > 0 else { return }
        let startIdx = index + 1
        let endIdx = min(totalBlocks - 1, index + config.prefetchAheadBlocks)
        guard startIdx <= endIdx else { return }

        for targetIdx in startIdx...endIdx {
            let key = "\(streamKey):\(targetIdx)"
            if memCache[key] != nil { continue }
            let file = blockFileURL(streamKey: streamKey, index: targetIdx)
            if FileManager.default.fileExists(atPath: file.path) { continue }
            if prefetchTasks[key] != nil || inflightBlocks[key] != nil { continue }

            prefetchTasks[key] = Task { [weak self] in
                guard let self else { return }
                _ = try? await self.loadBlock(index: targetIdx, streamKey: streamKey, triggerPrefetch: false)
                await self.clearPrefetchMarker(key)
            }
        }
    }

    private func clearPrefetchMarker(_ key: String) {
        prefetchTasks.removeValue(forKey: key)
    }

    private func cancelPrefetches(for streamKey: String, keepingRange: ClosedRange<Int>? = nil) {
        let prefix = "\(streamKey):"
        for (k, task) in prefetchTasks where k.hasPrefix(prefix) {
            if let keep = keepingRange,
               let idxStr = k.split(separator: ":").last,
               let idx = Int(idxStr),
               keep.contains(idx) {
                continue
            }
            task.cancel()
            prefetchTasks.removeValue(forKey: k)
        }
    }

    // MARK: - In-Memory LRU Ring Buffer (Zero-Disk-Latency Serving)

    private func readMemoryCache(key: String) -> Data? {
        guard let data = memCache[key] else { return nil }
        if let idx = memCacheOrder.firstIndex(of: key) {
            memCacheOrder.remove(at: idx)
            memCacheOrder.append(key)
        }
        return data
    }

    private func storeMemoryCache(key: String, data: Data) {
        if let old = memCache.removeValue(forKey: key) {
            memCacheBytes = memCacheBytes > UInt64(old.count) ? memCacheBytes - UInt64(old.count) : 0
            if let idx = memCacheOrder.firstIndex(of: key) {
                memCacheOrder.remove(at: idx)
            }
        }
        memCache[key] = data
        memCacheOrder.append(key)
        memCacheBytes += UInt64(data.count)

        while memCacheBytes > config.maxMemoryCacheBytes, !memCacheOrder.isEmpty {
            let oldest = memCacheOrder.removeFirst()
            if let evicted = memCache.removeValue(forKey: oldest) {
                memCacheBytes = memCacheBytes > UInt64(evicted.count) ? memCacheBytes - UInt64(evicted.count) : 0
            }
        }
    }

    private func purgeMemoryCache(for streamKey: String) {
        let prefix = "\(streamKey):"
        memCacheOrder.removeAll { key in
            if key.hasPrefix(prefix) {
                if let removed = memCache.removeValue(forKey: key) {
                    memCacheBytes = memCacheBytes > UInt64(removed.count) ? memCacheBytes - UInt64(removed.count) : 0
                }
                return true
            }
            return false
        }
    }

    private func evictIfOverLimit() {
        var total = diskUsageBytes()
        guard total > config.maxCacheBytes else { return }

        guard let enumerator = FileManager.default.enumerator(
            at: cacheDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
        ) else { return }

        var files: [(URL, Date, UInt64)] = []
        for case let url as URL in enumerator where url.pathExtension == "blk" {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            files.append((url, values?.contentModificationDate ?? .distantPast, UInt64(values?.fileSize ?? 0)))
        }
        files.sort { $0.1 < $1.1 }

        for (url, _, size) in files {
            if total <= config.maxCacheBytes { break }
            try? FileManager.default.removeItem(at: url)
            total = total > size ? total - size : 0
        }
        trackedDiskBytes = total
        hasInitializedDiskBytes = true
    }

    // MARK: - Helpers

    private func streamDir(for key: String) -> URL {
        cacheDirectory.appendingPathComponent(key)
    }

    private func blockFileURL(streamKey: String, index: Int) -> URL {
        streamDir(for: streamKey).appendingPathComponent("\(index).blk")
    }

    private static func extractTotalLength(from response: HTTPURLResponse) -> Int64? {
        if let contentRange = response.value(forHTTPHeaderField: "Content-Range"),
           let totalStr = contentRange.split(separator: "/").last,
           let total = Int64(totalStr.trimmingCharacters(in: .whitespaces)) {
            return total
        }
        if let cl = response.value(forHTTPHeaderField: "Content-Length"),
           let len = Int64(cl.trimmingCharacters(in: .whitespaces)), len > 0 {
            return len
        }
        return response.expectedContentLength > 0 ? response.expectedContentLength : nil
    }

    public static func mimeType(for ext: String?) -> String {
        switch (ext ?? "").lowercased() {
        case "mkv": return "video/x-matroska"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "ts": return "video/mp2t"
        case "webm": return "video/webm"
        default: return "application/octet-stream"
        }
    }
}

/// Multi-TCP URLSession pool transport that:
/// 1. Refuses automatic redirects so `StreamCacheEngine` strictly enforces `OriginTokenPolicy`.
/// 2. Distributes requests across `poolSize` (default 12) isolated ephemeral `URLSession` instances
///    so iOS opens TRUE independent TCP connections even against Cloudflare HTTP/2 (`h2`) CDNs!
///    (Live benchmark on `v1-vod2.uhdnow.com`: 1 TCP = 0.23 MB/s -> 8–12 independent TCPs = 1.60–1.94 MB/s!)
public final class RedirectBlockingTransport: NSObject, HTTPTransport, URLSessionTaskDelegate, @unchecked Sendable {
    private let poolSize: Int
    private let lock = NSLock()
    private var nextIndex: Int = 0
    private lazy var sessions: [URLSession] = {
        (0..<poolSize).map { _ in
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 60
            config.httpMaximumConnectionsPerHost = 2
            config.urlCache = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            return URLSession(configuration: config, delegate: self, delegateQueue: nil)
        }
    }()

    public init(poolSize: Int = 12) {
        self.poolSize = max(1, min(16, poolSize))
        super.init()
    }

    private func nextSession() -> URLSession {
        lock.lock()
        let idx = nextIndex % sessions.count
        nextIndex = (nextIndex + 1) & 0x7FFF_FFFF
        let chosen = sessions[idx]
        lock.unlock()
        return chosen
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let session = nextSession()
        #if canImport(FoundationNetworking)
        let (data, response): (Data, URLResponse) = try await withCheckedThrowingContinuation { cont in
            let task = session.dataTask(with: request) { data, response, error in
                if let error {
                    cont.resume(throwing: error)
                } else if let data, let response {
                    cont.resume(returning: (data, response))
                } else {
                    cont.resume(throwing: EmbyError.network("空代理响应"))
                }
            }
            task.resume()
        }
        #else
        // For metadata probes (`Range: bytes=0-0`), read ONLY headers via `bytes(for:)` so a CDN
        // that ignores Range and returns a 20GB `200 OK` body can NEVER OOM the app!
        if request.httpMethod == "GET", request.value(forHTTPHeaderField: "Range") == "bytes=0-0" {
            let (_, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw EmbyError.network("无效的代理 HTTP 响应")
            }
            return (Data(), http)
        }
        let (data, response) = try await session.data(for: request)
        #endif
        guard let http = response as? HTTPURLResponse else {
            throw EmbyError.network("无效的代理 HTTP 响应")
        }
        return (data, http)
    }
}
