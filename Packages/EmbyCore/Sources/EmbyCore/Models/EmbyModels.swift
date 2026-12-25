import Foundation

public struct PublicSystemInfo: Codable, Sendable {
    public let serverName: String?
    public let version: String?
    public let id: String?
    public let productName: String?

    enum CodingKeys: String, CodingKey {
        case serverName = "ServerName"
        case version = "Version"
        case id = "Id"
        case productName = "ProductName"
    }
}

public struct EmbyUser: Codable, Sendable {
    public let id: String
    public let name: String

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
    }
}

public struct AuthResponse: Codable, Sendable {
    public let user: EmbyUser
    public let accessToken: String
    public let serverId: String?

    enum CodingKeys: String, CodingKey {
        case user = "User"
        case accessToken = "AccessToken"
        case serverId = "ServerId"
    }
}

public struct ItemsPage: Codable, Sendable {
    public let items: [MediaItem]
    public let totalRecordCount: Int?
    public let startIndex: Int?

    public init(items: [MediaItem], totalRecordCount: Int? = nil, startIndex: Int? = nil) {
        self.items = items
        self.totalRecordCount = totalRecordCount
        self.startIndex = startIndex
    }

    enum CodingKeys: String, CodingKey {
        case items = "Items"
        case totalRecordCount = "TotalRecordCount"
        case startIndex = "StartIndex"
    }
}

public struct UserItemData: Codable, Hashable, Sendable {
    public var playbackPositionTicks: Int64?
    public var playedPercentage: Double?
    public var playCount: Int?
    public var isFavorite: Bool?
    public var played: Bool?
    public var unplayedItemCount: Int?

    enum CodingKeys: String, CodingKey {
        case playbackPositionTicks = "PlaybackPositionTicks"
        case playedPercentage = "PlayedPercentage"
        case playCount = "PlayCount"
        case isFavorite = "IsFavorite"
        case played = "Played"
        case unplayedItemCount = "UnplayedItemCount"
    }

    public var resumeSeconds: Double {
        Double(playbackPositionTicks ?? 0) / 10_000_000.0
    }
}

public struct PersonRef: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let role: String?
    public let type: String?
    public let primaryImageTag: String?

    public init(id: String, name: String, role: String? = nil, type: String? = nil, primaryImageTag: String? = nil) {
        self.id = id
        self.name = name
        self.role = role
        self.type = type
        self.primaryImageTag = primaryImageTag
    }

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case role = "Role"
        case type = "Type"
        case primaryImageTag = "PrimaryImageTag"
    }
}

public struct ChapterInfo: Codable, Hashable, Sendable {
    public let startPositionTicks: Int64?
    public let name: String?
    public let markerType: String?

    enum CodingKeys: String, CodingKey {
        case startPositionTicks = "StartPositionTicks"
        case name = "Name"
        case markerType = "MarkerType"
    }

    public var startSeconds: Double {
        Double(startPositionTicks ?? 0) / 10_000_000.0
    }
}

public struct MediaStream: Codable, Identifiable, Hashable, Sendable {
    public var id: String { "\(type ?? "Stream")-\(index)" }
    public let index: Int
    public let type: String?
    public let codec: String?
    public let language: String?
    public let displayTitle: String?
    public let title: String?
    public let isDefault: Bool?
    public let isExternal: Bool?
    public let deliveryUrl: String?
    public let width: Int?
    public let height: Int?
    public let bitRate: Int?
    public let channels: Int?
    public let videoRange: String?
    public let videoRangeType: String?
    public let codecTag: String?

    enum CodingKeys: String, CodingKey {
        case index = "Index"
        case type = "Type"
        case codec = "Codec"
        case language = "Language"
        case displayTitle = "DisplayTitle"
        case title = "Title"
        case isDefault = "IsDefault"
        case isExternal = "IsExternal"
        case deliveryUrl = "DeliveryUrl"
        case width = "Width"
        case height = "Height"
        case bitRate = "BitRate"
        case channels = "Channels"
        case videoRange = "VideoRange"
        case videoRangeType = "VideoRangeType"
        case codecTag = "CodecTag"
    }

    public var readableLabel: String {
        if let displayTitle, !displayTitle.isEmpty { return displayTitle }
        let parts = [title, language?.uppercased(), codec?.uppercased()].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? "轨道 #\(index)" : parts.joined(separator: " · ")
    }
}

public struct MediaSource: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String?
    public let container: String?
    public let size: Int64?
    public let bitrate: Int?
    public let runTimeTicks: Int64?
    public let supportsDirectPlay: Bool?
    public let supportsDirectStream: Bool?
    public let directStreamUrl: String?
    public let mediaStreams: [MediaStream]?
    public let eTag: String?

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case container = "Container"
        case size = "Size"
        case bitrate = "Bitrate"
        case runTimeTicks = "RunTimeTicks"
        case supportsDirectPlay = "SupportsDirectPlay"
        case supportsDirectStream = "SupportsDirectStream"
        case directStreamUrl = "DirectStreamUrl"
        case mediaStreams = "MediaStreams"
        case eTag = "ETag"
    }

    public var videoStreams: [MediaStream] {
        (mediaStreams ?? []).filter { $0.type == "Video" }
    }

    public var audioStreams: [MediaStream] {
        (mediaStreams ?? []).filter { $0.type == "Audio" }
    }

    public var subtitleStreams: [MediaStream] {
        (mediaStreams ?? []).filter { $0.type == "Subtitle" }
    }

    /// True when the source requires KSPlayer / FFmpeg / libmpv instead of Apple's built-in AVPlayer
    /// (e.g., MKV containers, DTS/TrueHD/EAC3 audio, or ASS/PGS subtitles common on 4K UHD Emby servers).
    public var requiresEnhancedPlayer: Bool {
        let c = (container ?? "").lowercased()
        let enhancedContainers: Set<String> = ["mkv", "webm", "avi", "flv", "ts", "m2ts", "rmvb", "wmv"]
        if enhancedContainers.contains(c) { return true }

        let enhancedVideo: Set<String> = ["vp8", "vp9", "av1", "mpeg2video", "vc1", "hevc", "h265"]
        if videoStreams.contains(where: { stream in
            if enhancedVideo.contains((stream.codec ?? "").lowercased()) {
                return true
            }
            let range = (stream.videoRangeType ?? stream.videoRange ?? "").uppercased()
            return range.contains("DOVI") || range.contains("DOLBY") || range.contains("HDR")
        }) {
            return true
        }

        let enhancedAudio: Set<String> = ["dts", "dca", "truehd", "flac", "opus", "vorbis", "eac3", "ac3"]
        if audioStreams.contains(where: { enhancedAudio.contains(($0.codec ?? "").lowercased()) }) {
            return true
        }

        let enhancedSubs: Set<String> = ["ass", "ssa", "pgssub", "hdmv_pgs_subtitle", "dvdsub", "subrip", "srt"]
        if subtitleStreams.contains(where: { $0.isExternal == true || enhancedSubs.contains(($0.codec ?? "").lowercased()) }) {
            return true
        }

        return false
    }

    public var specBadges: [String] {
        var badges: [String] = []
        if let v = videoStreams.first {
            if let w = v.width {
                if w >= 3800 { badges.append("4K") }
                else if w >= 1900 { badges.append("1080P") }
                else if w >= 1200 { badges.append("720P") }
            }
            let range = (v.videoRangeType ?? v.videoRange ?? "").uppercased()
            if range.contains("DOVI") || range.contains("DOLBY") {
                badges.append("杜比视界")
            } else if range.contains("HDR") {
                badges.append("HDR")
            }
            if let codec = v.codec?.uppercased(), !codec.isEmpty {
                badges.append(codec == "HEVC" ? "HEVC" : codec)
            }
        }
        if let a = audioStreams.first {
            if let title = a.displayTitle?.uppercased(), title.contains("ATMOS") {
                badges.append("Atmos")
            } else if let ch = a.channels {
                if ch >= 8 { badges.append("7.1") }
                else if ch >= 6 { badges.append("5.1") }
            }
        }
        if let bitrate, bitrate > 0 {
            let mbps = Double(bitrate) / 1_000_000.0
            badges.append(String(format: "%.1f Mbps", mbps))
        }
        return badges
    }

    public var shortVersionLabel: String {
        var parts: [String] = []
        if let v = videoStreams.first, let w = v.width {
            if w >= 3800 { parts.append("4K") }
            else if w >= 1900 { parts.append("1080p") }
            else { parts.append("\(w)p") }
        }
        if let container, !container.isEmpty {
            parts.append(container.uppercased())
        }
        if let size, size > 0 {
            let gb = Double(size) / 1_073_741_824.0
            parts.append(String(format: "%.1f GB", gb))
        }
        if parts.isEmpty {
            return name ?? id
        }
        return parts.joined(separator: " · ")
    }

    /// Selects the highest-resolution / highest-bitrate source by default (prefers 4K over 1080p).
    public static func bestQuality(in sources: [MediaSource]) -> MediaSource? {
        sources.max { a, b in
            let aw = a.videoStreams.first?.width ?? 0
            let bw = b.videoStreams.first?.width ?? 0
            if aw != bw { return aw < bw }
            return (a.bitrate ?? 0) < (b.bitrate ?? 0)
        }
    }
}

public struct MediaItem: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let originalTitle: String?
    public let type: String
    public let collectionType: String?
    public let overview: String?
    public let productionYear: Int?
    public let communityRating: Double?
    public let officialRating: String?
    public let runTimeTicks: Int64?
    public let seriesId: String?
    public let seriesName: String?
    public let seasonId: String?
    public let seasonName: String?
    public let parentIndexNumber: Int?
    public let indexNumber: Int?
    public let genres: [String]?
    public let tags: [String]?
    public let imageTags: [String: String]?
    public let backdropImageTags: [String]?
    public let parentBackdropImageTags: [String]?
    public let parentBackdropItemId: String?
    public let seriesPrimaryImageTag: String?
    public let userData: UserItemData?
    public let people: [PersonRef]?
    public let mediaSources: [MediaSource]?
    public let chapters: [ChapterInfo]?
    public let providerIds: [String: String]?

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case originalTitle = "OriginalTitle"
        case type = "Type"
        case collectionType = "CollectionType"
        case overview = "Overview"
        case productionYear = "ProductionYear"
        case communityRating = "CommunityRating"
        case officialRating = "OfficialRating"
        case runTimeTicks = "RunTimeTicks"
        case seriesId = "SeriesId"
        case seriesName = "SeriesName"
        case seasonId = "SeasonId"
        case seasonName = "SeasonName"
        case parentIndexNumber = "ParentIndexNumber"
        case indexNumber = "IndexNumber"
        case genres = "Genres"
        case tags = "Tags"
        case imageTags = "ImageTags"
        case backdropImageTags = "BackdropImageTags"
        case parentBackdropImageTags = "ParentBackdropImageTags"
        case parentBackdropItemId = "ParentBackdropItemId"
        case seriesPrimaryImageTag = "SeriesPrimaryImageTag"
        case userData = "UserData"
        case people = "People"
        case mediaSources = "MediaSources"
        case chapters = "Chapters"
        case providerIds = "ProviderIds"
    }

    public var displayTitle: String {
        if type == "Episode", let seriesName, !seriesName.isEmpty {
            return seriesName
        }
        return name
    }

    /// Natural Chinese display name for Emby media libraries (e.g. "华语剧集" -> "国产剧").
    public var localizedLibraryName: String {
        LibraryDisplayMapper.displayName(for: name)
    }

    public var episodeCode: String? {
        guard type == "Episode" else { return nil }
        if let s = parentIndexNumber, let e = indexNumber {
            return String(format: "S%02dE%02d", s, e)
        }
        if let e = indexNumber {
            return "第 \(e) 集"
        }
        return nil
    }

    public var episodeSubtitle: String? {
        guard type == "Episode" else { return nil }
        if let code = episodeCode {
            return "\(code) · \(name)"
        }
        return name
    }

    public var runtimeSeconds: Double {
        Double(runTimeTicks ?? 0) / 10_000_000.0
    }

    public var isPlayable: Bool {
        type == "Movie" || type == "Episode" || type == "Video"
    }

    /// Returns true if the item has a 4K / 2160p media source or explicit 4K / UHD metadata.
    public var isLikely4K: Bool {
        if let sources = mediaSources, !sources.isEmpty {
            if sources.contains(where: { src in
                (src.videoStreams.first?.width ?? 0) >= 3000 || src.specBadges.contains("4K")
            }) {
                return true
            }
        }
        let haystack = "\(name) \(originalTitle ?? "") \((tags ?? []).joined(separator: " "))".lowercased()
        return haystack.contains("4k") || haystack.contains("2160p") || haystack.contains("uhd")
    }

    /// Crisp top-left poster badge ("杜比" / "4K") when media specs are available.
    public var posterQualityBadge: String? {
        if let sources = mediaSources, !sources.isEmpty {
            let allBadges = sources.flatMap(\.specBadges)
            if allBadges.contains("杜比视界") || allBadges.contains("Dolby Vision") {
                return "杜比"
            }
            if allBadges.contains("4K") {
                return "4K"
            }
        }
        if isLikely4K {
            return "4K"
        }
        return nil
    }

    public var isBrowsableLibrary: Bool {
        let excluded: Set<String> = ["livetv", "music", "audiobooks", "books", "playlists", "folders"]
        return !excluded.contains((collectionType ?? "").lowercased())
    }

    public static func offlinePlaceholder(from record: OfflineDownloadRecord) -> MediaItem {
        MediaItem(
            id: record.itemId,
            name: record.subtitle ?? record.title,
            originalTitle: nil,
            type: record.seriesId == nil ? "Movie" : "Episode",
            collectionType: nil,
            overview: nil,
            productionYear: nil,
            communityRating: nil,
            officialRating: nil,
            runTimeTicks: record.runtimeTicks,
            seriesId: record.seriesId,
            seriesName: record.seriesId == nil ? nil : record.title,
            seasonId: nil,
            seasonName: nil,
            parentIndexNumber: nil,
            indexNumber: nil,
            genres: nil,
            tags: nil,
            imageTags: nil,
            backdropImageTags: nil,
            parentBackdropImageTags: nil,
            parentBackdropItemId: nil,
            seriesPrimaryImageTag: nil,
            userData: nil,
            people: nil,
            mediaSources: nil,
            chapters: nil,
            providerIds: nil
        )
    }
}

public struct PlaybackInfoResponse: Codable, Sendable {
    public let mediaSources: [MediaSource]
    public let playSessionId: String?

    enum CodingKeys: String, CodingKey {
        case mediaSources = "MediaSources"
        case playSessionId = "PlaySessionId"
    }
}

public enum EmbyFormatter {
    public static func clock(seconds: Double) -> String {
        guard seconds.isFinite && seconds > 0 else { return "00:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    public static func clock(ticks: Int64?) -> String {
        clock(seconds: Double(ticks ?? 0) / 10_000_000.0)
    }

    public static func bytes(_ count: UInt64) -> String {
        let gb = Double(count) / 1_073_741_824.0
        if gb >= 1.0 { return String(format: "%.2f GB", gb) }
        let mb = Double(count) / 1_048_576.0
        if mb >= 1.0 { return String(format: "%.1f MB", mb) }
        let kb = Double(count) / 1024.0
        if kb >= 1.0 { return String(format: "%.0f KB", kb) }
        return "\(count) B"
    }

    public static func speed(bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite && bytesPerSecond > 0 else { return "0 KB/s" }
        let mb = bytesPerSecond / 1_048_576.0
        if mb >= 1.0 { return String(format: "%.1f MB/s", mb) }
        let kb = bytesPerSecond / 1024.0
        if kb >= 1.0 { return String(format: "%.0f KB/s", kb) }
        return "\(Int(bytesPerSecond)) B/s"
    }
}
