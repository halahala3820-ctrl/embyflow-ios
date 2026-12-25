import Foundation

public struct AppReleaseInfo: Sendable, Equatable {
    public let tagName: String
    public let buildNumber: Int
    public let title: String
    public let notes: String
    public let publishedAt: String
    public let ipaDownloadURL: URL
    public let altStoreSourceURL: URL
    public let hasNewerBuild: Bool
}

/// Checks GitHub Releases (`halahala3820-ctrl/embyflow-ios`) for newer builds and generates
/// 1-tap SideStore / AltStore update links so iPad/iPhone users can update without a USB cable.
public enum AppUpdateService {
    public static let repoSlug = "halahala3820-ctrl/embyflow-ios"
    public static let altStoreSourceURLString = "https://github.com/\(repoSlug)/releases/download/latest/altstore-source.json"
    public static let directIPADownloadURLString = "https://github.com/\(repoSlug)/releases/download/latest/EmbyFlow-unsigned.ipa"

    public static var currentVersionLabel: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "v\(short) (Build \(build))"
    }

    public static var currentBuildNumber: Int {
        Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1") ?? 1
    }

    public static var sideStoreSubscribeURL: URL? {
        guard let encoded = altStoreSourceURLString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return nil
        }
        return URL(string: "sidestore://source?url=\(encoded)")
    }

    public static var altStoreSubscribeURL: URL? {
        guard let encoded = altStoreSourceURLString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return nil
        }
        return URL(string: "altstore://source?url=\(encoded)")
    }

    public static func checkLatestRelease() async throws -> AppReleaseInfo {
        struct GHAsset: Decodable {
            let name: String
            let browser_download_url: String
        }
        struct GHRelease: Decodable {
            let tag_name: String
            let name: String?
            let body: String?
            let published_at: String?
            let assets: [GHAsset]?
        }

        let url = URL(string: "https://api.github.com/repos/\(repoSlug)/releases/latest")!
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("EmbyFlow-iOS", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw NSError(domain: "AppUpdateService", code: -1, userInfo: [NSLocalizedDescriptionKey: "暂未获取到云端版本信息，请检查网络"])
        }
        let release = try JSONDecoder().decode(GHRelease.self, from: data)
        let title = release.name ?? release.tag_name
        let notes = (release.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        // Extract numeric build from title/body (e.g. "Build 42")
        let remoteBuild = extractBuildNumber(from: "\(title) \(notes)") ?? 0
        let ipaURL = release.assets?
            .first(where: { $0.name.lowercased().hasSuffix(".ipa") })
            .flatMap { URL(string: $0.browser_download_url) }
            ?? URL(string: directIPADownloadURLString)!
        let sourceURL = release.assets?
            .first(where: { $0.name.lowercased().contains("altstore-source") })
            .flatMap { URL(string: $0.browser_download_url) }
            ?? URL(string: altStoreSourceURLString)!

        return AppReleaseInfo(
            tagName: release.tag_name,
            buildNumber: remoteBuild,
            title: title,
            notes: notes.isEmpty ? "包含最新播放器稳定性与传输加速优化。" : notes,
            publishedAt: String((release.published_at ?? "").prefix(10)),
            ipaDownloadURL: ipaURL,
            altStoreSourceURL: sourceURL,
            hasNewerBuild: remoteBuild > currentBuildNumber
        )
    }

    private static func extractBuildNumber(from text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: "(?i)build\\s*#?(\\d+)") else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 2 else { return nil }
        return Int(ns.substring(with: match.range(at: 1)))
    }
}
