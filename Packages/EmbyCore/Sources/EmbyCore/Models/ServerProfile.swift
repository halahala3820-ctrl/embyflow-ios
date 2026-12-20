import Foundation

/// A single Emby server account with support for multiple routes (main + backups)
/// so switching routes keeps the active session intact without re-logging in.
public struct ServerProfile: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var routes: [String]
    public var activeRouteIndex: Int
    public var userId: String
    public var username: String
    public var serverId: String
    public var deviceId: String
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        routes: [String],
        activeRouteIndex: Int = 0,
        userId: String = "",
        username: String = "",
        serverId: String = "",
        deviceId: String = UUID().uuidString,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.routes = routes.map { URLNormalizer.normalizeBaseURL($0) }.filter { !$0.isEmpty }
        self.activeRouteIndex = max(0, min(activeRouteIndex, max(0, self.routes.count - 1)))
        self.userId = userId
        self.username = username
        self.serverId = serverId
        self.deviceId = deviceId
        self.createdAt = createdAt
    }

    public var activeBaseURL: String {
        guard !routes.isEmpty else { return "" }
        let idx = max(0, min(activeRouteIndex, routes.count - 1))
        return routes[idx]
    }

    /// True when the profile is currently using its Primary Route (index 0).
    /// Content safety filtering is enforced on the primary route only; backup routes remain unrestricted.
    public var isOnPrimaryRoute: Bool {
        activeRouteIndex == 0
    }

    public var isLoggedIn: Bool {
        !userId.isEmpty && !activeBaseURL.isEmpty
    }

    /// Preset main route (host only — never stores credentials).
    public static let defaultPresetRoute = "https://v1.uhdnow.com"
}

/// Normalizes user-entered server URLs, ports, and reverse-proxy subpaths.
public enum URLNormalizer {
    public static func normalizeBaseURL(_ raw: String, port: Int? = nil) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        if !trimmed.contains("://") {
            trimmed = "https://\(trimmed)"
        }

        guard var components = URLComponents(string: trimmed) else {
            return trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }

        if let effectivePort = port ?? components.port, effectivePort > 0, effectivePort <= 65535 {
            let isDefaultHTTP = components.scheme?.lowercased() == "http" && effectivePort == 80
            let isDefaultHTTPS = components.scheme?.lowercased() == "https" && effectivePort == 443
            components.port = (isDefaultHTTP || isDefaultHTTPS) ? nil : effectivePort
        }

        // Trim trailing slash from path while preserving reverse-proxy subpaths (e.g. /emby)
        while components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        components.query = nil
        components.fragment = nil

        return components.string ?? trimmed
    }

    /// Builds an API URL by appending an Emby path. Automatically avoids duplicate `/emby` prefixes.
    public static func apiURL(base: String, path: String, query: [(String, String)] = []) -> URL? {
        let normalizedBase = normalizeBaseURL(base)
        guard !normalizedBase.isEmpty else { return nil }

        let cleanPath = path.hasPrefix("/") ? path : "/\(path)"
        let needsEmbyPrefix = !normalizedBase.lowercased().hasSuffix("/emby")
            && !cleanPath.lowercased().hasPrefix("/emby/")
        let fullPath = needsEmbyPrefix ? "/emby\(cleanPath)" : cleanPath

        guard var components = URLComponents(string: normalizedBase + fullPath) else {
            return nil
        }

        if !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        }
        return components.url
    }

    /// Returns `scheme://host:port` origin string for strict token-isolation checks on 302 redirects.
    public static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased() else {
            return nil
        }
        let defaultPort = (scheme == "https") ? 443 : (scheme == "http" ? 80 : nil)
        let effectivePort = url.port ?? defaultPort
        if let effectivePort {
            return "\(scheme)://\(host):\(effectivePort)"
        }
        return "\(scheme)://\(host)"
    }
}

/// Ensures Emby auth tokens are ONLY sent to the Emby server's exact origin,
/// never leaked to third-party CDN / cloud-drive hosts after a 302 redirect.
public struct OriginTokenPolicy: Sendable {
    public let allowedOrigin: String
    public let token: String

    public init?(serverBaseURL: String, token: String) {
        guard let url = URL(string: URLNormalizer.normalizeBaseURL(serverBaseURL)),
              let origin = URLNormalizer.origin(of: url) else {
            return nil
        }
        self.allowedOrigin = origin
        self.token = token
    }

    public func shouldAttachToken(for targetURL: URL) -> Bool {
        guard !token.isEmpty, let targetOrigin = URLNormalizer.origin(of: targetURL) else {
            return false
        }
        return targetOrigin == allowedOrigin
    }
}
