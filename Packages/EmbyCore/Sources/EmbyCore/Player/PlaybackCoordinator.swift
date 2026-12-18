import Foundation

public enum PlaybackEnginePreference: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto = "自动（MKV/HDR 用 MPVKit · MP4 用系统）"
    case mpvKit = "MPVKit / libmpv（4K HDR MKV · ASS 字幕）"
    case avPlayer = "AVPlayer（省电 · 原生画中画/AirPlay）"

    public var id: String { rawValue }
}

public enum ActivePlaybackEngine: String, Equatable, Sendable {
    case mpvKit = "MPVKit (libmpv · VideoToolbox)"
    case avPlayer = "AVPlayer"
}

/// Pure-Swift playback routing, cross-episode track language inheritance,
/// and chapter/intro-skip logic (100% unit-testable offline).
public enum PlaybackRouter {
    public static func resolveEngine(
        preference: PlaybackEnginePreference,
        source: MediaSource,
        mpvAvailable: Bool
    ) -> ActivePlaybackEngine {
        guard mpvAvailable else { return .avPlayer }
        switch preference {
        case .mpvKit:
            return .mpvKit
        case .avPlayer:
            return .avPlayer
        case .auto:
            return source.requiresEnhancedPlayer ? .mpvKit : .avPlayer
        }
    }
}

public struct TrackSelectionResult: Equatable, Sendable {
    /// Emby `MediaStream.index` for UI highlight
    public let audioEmbyIndex: Int?
    /// 1-based mpv `aid`
    public let audioMpvId: Int?
    /// Emby `MediaStream.index` for UI highlight (`nil` = subtitles off)
    public let subtitleEmbyIndex: Int?
    /// 1-based mpv `sid` for internal subtitle tracks (`nil` if external or off)
    public let subtitleMpvId: Int?
    /// External subtitle stream if chosen subtitle is external
    public let externalSubtitle: MediaStream?
}

public enum TrackPreferenceMatcher {
    /// Normalizes common ISO-639-1/2/3 & Chinese/Japanese/English language tags into canonical buckets.
    public static func canonicalLanguage(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else { return nil }
        if ["chi", "zho", "zh", "zh-cn", "zh-hans", "chs", "sc", "cmn", "zh-tw", "zh-hant", "cht", "tc"].contains(trimmed) {
            return "zh"
        }
        if ["jpn", "ja", "jp"].contains(trimmed) { return "ja" }
        if ["eng", "en", "en-us", "en-gb"].contains(trimmed) { return "en" }
        if ["kor", "ko", "kr"].contains(trimmed) { return "ko" }
        return String(trimmed.prefix(3))
    }

    public static func selectInitialTracks(
        from source: MediaSource,
        preferredAudioLanguage: String?,
        preferredSubtitleLanguage: String?,
        subtitlesDisabled: Bool = false
    ) -> TrackSelectionResult {
        let audios = source.audioStreams
        let subs = source.subtitleStreams

        // Audio matching: preferred canonical language -> Emby default -> first audio
        let chosenAudioIdx: Int?
        if let targetAudio = canonicalLanguage(preferredAudioLanguage),
           let idx = audios.firstIndex(where: { canonicalLanguage($0.language) == targetAudio }) {
            chosenAudioIdx = idx
        } else if let defIdx = audios.firstIndex(where: { $0.isDefault == true }) {
            chosenAudioIdx = defIdx
        } else {
            chosenAudioIdx = audios.isEmpty ? nil : 0
        }

        let audioEmbyIndex = chosenAudioIdx.map { audios[$0].index }
        let audioMpvId = chosenAudioIdx.map { $0 + 1 }

        // Subtitle matching: disabled -> preferred language -> Chinese default -> Emby default
        if subtitlesDisabled || subs.isEmpty {
            return TrackSelectionResult(
                audioEmbyIndex: audioEmbyIndex,
                audioMpvId: audioMpvId,
                subtitleEmbyIndex: nil,
                subtitleMpvId: nil,
                externalSubtitle: nil
            )
        }

        let chosenSub: MediaStream?
        if let targetSub = canonicalLanguage(preferredSubtitleLanguage),
           let matched = subs.first(where: { canonicalLanguage($0.language) == targetSub }) {
            chosenSub = matched
        } else if let zh = subs.first(where: { canonicalLanguage($0.language) == "zh" }) {
            chosenSub = zh
        } else if let def = subs.first(where: { $0.isDefault == true }) {
            chosenSub = def
        } else {
            chosenSub = nil
        }

        guard let sub = chosenSub else {
            return TrackSelectionResult(
                audioEmbyIndex: audioEmbyIndex,
                audioMpvId: audioMpvId,
                subtitleEmbyIndex: nil,
                subtitleMpvId: nil,
                externalSubtitle: nil
            )
        }

        if sub.isExternal == true {
            return TrackSelectionResult(
                audioEmbyIndex: audioEmbyIndex,
                audioMpvId: audioMpvId,
                subtitleEmbyIndex: sub.index,
                subtitleMpvId: nil,
                externalSubtitle: sub
            )
        } else {
            let internalSubs = subs.filter { $0.isExternal != true }
            let mpvSid = internalSubs.firstIndex(where: { $0.index == sub.index }).map { $0 + 1 }
            return TrackSelectionResult(
                audioEmbyIndex: audioEmbyIndex,
                audioMpvId: audioMpvId,
                subtitleEmbyIndex: sub.index,
                subtitleMpvId: mpvSid,
                externalSubtitle: nil
            )
        }
    }

    public static func mpvAudioId(forEmbyIndex embyIndex: Int, in source: MediaSource) -> Int? {
        source.audioStreams.firstIndex(where: { $0.index == embyIndex }).map { $0 + 1 }
    }

    public static func mpvInternalSubtitleId(forEmbyIndex embyIndex: Int, in source: MediaSource) -> Int? {
        let internalSubs = source.subtitleStreams.filter { $0.isExternal != true }
        return internalSubs.firstIndex(where: { $0.index == embyIndex }).map { $0 + 1 }
    }
}

public struct IntroWindow: Equatable, Sendable {
    public let startSeconds: Double
    public let endSeconds: Double
    public let label: String

    public func contains(_ position: Double) -> Bool {
        position >= startSeconds && position < (endSeconds - 1.0)
    }
}

public enum ChapterNavigator {
    /// Detects an intro/opening window from Emby chapters or IntroSkipper markers.
    public static func detectIntroWindow(chapters: [ChapterInfo]?, duration: Double) -> IntroWindow? {
        guard let chapters, !chapters.isEmpty else { return nil }
        let sorted = chapters.sorted { $0.startSeconds < $1.startSeconds }

        // 1. Explicit Emby IntroSkipper marker types
        if let introStart = sorted.first(where: { ($0.markerType ?? "").lowercased() == "introstart" }) {
            let end = sorted.first(where: { ($0.markerType ?? "").lowercased() == "introend" })?.startSeconds
                ?? min(duration, introStart.startSeconds + 90)
            if end > introStart.startSeconds + 5 {
                return IntroWindow(startSeconds: introStart.startSeconds, endSeconds: end, label: "跳过片头")
            }
        }

        // 2. Named Opening/Intro chapter (common in anime & TV MKV rips)
        let introKeywords = ["intro", "opening", "op", "片头", "主题曲", "open"]
        for (idx, chapter) in sorted.enumerated() {
            let name = (chapter.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !name.isEmpty else { continue }
            let isIntroName = introKeywords.contains(where: { name == $0 || name.hasPrefix("\($0) ") || name.contains("片头") })
            if isIntroName, chapter.startSeconds < 360 {
                let nextStart = (idx + 1 < sorted.count) ? sorted[idx + 1].startSeconds : min(duration, chapter.startSeconds + 90)
                let length = nextStart - chapter.startSeconds
                if length >= 15 && length <= 210 {
                    return IntroWindow(startSeconds: chapter.startSeconds, endSeconds: nextStart, label: "跳过片头")
                }
            }
        }

        return nil
    }
}
