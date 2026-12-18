import Foundation

public enum LogLevel: String, Codable, Sendable {
    case debug
    case info
    case warn
    case error
}

public struct DiagnosticLogEntry: Codable, Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let level: LogLevel
    public let category: String
    public let message: String

    public init(id: UUID = UUID(), timestamp: Date = Date(), level: LogLevel, category: String, message: String) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = DiagnosticRedactor.redact(message)
    }
}

public struct HTTPTraceEntry: Codable, Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let method: String
    public let path: String
    public let statusCode: Int?
    public let durationMs: Int
    public let retries: Int
    public let cfRay: String?
    public let error: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        method: String,
        path: String,
        statusCode: Int?,
        durationMs: Int,
        retries: Int,
        cfRay: String?,
        error: String?
    ) {
        self.id = id
        self.timestamp = timestamp
        self.method = method
        self.path = DiagnosticRedactor.redact(path)
        self.statusCode = statusCode
        self.durationMs = durationMs
        self.retries = retries
        self.cfRay = cfRay
        self.error = error.map(DiagnosticRedactor.redact)
    }
}

public struct ProxyTelemetry: Codable, Sendable {
    public var listeningPort: UInt16
    public var activeStreamKey: String?
    public var resolvedRedirectHost: String?
    public var cachedBlocks: Int
    public var cacheHitBlocks: Int
    public var networkFetchBlocks: Int
    public var hedgedRetries: Int
    public var diskUsageBytes: UInt64

    public init(
        listeningPort: UInt16 = 0,
        activeStreamKey: String? = nil,
        resolvedRedirectHost: String? = nil,
        cachedBlocks: Int = 0,
        cacheHitBlocks: Int = 0,
        networkFetchBlocks: Int = 0,
        hedgedRetries: Int = 0,
        diskUsageBytes: UInt64 = 0
    ) {
        self.listeningPort = listeningPort
        self.activeStreamKey = activeStreamKey
        self.resolvedRedirectHost = resolvedRedirectHost
        self.cachedBlocks = cachedBlocks
        self.cacheHitBlocks = cacheHitBlocks
        self.networkFetchBlocks = networkFetchBlocks
        self.hedgedRetries = hedgedRetries
        self.diskUsageBytes = diskUsageBytes
    }
}

public struct PlayerTelemetry: Codable, Sendable {
    public var engineName: String
    public var itemTitle: String
    public var isPlaying: Bool
    public var positionSeconds: Double
    public var durationSeconds: Double
    public var bufferedSeconds: Double
    public var playbackRate: Float
    public var audioTrack: String
    public var subtitleTrack: String
    public var danmakuCount: Int

    public init(
        engineName: String = "Idle",
        itemTitle: String = "",
        isPlaying: Bool = false,
        positionSeconds: Double = 0,
        durationSeconds: Double = 0,
        bufferedSeconds: Double = 0,
        playbackRate: Float = 1.0,
        audioTrack: String = "",
        subtitleTrack: String = "",
        danmakuCount: Int = 0
    ) {
        self.engineName = engineName
        self.itemTitle = itemTitle
        self.isPlaying = isPlaying
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.bufferedSeconds = bufferedSeconds
        self.playbackRate = playbackRate
        self.audioTrack = audioTrack
        self.subtitleTrack = subtitleTrack
        self.danmakuCount = danmakuCount
    }
}

public struct DiagnosticSnapshot: Codable, Sendable {
    public let generatedAt: Date
    public let logs: [DiagnosticLogEntry]
    public let httpTraces: [HTTPTraceEntry]
    public let proxy: ProxyTelemetry
    public let player: PlayerTelemetry
}

/// Ensures secrets (Emby tokens, passwords, danmaku URL tokens) never appear in logs or web debug output.
public enum DiagnosticRedactor {
    public static func redact(_ input: String) -> String {
        var result = input
        let patterns: [(String, String)] = [
            (#"(?i)(api_key|token|password|pw|secret)=([^&\s"]+)"#, "$1=***"),
            (#"(?i)(Token=")([^"]+)(")"#, "$1***$3"),
            (#"(?i)(X-Emby-Token:\s*)(\S+)"#, "$1***")
        ]
        for (pattern, template) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(result.startIndex..., in: result)
                result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: template)
            }
        }
        return result
    }
}

/// Central ring-buffered telemetry hub consumed by both the in-app Debug Sheet
/// and the LAN Web Debug Console (so Windows users can live-debug without Xcode).
public actor DiagnosticHub {
    public static let shared = DiagnosticHub()

    private let maxLogs = 300
    private let maxTraces = 150
    private var logs: [DiagnosticLogEntry] = []
    private var traces: [HTTPTraceEntry] = []
    private var proxy = ProxyTelemetry()
    private var player = PlayerTelemetry()

    public init() {}

    public func log(_ level: LogLevel, category: String, _ message: String) {
        logs.append(DiagnosticLogEntry(level: level, category: category, message: message))
        if logs.count > maxLogs {
            logs.removeFirst(logs.count - maxLogs)
        }
    }

    public func recordHTTP(_ trace: HTTPTraceEntry) {
        traces.append(trace)
        if traces.count > maxTraces {
            traces.removeFirst(traces.count - maxTraces)
        }
    }

    public func updateProxy(_ transform: @Sendable (inout ProxyTelemetry) -> Void) {
        transform(&proxy)
    }

    public func updatePlayer(_ transform: @Sendable (inout PlayerTelemetry) -> Void) {
        transform(&player)
    }

    public func snapshot() -> DiagnosticSnapshot {
        DiagnosticSnapshot(
            generatedAt: Date(),
            logs: logs,
            httpTraces: traces,
            proxy: proxy,
            player: player
        )
    }

    public func clear() {
        logs.removeAll()
        traces.removeAll()
    }
}
