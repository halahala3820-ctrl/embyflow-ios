import Foundation
import Network
import EmbyCore

/// Thin Apple `Network.framework` loopback (`127.0.0.1`) HTTP/1.1 adapter backed by
/// the cross-platform, unit-tested `EmbyCore.StreamCacheEngine`.
public actor LocalStreamProxy {
    private let cacheDirectory: URL
    private let engine: StreamCacheEngine
    private let diagnostics: DiagnosticHub

    private var listener: NWListener?
    private var listeningPort: UInt16 = 0
    private var isListenerReady: Bool = false
    private var activeStreamKey: String?
    private var recentByteSamples: [(time: Date, bytes: Int)] = []

    public init(cacheDirectory: URL, diagnostics: DiagnosticHub = .shared) {
        self.cacheDirectory = cacheDirectory
        self.diagnostics = diagnostics
        self.engine = StreamCacheEngine(cacheDirectory: cacheDirectory, diagnostics: diagnostics)

        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        var dirURL = cacheDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dirURL.setResourceValues(values)
    }

    public func start() async {
        if listener != nil && isListenerReady && listeningPort > 0 {
            return
        }
        // Cleanly tear down any dead/background-killed listener before restarting!
        if let stale = listener {
            stale.stateUpdateHandler = nil
            stale.newConnectionHandler = nil
            stale.cancel()
            listener = nil
            listeningPort = 0
            isListenerReady = false
        }
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
            let nwListener = try NWListener(using: params)
            self.listener = nwListener

            let queue = DispatchQueue(label: "com.embyflow.streamproxy")
            nwListener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                Task.detached(priority: .userInitiated) {
                    self.handleConnectionNonisolated(connection)
                }
            }
            nwListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if let port = nwListener.port?.rawValue {
                        Task { await self.setListeningPort(port) }
                    }
                case .failed, .cancelled:
                    // iOS tears down loopback NWListener when app suspends in background!
                    // Clear dead listener state immediately so the next playback auto-restarts cleanly.
                    Task { await self.handleListenerStopped(nwListener) }
                default:
                    break
                }
            }
            nwListener.start(queue: queue)
        } catch {
            await diagnostics.log(.error, category: "Proxy", "本地缓存代理启动失败：\(error.localizedDescription)")
        }
    }

    private func setListeningPort(_ port: UInt16) async {
        listeningPort = port
        isListenerReady = true
        await diagnostics.updateProxy { $0.listeningPort = port }
        await diagnostics.log(.info, category: "Proxy", "本地分块代理已就绪：127.0.0.1:\(port)")
    }

    private func handleListenerStopped(_ stopped: NWListener) async {
        guard listener === stopped else { return }
        listener = nil
        listeningPort = 0
        isListenerReady = false
        await diagnostics.updateProxy { $0.listeningPort = 0 }
    }

    public func updateMaxCacheBytes(_ bytes: UInt64) async {
        await engine.updateMaxCacheBytes(bytes)
    }

    public func updatePrefetchAhead(_ count: Int) async {
        await engine.updatePrefetchAhead(count)
    }

    public func registerStream(
        upstreamURL: URL,
        serverBaseURL: String,
        token: String,
        fileExtension: String?
    ) async -> URL? {
        if !isListenerReady || listeningPort == 0 {
            await start()
            // Wait up to 800ms for NWListener `.ready` port binding
            for _ in 0..<16 {
                if isListenerReady && listeningPort > 0 { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        guard isListenerReady && listeningPort > 0 else { return nil }

        let key = await engine.registerStream(
            upstreamURL: upstreamURL,
            serverBaseURL: serverBaseURL,
            token: token,
            fileExtension: fileExtension
        )
        activeStreamKey = key
        // Pre-warm metadata & head 2MB blocks immediately in the background before libmpv even opens the URL!
        let eng = self.engine
        Task.detached(priority: .userInitiated) {
            await eng.prewarmHead(streamKey: key, blocks: 3)
        }
        let ext = (fileExtension?.isEmpty == false) ? ".\(fileExtension!)" : ".mp4"
        return URL(string: "http://127.0.0.1:\(listeningPort)/v/\(key)/stream\(ext)")
    }

    /// Contiguous preloaded bytes already buffered in RAM/disk ahead of playback for the active stream.
    public func bufferedAheadBytes() async -> Int64 {
        guard let key = activeStreamKey else { return 0 }
        return await engine.bufferedAheadBytes(for: key)
    }

    public func diskUsageBytes() async -> UInt64 {
        await engine.diskUsageBytes()
    }

    public func clearCache() async {
        await engine.clearCache()
    }

    /// Sliding 3-second real-time proxy throughput in bytes/sec for player buffering HUD.
    public func currentBytesPerSecond() -> Double {
        let now = Date()
        let cutoff = now.addingTimeInterval(-3.0)
        recentByteSamples.removeAll { $0.time < cutoff }
        guard let oldest = recentByteSamples.first?.time else { return 0 }
        let total = recentByteSamples.reduce(0) { $0 + $1.bytes }
        let span = max(0.5, now.timeIntervalSince(oldest))
        return Double(total) / span
    }

    private func recordDeliveredBytes(_ count: Int) {
        let now = Date()
        recentByteSamples.append((now, count))
        if recentByteSamples.count > 120 {
            let cutoff = now.addingTimeInterval(-3.0)
            recentByteSamples.removeAll { $0.time < cutoff }
        }
    }

    // MARK: - Loopback HTTP/1.1 Serving

    private final class ConnectionCancelBox: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }
        func markCancelled() {
            lock.lock(); defer { lock.unlock() }
            cancelled = true
        }
    }

    private nonisolated func handleConnectionNonisolated(_ connection: NWConnection) {
        let cancelBox = ConnectionCancelBox()
        connection.stateUpdateHandler = { state in
            switch state {
            case .cancelled, .failed:
                cancelBox.markCancelled()
            default:
                break
            }
        }
        connection.start(queue: DispatchQueue(label: "com.embyflow.streamproxy.conn"))
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, error in
            guard let self, let data, error == nil else {
                cancelBox.markCancelled()
                connection.cancel()
                return
            }
            Task.detached(priority: .userInitiated) {
                await self.processHTTPRequestNonisolated(data: data, connection: connection, cancelBox: cancelBox)
            }
        }
    }

    private nonisolated func processHTTPRequestNonisolated(data: Data, connection: NWConnection, cancelBox: ConnectionCancelBox) async {
        guard let raw = String(data: data, encoding: .utf8),
              let firstLine = raw.components(separatedBy: "\r\n").first else {
            sendSimpleResponseNonisolated(connection: connection, status: "400 Bad Request")
            return
        }

        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendSimpleResponseNonisolated(connection: connection, status: "400 Bad Request")
            return
        }

        let method = String(parts[0]).uppercased()
        let path = String(parts[1])
        let segments = path.split(separator: "/")
        guard path.hasPrefix("/v/"), segments.count >= 2 else {
            sendSimpleResponseNonisolated(connection: connection, status: "404 Not Found")
            return
        }
        let key = String(segments[1])

        let rangeHeader = raw.components(separatedBy: "\r\n")
            .first(where: { $0.lowercased().hasPrefix("range:") })?
            .split(separator: ":", maxSplits: 1)
            .last?
            .trimmingCharacters(in: .whitespaces)

        do {
            let meta = try await engine.ensureMetadata(streamKey: key)
            guard !cancelBox.isCancelled else { return }
            guard let range = HTTPRangeSpec.parse(rangeHeader, totalLength: meta.totalLength) else {
                sendSimpleResponseNonisolated(
                    connection: connection,
                    status: "416 Range Not Satisfiable",
                    extraHeaders: "Content-Range: bytes */\(meta.totalLength)\r\n"
                )
                return
            }

            var headers = range.isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
            headers += "Content-Type: \(meta.contentType)\r\n"
            headers += "Accept-Ranges: bytes\r\n"
            headers += "Content-Length: \(range.length)\r\n"
            if range.isPartial {
                headers += "Content-Range: \(range.contentRangeHeader)\r\n"
            }
            headers += "Connection: close\r\n\r\n"

            guard let headerData = headers.data(using: .utf8) else {
                connection.cancel()
                return
            }
            try await sendDataNonisolated(headerData, on: connection)

            if method == "HEAD" {
                connection.cancel()
                return
            }

            // Stream block-by-block in parallel across sockets using the engine's exact dynamic block size (512 KB)!
            let blockSize = await engine.currentBlockSize()
            var cursor = range.start
            while cursor <= range.end && !cancelBox.isCancelled {
                let blockIdx = Int(cursor / blockSize)
                let blockStart = Int64(blockIdx) * blockSize
                let blockData = try await engine.loadBlock(index: blockIdx, streamKey: key, triggerPrefetch: true)
                if cancelBox.isCancelled { break }
                let offset = Int(cursor - blockStart)
                let available = blockData.count - offset
                if available <= 0 { break }
                let needed = Int(min(Int64(available), range.end - cursor + 1))
                try await sendDataNonisolated(blockData.subdata(in: offset..<(offset + needed)), on: connection)
                await recordDeliveredBytes(needed)
                cursor += Int64(needed)
            }
            connection.cancel()
        } catch {
            if !cancelBox.isCancelled {
                await diagnostics.log(.warn, category: "Proxy", "代理响应失败：\(error.localizedDescription)")
                sendSimpleResponseNonisolated(connection: connection, status: "502 Bad Gateway")
            }
        }
    }

    private nonisolated func sendDataNonisolated(_ data: Data, on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) }
                else { cont.resume() }
            })
        }
    }

    private nonisolated func sendSimpleResponseNonisolated(connection: NWConnection, status: String, extraHeaders: String = "") {
        let raw = "HTTP/1.1 \(status)\r\n\(extraHeaders)Content-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: raw.data(using: .utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
