import Foundation
import Network
import EmbyCore

/// Mobile-optimized loopback HTTP caching proxy (inspired by embymini/stream.rs).
///
/// Key guarantees:
/// - Listens ONLY on `127.0.0.1` with an ephemeral port and 128-bit random stream keys.
/// - Follows 302 redirects inside the proxy and attaches `X-Emby-Token` ONLY to the Emby
///   server's exact origin (never leaking tokens to CDN / cloud-drive direct links).
/// - Caches 2 MiB chunks on disk (marked excluded from iCloud backup) with LRU eviction.
/// - Uses 3s hedged requests when an upstream chunk fetch stalls so flaky routes recover fast.
public actor LocalStreamProxy {
    public struct RegisteredStream: Sendable {
        public let key: String
        public let upstreamURL: URL
        public let tokenPolicy: OriginTokenPolicy?
        public var resolvedURL: URL?
        public var totalLength: Int64?
        public var contentType: String
    }

    private let blockSize: Int64 = 2 * 1024 * 1024 // 2 MiB mobile-tuned block size
    private let hedgeDelayNanos: UInt64 = 3_000_000_000
    private let cacheDirectory: URL
    private let diagnostics: DiagnosticHub
    private let urlSession: URLSession

    private var listener: NWListener?
    private var listeningPort: UInt16 = 0
    private var maxCacheBytes: UInt64 = 2 * 1_073_741_824
    private var streams: [String: RegisteredStream] = [:]
    private var activeBlockTasks: [String: Task<Data, Error>] = [:]

    public init(cacheDirectory: URL, diagnostics: DiagnosticHub = .shared) {
        self.cacheDirectory = cacheDirectory
        self.diagnostics = diagnostics

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 120
        self.urlSession = URLSession(configuration: config, delegate: RedirectBlockerDelegate.shared, delegateQueue: nil)

        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        var dirURL = cacheDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dirURL.setResourceValues(values)
    }

    public func start() async {
        guard listener == nil else { return }
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
            let nwListener = try NWListener(using: params)
            self.listener = nwListener

            let queue = DispatchQueue(label: "com.embyflow.streamproxy")
            nwListener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                Task { await self.handleConnection(connection) }
            }
            nwListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                if case .ready = state, let port = nwListener.port?.rawValue {
                    Task {
                        await self.setListeningPort(port)
                    }
                }
            }
            nwListener.start(queue: queue)
        } catch {
            await diagnostics.log(.error, category: "Proxy", "本地缓存代理启动失败：\(error.localizedDescription)")
        }
    }

    private func setListeningPort(_ port: UInt16) async {
        listeningPort = port
        await diagnostics.updateProxy { $0.listeningPort = port }
        await diagnostics.log(.info, category: "Proxy", "本地分块代理已就绪：127.0.0.1:\(port)")
    }

    public func updateMaxCacheBytes(_ bytes: UInt64) {
        maxCacheBytes = max(256 * 1024 * 1024, bytes)
        evictIfOverLimit()
    }

    public func registerStream(
        upstreamURL: URL,
        serverBaseURL: String,
        token: String,
        fileExtension: String?
    ) async -> URL? {
        if listeningPort == 0 {
            await start()
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        guard listeningPort > 0 else { return nil }

        let key = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let ext = (fileExtension?.isEmpty == false) ? ".\(fileExtension!)" : ".mp4"
        let contentType = Self.mimeType(for: fileExtension)
        let entry = RegisteredStream(
            key: key,
            upstreamURL: upstreamURL,
            tokenPolicy: OriginTokenPolicy(serverBaseURL: serverBaseURL, token: token),
            resolvedURL: nil,
            totalLength: nil,
            contentType: contentType
        )
        streams[key] = entry
        await diagnostics.updateProxy {
            $0.activeStreamKey = key
            $0.resolvedRedirectHost = nil
        }

        // Retain only the newest 2 streams (current + prefetched next) to save mobile storage.
        if streams.count > 2 {
            let obsoleteKeys = streams.keys.filter { $0 != key }.dropLast(1)
            for oldKey in obsoleteKeys {
                streams.removeValue(forKey: oldKey)
                try? FileManager.default.removeItem(at: streamDir(for: oldKey))
            }
        }

        return URL(string: "http://127.0.0.1:\(listeningPort)/v/\(key)/stream\(ext)")
    }

    public func diskUsageBytes() -> UInt64 {
        guard let enumerator = FileManager.default.enumerator(
            at: cacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += UInt64(size)
            }
        }
        return total
    }

    public func clearCache() async {
        streams.removeAll()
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

    // MARK: - HTTP Connection Handling

    private func handleConnection(_ connection: NWConnection) {
        let queue = DispatchQueue(label: "com.embyflow.streamproxy.conn")
        connection.start(queue: queue)

        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, error in
            guard let self, let data, error == nil else {
                connection.cancel()
                return
            }
            Task {
                await self.processHTTPRequest(data: data, connection: connection)
            }
        }
    }

    private func processHTTPRequest(data: Data, connection: NWConnection) async {
        guard let raw = String(data: data, encoding: .utf8),
              let firstLine = raw.components(separatedBy: "\r\n").first else {
            sendSimpleResponse(connection: connection, status: "400 Bad Request")
            return
        }

        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendSimpleResponse(connection: connection, status: "400 Bad Request")
            return
        }

        let method = String(parts[0]).uppercased()
        let path = String(parts[1])
        guard path.hasPrefix("/v/") else {
            sendSimpleResponse(connection: connection, status: "404 Not Found")
            return
        }

        let segments = path.split(separator: "/")
        guard segments.count >= 2 else {
            sendSimpleResponse(connection: connection, status: "404 Not Found")
            return
        }
        let key = String(segments[1])
        guard var stream = streams[key] else {
            sendSimpleResponse(connection: connection, status: "404 Not Found")
            return
        }

        let rangeHeader = raw.components(separatedBy: "\r\n")
            .first(where: { $0.lowercased().hasPrefix("range:") })?
            .split(separator: ":", maxSplits: 1)
            .last?
            .trimmingCharacters(in: .whitespaces)

        do {
            // Discover total content length & resolve 302 target on first probe
            if stream.totalLength == nil {
                stream = try await probeMetadata(for: stream)
                streams[key] = stream
            }
            guard let totalLength = stream.totalLength, totalLength > 0 else {
                sendSimpleResponse(connection: connection, status: "502 Bad Gateway")
                return
            }

            let (start, end, isPartial) = parseRange(rangeHeader, totalLength: totalLength)
            let responseLength = end - start + 1

            var headers = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
            headers += "Content-Type: \(stream.contentType)\r\n"
            headers += "Accept-Ranges: bytes\r\n"
            headers += "Content-Length: \(responseLength)\r\n"
            if isPartial {
                headers += "Content-Range: bytes \(start)-\(end)/\(totalLength)\r\n"
            }
            headers += "Connection: close\r\n\r\n"

            guard let headerData = headers.data(using: .utf8) else {
                connection.cancel()
                return
            }
            try await sendData(headerData, on: connection)

            if method == "HEAD" {
                connection.cancel()
                return
            }

            // Stream block-by-block from disk cache or hedged upstream fetch
            var cursor = start
            while cursor <= end {
                let blockIdx = Int(cursor / blockSize)
                let blockStart = Int64(blockIdx) * blockSize
                let blockData = try await loadBlock(index: blockIdx, streamKey: key)

                let offsetInBlock = Int(cursor - blockStart)
                let available = blockData.count - offsetInBlock
                if available <= 0 { break }
                let needed = Int(min(Int64(available), end - cursor + 1))
                let slice = blockData.subdata(in: offsetInBlock..<(offsetInBlock + needed))
                try await sendData(slice, on: connection)
                cursor += Int64(needed)
            }
            connection.cancel()
        } catch {
            await diagnostics.log(.warn, category: "Proxy", "代理响应失败：\(error.localizedDescription)")
            sendSimpleResponse(connection: connection, status: "502 Bad Gateway")
        }
    }

    // MARK: - 302 Safe Resolution & Hedged Block Fetching

    private func probeMetadata(for initial: RegisteredStream) async throws -> RegisteredStream {
        var stream = initial
        let (targetURL, response) = try await fetchWithSafeRedirects(
            url: stream.resolvedURL ?? stream.upstreamURL,
            range: "bytes=0-0",
            policy: stream.tokenPolicy
        )
        stream.resolvedURL = targetURL
        if let host = targetURL.host, host != stream.upstreamURL.host {
            await diagnostics.updateProxy { $0.resolvedRedirectHost = host }
            await diagnostics.log(.info, category: "Proxy", "302 重定向已落地至 \(host)（已自动剥离 Emby Token）")
        }

        if let contentRange = response.value(forHTTPHeaderField: "Content-Range"),
           let totalStr = contentRange.split(separator: "/").last,
           let total = Int64(totalStr) {
            stream.totalLength = total
        } else if response.expectedContentLength > 0 {
            stream.totalLength = response.expectedContentLength
        }
        return stream
    }

    private func loadBlock(index: Int, streamKey: String) async throws -> Data {
        let blockFile = blockFileURL(streamKey: streamKey, index: index)
        if let cached = try? Data(contentsOf: blockFile), !cached.isEmpty {
            await diagnostics.updateProxy { $0.cacheHitBlocks += 1 }
            return cached
        }

        let dedupeKey = "\(streamKey):\(index)"
        if let inflight = activeBlockTasks[dedupeKey] {
            return try await inflight.value
        }

        let task = Task<Data, Error> {
            try await self.fetchBlockHedged(index: index, streamKey: streamKey)
        }
        activeBlockTasks[dedupeKey] = task
        defer { activeBlockTasks.removeValue(forKey: dedupeKey) }

        let data = try await task.value
        try? FileManager.default.createDirectory(at: streamDir(for: streamKey), withIntermediateDirectories: true)
        try? data.write(to: blockFile, options: .atomic)
        evictIfOverLimit()

        let usage = diskUsageBytes()
        await diagnostics.updateProxy {
            $0.networkFetchBlocks += 1
            $0.cachedBlocks += 1
            $0.diskUsageBytes = usage
        }
        return data
    }

    private func fetchBlockHedged(index: Int, streamKey: String) async throws -> Data {
        guard let stream = streams[streamKey], let total = stream.totalLength else {
            throw EmbyError.network("视频流会话已释放")
        }
        let start = Int64(index) * blockSize
        let end = min(total - 1, start + blockSize - 1)
        let range = "bytes=\(start)-\(end)"
        let primaryURL = stream.resolvedURL ?? stream.upstreamURL

        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                try await self.downloadRange(url: primaryURL, fallbackURL: stream.upstreamURL, range: range, policy: stream.tokenPolicy)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: self.hedgeDelayNanos)
                await self.diagnostics.updateProxy { $0.hedgedRetries += 1 }
                return try await self.downloadRange(url: primaryURL, fallbackURL: stream.upstreamURL, range: range, policy: stream.tokenPolicy)
            }

            guard let firstSuccess = try await group.next() else {
                throw EmbyError.network("上游视频分块拉取失败")
            }
            group.cancelAll()
            return firstSuccess
        }
    }

    private func downloadRange(
        url: URL,
        fallbackURL: URL,
        range: String,
        policy: OriginTokenPolicy?
    ) async throws -> Data {
        do {
            return try await downloadSingleRange(url: url, range: range, policy: policy)
        } catch {
            if url != fallbackURL {
                // Resolved 302 CDN link may have expired — re-resolve from Emby origin
                return try await downloadSingleRange(url: fallbackURL, range: range, policy: policy)
            }
            throw error
        }
    }

    private func downloadSingleRange(url: URL, range: String, policy: OriginTokenPolicy?) async throws -> Data {
        let (finalURL, _) = try await fetchWithSafeRedirects(url: url, range: range, policy: policy)
        var req = URLRequest(url: finalURL)
        req.setValue(range, forHTTPHeaderField: "Range")
        req.setValue("\(EmbyClient.clientName)/\(EmbyClient.clientVersion)", forHTTPHeaderField: "User-Agent")
        if let policy, policy.shouldAttachToken(for: finalURL) {
            req.setValue(policy.token, forHTTPHeaderField: "X-Emby-Token")
        }

        let (data, response) = try await urlSession.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw EmbyError.network("视频分块上游返回异常状态码")
        }
        return data
    }

    /// Manually follows up to 5 redirects so `X-Emby-Token` is NEVER forwarded off-origin.
    private func fetchWithSafeRedirects(
        url: URL,
        range: String,
        policy: OriginTokenPolicy?
    ) async throws -> (URL, HTTPURLResponse) {
        var current = url
        for _ in 0..<5 {
            var req = URLRequest(url: current)
            req.httpMethod = "GET"
            req.setValue(range, forHTTPHeaderField: "Range")
            req.setValue("\(EmbyClient.clientName)/\(EmbyClient.clientVersion)", forHTTPHeaderField: "User-Agent")
            if let policy, policy.shouldAttachToken(for: current) {
                req.setValue(policy.token, forHTTPHeaderField: "X-Emby-Token")
            }

            let (_, response) = try await urlSession.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                throw EmbyError.network("无效的代理响应")
            }

            if (300...399).contains(http.statusCode),
               let loc = http.value(forHTTPHeaderField: "Location"),
               let next = URL(string: loc, relativeTo: current)?.absoluteURL {
                current = next
                continue
            }
            return (current, http)
        }
        throw EmbyError.network("重定向次数过多")
    }

    // MARK: - Helpers

    private func parseRange(_ header: String?, totalLength: Int64) -> (Int64, Int64, Bool) {
        guard let header, header.lowercased().hasPrefix("bytes=") else {
            return (0, totalLength - 1, false)
        }
        let spec = header.dropFirst(6)
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return (0, totalLength - 1, false) }

        let start = Int64(parts[0]) ?? 0
        let end = parts[1].isEmpty ? (totalLength - 1) : (Int64(parts[1]) ?? (totalLength - 1))
        let clampedStart = max(0, min(start, totalLength - 1))
        let clampedEnd = max(clampedStart, min(end, totalLength - 1))
        return (clampedStart, clampedEnd, true)
    }

    private func streamDir(for key: String) -> URL {
        cacheDirectory.appendingPathComponent(key)
    }

    private func blockFileURL(streamKey: String, index: Int) -> URL {
        streamDir(for: streamKey).appendingPathComponent("\(index).blk")
    }

    private func evictIfOverLimit() {
        var total = diskUsageBytes()
        guard total > maxCacheBytes else { return }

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
            if total <= maxCacheBytes { break }
            try? FileManager.default.removeItem(at: url)
            total = total > size ? total - size : 0
        }
    }

    private func sendData(_ data: Data, on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume()
                }
            })
        }
    }

    private func sendSimpleResponse(connection: NWConnection, status: String) {
        let raw = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: raw.data(using: .utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func mimeType(for ext: String?) -> String {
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

/// Prevents URLSession from automatically forwarding sensitive headers on 302 redirects.
private final class RedirectBlockerDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = RedirectBlockerDelegate()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
