import Foundation

/// Unified HTTP status classification, retry backoff, and human-readable error messaging.
/// Absorbs the resilience discipline of embymini/status.rs and explicitly handles
/// Cloudflare origin errors (520-524) encountered on routes such as v1.uhdnow.com.
public enum HTTPStatusClass: Equatable, Sendable {
    case ok
    case auth       // 401
    case denied     // 403
    case missing    // 404, 410
    case busy       // 408, 425, 429, 502-504, 520-524 (Cloudflare)
    case failed     // other 5xx
    case rejected   // other 4xx
}

public enum HTTPStatusPolicy {
    public static let maxRetries = 2
    public static let defaultBackoffSeconds: [TimeInterval] = [0.5, 1.5]
    public static let maxRetryWaitSeconds: TimeInterval = 5.0
    public static let detailMaxLength = 120

    public static func classify(_ code: Int) -> HTTPStatusClass {
        switch code {
        case 200...399:
            return .ok
        case 401:
            return .auth
        case 403:
            return .denied
        case 404, 410:
            return .missing
        case 408, 425, 429, 502...504, 520...524:
            return .busy
        case 500...599:
            return .failed
        default:
            return .rejected
        }
    }

    /// Only retries transient proxy/upstream faults (never 408/504 timeouts).
    /// Non-idempotent POST requests only retry on 429 or connect failures before bytes are sent.
    public static func shouldRetry(statusCode: Int, isIdempotent: Bool) -> Bool {
        guard classify(statusCode) == .busy else { return false }
        if statusCode == 408 || statusCode == 504 { return false }
        return isIdempotent || statusCode == 429
    }

    public static func backoffDelay(attempt: Int, retryAfter: TimeInterval?) -> TimeInterval {
        if let retryAfter {
            return min(max(0, retryAfter), maxRetryWaitSeconds)
        }
        let idx = max(0, min(attempt, defaultBackoffSeconds.count - 1))
        return defaultBackoffSeconds[idx]
    }

    /// Parses `Retry-After` as integer seconds or IMF-fixdate HTTP date.
    public static func parseRetryAfter(header: String?, responseDateHeader: String? = nil, now: Date = Date()) -> TimeInterval? {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if let seconds = TimeInterval(raw) {
            return max(0, seconds)
        }
        guard let targetDate = parseHTTPDate(raw) else {
            return nil
        }
        let baseDate = responseDateHeader.flatMap(parseHTTPDate) ?? now
        return max(0, targetDate.timeIntervalSince(baseDate))
    }

    public static func describe(statusCode: Int, body: String = "") -> String {
        let base: String
        switch classify(statusCode) {
        case .ok:
            base = "成功"
        case .auth:
            base = "未登录或登录已失效"
        case .denied:
            base = "服务器拒绝访问"
        case .missing:
            base = "服务器上找不到该资源"
        case .busy where statusCode == 429:
            base = "请求过于频繁，服务器限流，请稍后再试"
        case .busy where (520...524).contains(statusCode):
            base = "节点回源异常（Cloudflare），请稍后重试或切换线路"
        case .busy:
            base = "服务器暂时不可用，请稍后再试"
        case .failed:
            base = "服务器内部出错"
        case .rejected:
            base = "请求被服务器拒绝"
        }

        let trimmed = sanitizeDetail(body)
        if !trimmed.isEmpty,
           trimmed.count <= detailMaxLength,
           let first = trimmed.first,
           !["<", "{", "["].contains(first) {
            return "\(base)（\(statusCode)）：\(trimmed)"
        }
        return "\(base)（\(statusCode)）"
    }

    private static func sanitizeDetail(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseHTTPDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value)
    }
}

public enum EmbyError: Error, LocalizedError, Equatable, Sendable {
    case invalidURL(String)
    case unauthorized
    case status(Int, String)
    case network(String)
    case decoding(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            return "无效的服务器地址：\(url)"
        case .unauthorized:
            return "未登录或登录已失效，请重新登录"
        case .status(let code, let body):
            return HTTPStatusPolicy.describe(statusCode: code, body: body)
        case .network(let message):
            return message
        case .decoding(let detail):
            return "服务器响应解析失败：\(detail)"
        }
    }
}
