import Foundation

/// Pure-Swift helpers for search history deduplication and display-aware image thumbnail budgets.
public enum SearchHistoryManager {
    public static let maxEntries = 12

    public static func record(_ term: String, into existing: [String]) -> [String] {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return existing }
        var list = existing.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }
        list.insert(trimmed, at: 0)
        if list.count > maxEntries {
            list.removeSubrange(maxEntries..<list.count)
        }
        return list
    }

    public static func remove(_ term: String, from existing: [String]) -> [String] {
        existing.filter { $0.caseInsensitiveCompare(term) != .orderedSame }
    }
}

public enum ImageSizeTier: String, Sendable {
    case avatar      // 180px max edge
    case poster      // 420px max edge
    case wideCard    // 680px max edge
    case backdrop    // 1400px max edge

    public var maxPixelSize: Int {
        switch self {
        case .avatar: return 180
        case .poster: return 420
        case .wideCard: return 680
        case .backdrop: return 1400
        }
    }

    /// Infers an appropriate client-side ImageIO downsampling pixel cap from the Emby URL query (`maxWidth`).
    /// Critical for servers like v1.uhdnow.com that ignore `maxWidth` and serve ~1 MB full-res JPEGs.
    public static func infer(from url: URL) -> ImageSizeTier {
        if let comp = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let raw = comp.queryItems?.first(where: { $0.name.lowercased() == "maxwidth" })?.value,
           let w = Int(raw) {
            if w <= 240 { return .avatar }
            if w <= 480 { return .poster }
            if w <= 720 { return .wideCard }
            return .backdrop
        }
        if url.path.lowercased().contains("/backdrop") {
            return .backdrop
        }
        return .poster
    }

    /// Deterministic safe filename for compressed thumbnail disk caching.
    public static func cacheFilename(for url: URL, tier: ImageSizeTier) -> String {
        // Stable FNV-1a 64-bit hash so filenames are short, collision-free, and consistent across launches
        var hash: UInt64 = 14695981039346656037
        for byte in url.absoluteString.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return "\(tier.rawValue)_\(String(hash, radix: 16)).jpg"
    }
}
