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

/// Decides the clean playback start position so finished or near-finished episodes
/// (e.g. >= 95% or within 15s of the end) ALWAYS restart from 00:00 instead of 100%!
public enum PlaybackResumePolicy {
    public static func effectiveStartSeconds(resumeSeconds: Double?, duration: Double) -> Double {
        guard let raw = resumeSeconds, raw.isFinite, raw > 5 else { return 0 }
        if duration > 30 {
            if raw >= (duration - 15.0) || (raw / duration) >= 0.95 {
                return 0
            }
        }
        return max(0, raw)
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
    /// Normalizes common ISO-639-1/2/3 & compound Chinese/Japanese/English language tags
    /// (including `zh & en`, `zh-Hans & en`, `zh & de`, `chi`, `chs`, `cht`) into canonical buckets.
    public static func canonicalLanguage(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else { return nil }
        let zhSet: Set<String> = ["chi", "zho", "zh", "zh-cn", "zh-hans", "chs", "sc", "cmn", "zh-tw", "zh-hant", "cht", "tc", "yue"]
        if zhSet.contains(trimmed) {
            return "zh"
        }
        // Compound bilingual tags such as "zh & en", "zh-Hans & en", "zh & de", "chi/eng"
        let parts = trimmed
            .components(separatedBy: CharacterSet(charactersIn: "&/+|,;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if parts.contains(where: { part in
            zhSet.contains(part) || part.hasPrefix("zh-") || part.hasPrefix("zh_") || part == "zh"
        }) {
            return "zh"
        }
        let primary = parts.first ?? trimmed
        if ["jpn", "ja", "jp"].contains(primary) { return "ja" }
        if ["eng", "en", "en-us", "en-gb"].contains(primary) { return "en" }
        if ["kor", "ko", "kr"].contains(primary) { return "ko" }
        return String(primary.prefix(3))
    }

    /// True when the audio stream is Chinese/Mandarin/Cantonese (used to decide whether
    /// a user's "subtitles off" preference from domestic hardsub films should apply).
    public static func isChineseAudio(_ stream: MediaStream?) -> Bool {
        guard let stream else { return false }
        if canonicalLanguage(stream.language) == "zh" { return true }
        let hay = "\(stream.title ?? "") \(stream.displayTitle ?? "")".lowercased()
        let hints = ["国语", "國語", "普通话", "中文", "粤语", "粵語", "mandarin", "cantonese", "chinese"]
        return hints.contains(where: { hay.contains($0) })
    }

    /// Detects Chinese subtitles across explicit ISO tags, compound bilingual tags (`zh & en`),
    /// localized display titles (`简中`, `双语`, `中英`), AND empty-language external `.ass`/`.srt` files.
    public static func isChineseSubtitle(_ stream: MediaStream) -> Bool {
        if canonicalLanguage(stream.language) == "zh" {
            return true
        }
        let titleHay = "\(stream.title ?? "") \(stream.displayTitle ?? "")".lowercased()
        let zhKeywords = [
            "中文", "简中", "繁中", "简体", "繁体", "簡中", "繁體", "雙語", "双语",
            "中英", "中字", "特效", "国语", "汉语", "chs", "cht", "zh-hans", "zh-hant",
            "simplified", "traditional", "chinese", "mandarin"
        ]
        if zhKeywords.contains(where: { titleHay.contains($0) }) {
            return true
        }
        // Real UHD servers often attach Chinese external ASS/SRT files with empty `Language`
        // whose title is the localized Chinese movie filename (e.g. `太平洋 (2026) - 2160p - WEB-DL.ass`).
        let langEmpty = (stream.language?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if stream.isExternal == true && langEmpty {
            let hasCJK = titleHay.unicodeScalars.contains { scalar in
                (0x4E00...0x9FFF).contains(scalar.value)
            }
            if hasCJK { return true }
            let codec = (stream.codec ?? "").lowercased()
            if ["ass", "ssa", "srt", "subrip"].contains(codec) {
                return true
            }
        }
        return false
    }

    /// Scores Chinese subtitles so Simplified / Bilingual ASS/SRT tracks win over bitmap PGS or Traditional-only.
    public static func chineseSubtitlePriority(_ stream: MediaStream) -> Int {
        var score = 0
        let lang = (stream.language ?? "").lowercased()
        let title = "\(stream.title ?? "") \(stream.displayTitle ?? "")".lowercased()
        let codec = (stream.codec ?? "").lowercased()

        if canonicalLanguage(stream.language) == "zh" { score += 20 }
        if lang.contains("hans") || lang.contains("chs") || lang == "zh" || lang.contains("zh &") || lang.contains("zh-cn") {
            score += 20
        }
        if title.contains("简") || title.contains("chs") || title.contains("双语") || title.contains("中英") || title.contains("中文 &") {
            score += 18
        }
        if ["ass", "ssa"].contains(codec) {
            score += 14
        } else if ["srt", "subrip", "vtt", "mov_text"].contains(codec) {
            score += 11
        }
        if stream.isExternal == true { score += 6 }
        if stream.isDefault == true { score += 3 }
        // Slightly prefer internal over untagged external when both are explicit Chinese of equal quality
        if (stream.language?.isEmpty ?? true) { score -= 8 }
        return score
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

        // Subtitle matching: disabled -> preferred language -> smart Chinese priority -> Emby default -> English -> first available
        if subtitlesDisabled || subs.isEmpty {
            return TrackSelectionResult(
                audioEmbyIndex: audioEmbyIndex,
                audioMpvId: audioMpvId,
                subtitleEmbyIndex: nil,
                subtitleMpvId: nil,
                externalSubtitle: nil
            )
        }

        let chineseSubs = subs.filter { isChineseSubtitle($0) }
        let bestChinese = chineseSubs.max { lhs, rhs in
            let ls = chineseSubtitlePriority(lhs)
            let rs = chineseSubtitlePriority(rhs)
            if ls != rs { return ls < rs }
            // Preserve earlier stream index on tie (so internal idx=4 beats external idx=5 when tied)
            return lhs.index > rhs.index
        }

        let chosenSub: MediaStream?
        if let targetSub = canonicalLanguage(preferredSubtitleLanguage) {
            if targetSub == "zh", let bestChinese {
                chosenSub = bestChinese
            } else if let matched = subs.first(where: { canonicalLanguage($0.language) == targetSub }) {
                chosenSub = matched
            } else if let bestChinese {
                chosenSub = bestChinese
            } else if let def = subs.first(where: { $0.isDefault == true }) {
                chosenSub = def
            } else {
                chosenSub = subs.first(where: { canonicalLanguage($0.language) == "en" }) ?? subs.first
            }
        } else if let bestChinese {
            chosenSub = bestChinese
        } else if let def = subs.first(where: { $0.isDefault == true }) {
            chosenSub = def
        } else {
            chosenSub = subs.first(where: { canonicalLanguage($0.language) == "en" }) ?? subs.first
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
