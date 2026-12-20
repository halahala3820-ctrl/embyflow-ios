import Foundation

/// Main-route content safety filter & authentic Chinese library name mapper.
///
/// Key business rule:
/// - Adult / Category-III / explicit content filtering is strictly enforced **ONLY on the Primary Route**
///   (`profile.isOnPrimaryRoute == true`, i.e., `activeRouteIndex == 0`).
/// - Backup routes (`activeRouteIndex > 0`) are **NOT filtered** so alternative routes remain unrestricted.
public enum ContentFilterPolicy {
    /// Ratings that unambiguously denote Category-III / explicit adult content.
    /// Regular mainstream ratings (e.g. PG, PG-13, R, TV-MA) are intentionally preserved.
    private static let blockedRatings: Set<String> = [
        "III", "CAT III", "CAT-III", "CAT.III", "CAT3", "HK-III", "HK-CAT3",
        "NC-17", "NC17", "X", "XX", "XXX",
        "R18", "R-18", "R18+", "18+", "ADULT", "ADULTS ONLY", "EROTICA",
        "三级", "三级片", "限制级", "成人", "情色"
    ]

    /// Substring keywords checked against Genres and Tags (case-insensitive).
    private static let blockedGenreOrTagKeywords: [String] = [
        "三级", "情色", "色情", "伦理", "成人", "黄片", "里番", "福利", "写真",
        "无码", "有码", "粉红电影",
        "erotica", "erotic", "porn", "pornography", "adult", "hentai", "nsfw",
        "softcore", "hardcore", "sexploitation", "pink film"
    ]

    /// Substring keywords checked against Library / Item Titles (case-insensitive).
    /// Chosen carefully to avoid false positives on mainstream cinema.
    private static let blockedTitleKeywords: [String] = [
        "三级片", "三级电影", "黄片", "色情", "情色电影", "情色片", "伦理片", "成人片", "成人电影",
        "成人视频", "成人动漫", "里番", "福利片", "福利姬", "无码", "有码",
        "麻豆传媒", "糖心vlog", "天美传媒", "蜜桃传媒", "星空传媒", "91制片厂", "肉蒲团", "玉蒲团",
        "porn", "porno", "hentai", "nsfw", "erotica", "sexploitation"
    ]

    /// Short ASCII tokens matched ONLY on whole-word boundaries (prevents "Avatar"/"Travel"/"Wave" matching "av").
    private static let blockedWholeWordTokens: Set<String> = [
        "av", "jav", "xxx", "r18", "nsfw", "porn", "hentai", "cat3"
    ]

    /// Filters a list of Emby items or libraries according to the active route policy.
    /// Primary route (`activeRouteIndex == 0`): filters blocked adult/Category-III content.
    /// Backup routes (`activeRouteIndex > 0`): returns all items untouched.
    public static func filter(_ items: [MediaItem], for profile: ServerProfile) -> [MediaItem] {
        guard profile.isOnPrimaryRoute else { return items }
        return items.filter { !isBlocked($0) }
    }

    public static func filterPage(_ page: ItemsPage, for profile: ServerProfile) -> ItemsPage {
        guard profile.isOnPrimaryRoute else { return page }
        let filtered = page.items.filter { !isBlocked($0) }
        let removedCount = page.items.count - filtered.count
        let adjustedTotal = page.totalRecordCount.map { max(filtered.count, $0 - removedCount) }
        return ItemsPage(items: filtered, totalRecordCount: adjustedTotal, startIndex: page.startIndex)
    }

    /// Returns `true` if the item or library should be excluded under the Primary Route safety policy.
    public static func isBlocked(_ item: MediaItem) -> Bool {
        // 1. Official Rating check (Category-III / NC-17 / XXX / R18 / 18+)
        if let rating = item.officialRating?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rating.isEmpty {
            let upper = rating.uppercased()
            if blockedRatings.contains(upper) || blockedRatings.contains(rating) {
                return true
            }
            // Match forms like "HK-III" or "Cat III"
            if upper.contains("CAT-III") || upper.contains("CAT III") || upper.contains("NC-17") || upper.contains("R18") || upper.contains("XXX") {
                return true
            }
        }

        // 2. Genres & Tags check
        let labels = (item.genres ?? []) + (item.tags ?? [])
        for raw in labels {
            let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.isEmpty { continue }
            if blockedGenreOrTagKeywords.contains(where: { lower.contains($0) }) {
                return true
            }
            if containsBlockedWholeWord(lower) {
                return true
            }
        }

        // 3. Name & OriginalTitle check (works for both Media Libraries and individual Movies/Series)
        let titles = [item.name, item.originalTitle ?? "", item.seriesName ?? ""]
        for raw in titles {
            let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.isEmpty { continue }
            if blockedTitleKeywords.contains(where: { lower.contains($0) }) {
                return true
            }
            if containsBlockedWholeWord(lower) {
                return true
            }
        }

        return false
    }

    private static func containsBlockedWholeWord(_ lowerText: String) -> Bool {
        let tokens = lowerText.components(separatedBy: CharacterSet.alphanumerics.inverted)
        for token in tokens where !token.isEmpty {
            if blockedWholeWordTokens.contains(token) {
                return true
            }
        }
        return false
    }
}

/// Maps stiff Emby library folder names (e.g. "华语电影", "华语剧集", "纪录片剧集")
/// into natural Chinese streaming app category names ("国产电影", "国产剧", "纪录片").
public enum LibraryDisplayMapper {
    private static let exactMap: [String: String] = [
        "华语电影": "国产电影",
        "华语剧集": "国产剧",
        "华语电视剧": "国产剧",
        "欧美剧集": "欧美剧",
        "亚洲剧集": "亚洲剧",
        "日韩剧集": "日韩剧",
        "港台剧集": "港台剧",
        "纪录片剧集": "纪录片",
        "综艺节目": "综艺",
        "儿童剧集": "少儿",
        "动漫剧集": "番剧",
        "国产动漫": "国漫",
        "日韩动漫": "日漫",
        "全库追新": "热播追新",
        "Movies": "电影",
        "TV Shows": "电视剧"
    ]

    public static func displayName(for rawName: String) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rawName }
        if let mapped = exactMap[trimmed] {
            return mapped
        }
        var result = trimmed.replacingOccurrences(of: "华语", with: "国产")
        if result.hasSuffix("剧集") && result.count > 2 {
            result = String(result.dropLast(1))
        }
        return result
    }
}
