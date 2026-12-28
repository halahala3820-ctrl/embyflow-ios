import XCTest
@testable import EmbyCore

final class PlaybackCoordinatorTests: XCTestCase {
    private func makeMKVSource() throws -> MediaSource {
        let json = """
        {
          "Id": "mkv-1",
          "Container": "mkv",
          "MediaStreams": [
            {"Index": 0, "Type": "Video", "Codec": "hevc", "Width": 3840, "Height": 2160, "VideoRange": "HDR"},
            {"Index": 1, "Type": "Audio", "Codec": "eac3", "Language": "eng", "IsDefault": true},
            {"Index": 2, "Type": "Audio", "Codec": "eac3", "Language": "jpn", "IsDefault": false},
            {"Index": 3, "Type": "Subtitle", "Codec": "subrip", "Language": "eng", "IsExternal": false},
            {"Index": 4, "Type": "Subtitle", "Codec": "ass", "Language": "chs", "IsExternal": false},
            {"Index": 5, "Type": "Subtitle", "Codec": "ass", "Language": "zh-TW", "IsExternal": true, "DeliveryUrl": "/sub/5.ass"}
          ]
        }
        """.data(using: .utf8)!
        return try JSONDecoder().decode(MediaSource.self, from: json)
    }

    private func makeMP4Source() throws -> MediaSource {
        let json = """
        {
          "Id": "mp4-1",
          "Container": "mp4",
          "MediaStreams": [
            {"Index": 0, "Type": "Video", "Codec": "h264", "Width": 1920, "Height": 1080},
            {"Index": 1, "Type": "Audio", "Codec": "aac", "Language": "chi", "IsDefault": true}
          ]
        }
        """.data(using: .utf8)!
        return try JSONDecoder().decode(MediaSource.self, from: json)
    }

    func testAutoEngineRoutingChoosesMPVFor4KMKVAndAVPlayerForMP4() throws {
        let mkv = try makeMKVSource()
        let mp4 = try makeMP4Source()

        XCTAssertEqual(PlaybackRouter.resolveEngine(preference: .auto, source: mkv, mpvAvailable: true), .mpvKit)
        XCTAssertEqual(PlaybackRouter.resolveEngine(preference: .auto, source: mp4, mpvAvailable: true), .avPlayer)
        XCTAssertEqual(PlaybackRouter.resolveEngine(preference: .mpvKit, source: mp4, mpvAvailable: true), .mpvKit)
        XCTAssertEqual(PlaybackRouter.resolveEngine(preference: .avPlayer, source: mkv, mpvAvailable: true), .avPlayer)
        XCTAssertEqual(PlaybackRouter.resolveEngine(preference: .mpvKit, source: mkv, mpvAvailable: false), .avPlayer)
    }

    func testCrossEpisodeTrackLanguageInheritanceAndMPVTrackMapping() throws {
        let mkv = try makeMKVSource()

        // User previously watched with Japanese audio ("ja") and Chinese subtitle ("chi") ->
        // should match "jpn" (mpv aid=2) and "chs" (internal mpv sid=2)!
        let picked = TrackPreferenceMatcher.selectInitialTracks(
            from: mkv,
            preferredAudioLanguage: "ja",
            preferredSubtitleLanguage: "chi"
        )
        XCTAssertEqual(picked.audioEmbyIndex, 2)
        XCTAssertEqual(picked.audioMpvId, 2)
        XCTAssertEqual(picked.subtitleEmbyIndex, 4)
        XCTAssertEqual(picked.subtitleMpvId, 2)
        XCTAssertNil(picked.externalSubtitle)

        // Subtitles disabled preference carries across episodes
        let mutedSubs = TrackPreferenceMatcher.selectInitialTracks(
            from: mkv,
            preferredAudioLanguage: nil,
            preferredSubtitleLanguage: "zh",
            subtitlesDisabled: true
        )
        XCTAssertEqual(mutedSubs.audioEmbyIndex, 1) // Emby default
        XCTAssertNil(mutedSubs.subtitleEmbyIndex)
        XCTAssertNil(mutedSubs.subtitleMpvId)
    }

    func testChapterNavigatorDetectsIntroSkipperAndNamedOP() throws {
        let markerJSON = """
        [
          {"StartPositionTicks": 120000000, "Name": "Intro", "MarkerType": "IntroStart"},
          {"StartPositionTicks": 1020000000, "Name": "Episode", "MarkerType": "IntroEnd"}
        ]
        """.data(using: .utf8)!
        let markers = try JSONDecoder().decode([ChapterInfo].self, from: markerJSON)
        let window1 = ChapterNavigator.detectIntroWindow(chapters: markers, duration: 1440)
        XCTAssertEqual(window1?.startSeconds, 12)
        XCTAssertEqual(window1?.endSeconds, 102)
        XCTAssertTrue(window1?.contains(35) == true)
        XCTAssertFalse(window1?.contains(105) == true)

        let namedJSON = """
        [
          {"StartPositionTicks": 0, "Name": "Prologue"},
          {"StartPositionTicks": 600000000, "Name": "OP"},
          {"StartPositionTicks": 1500000000, "Name": "Part A"}
        ]
        """.data(using: .utf8)!
        let named = try JSONDecoder().decode([ChapterInfo].self, from: namedJSON)
        let window2 = ChapterNavigator.detectIntroWindow(chapters: named, duration: 1440)
        XCTAssertEqual(window2?.startSeconds, 60)
        XCTAssertEqual(window2?.endSeconds, 150)
    }

    func testCompoundBilingualAndEmptyLangExternalChineseSubtitles() throws {
        // 1. Real v1.uhdnow.com pattern: "zh & en" external ASS + "zh" external SRT alongside embedded English/Hindi
        let bilingualJSON = """
        {
          "Id": "mkv-bilingual",
          "Container": "mkv",
          "MediaStreams": [
            {"Index": 0, "Type": "Video", "Codec": "hevc", "Width": 3840, "Height": 2160},
            {"Index": 1, "Type": "Audio", "Codec": "eac3", "Language": "mal", "IsDefault": true},
            {"Index": 2, "Type": "Subtitle", "Codec": "subrip", "Language": "eng", "IsExternal": false, "IsDefault": false},
            {"Index": 4, "Type": "Subtitle", "Codec": "ass", "Language": "zh & en", "DisplayTitle": "中文 & 英文 (ASS)", "IsExternal": true, "DeliveryUrl": "/play/subtitle/1"},
            {"Index": 5, "Type": "Subtitle", "Codec": "srt", "Language": "zh", "DisplayTitle": "中文 (SRT)", "IsExternal": true, "DeliveryUrl": "/play/subtitle/2"}
          ]
        }
        """
        let bilingualSrc = try JSONDecoder().decode(MediaSource.self, from: Data(bilingualJSON.utf8))
        let pickedBi = TrackPreferenceMatcher.selectInitialTracks(from: bilingualSrc, preferredAudioLanguage: nil, preferredSubtitleLanguage: nil)
        XCTAssertEqual(pickedBi.subtitleEmbyIndex, 4, "Compound 'zh & en' ASS subtitle must be auto-selected")
        XCTAssertEqual(pickedBi.externalSubtitle?.index, 4)
        XCTAssertFalse(TrackPreferenceMatcher.isChineseAudio(bilingualSrc.audioStreams.first))

        // 2. Real v1.uhdnow.com MP4 pattern: Spanish default mov_text + empty-language Chinese external ASS
        let emptyLangJSON = """
        {
          "Id": "mp4-ext-zh",
          "Container": "mp4",
          "MediaStreams": [
            {"Index": 0, "Type": "Video", "Codec": "h264", "Width": 1920, "Height": 1080},
            {"Index": 1, "Type": "Audio", "Codec": "aac", "Language": "spa", "IsDefault": true},
            {"Index": 4, "Type": "Subtitle", "Codec": "mov_text", "Language": "spa", "IsExternal": false, "IsDefault": true},
            {"Index": 7, "Type": "Subtitle", "Codec": "ass", "Language": "", "Title": "太平洋 (2026) - 2160p - WEB-DL.ass", "IsExternal": true, "DeliveryUrl": "/play/subtitle/7"}
          ]
        }
        """
        let emptyLangSrc = try JSONDecoder().decode(MediaSource.self, from: Data(emptyLangJSON.utf8))
        XCTAssertTrue(emptyLangSrc.requiresEnhancedPlayer, "MP4 with external subtitle must route to MPVKit")
        let pickedEmpty = TrackPreferenceMatcher.selectInitialTracks(from: emptyLangSrc, preferredAudioLanguage: nil, preferredSubtitleLanguage: nil)
        XCTAssertEqual(pickedEmpty.subtitleEmbyIndex, 7, "Empty-language Chinese external ASS must beat Spanish default mov_text")
        XCTAssertEqual(pickedEmpty.externalSubtitle?.index, 7)

        // 3. Unmarked foreign subtitle (isDefault == false) must still auto-select instead of turning off subtitles!
        let unmarkedJSON = """
        {
          "Id": "mkv-unmarked",
          "Container": "mkv",
          "MediaStreams": [
            {"Index": 0, "Type": "Video", "Codec": "hevc", "Width": 1920, "Height": 1080},
            {"Index": 1, "Type": "Audio", "Codec": "aac", "Language": "eng", "IsDefault": true},
            {"Index": 2, "Type": "Subtitle", "Codec": "subrip", "Language": "eng", "IsExternal": false, "IsDefault": false}
          ]
        }
        """
        let unmarkedSrc = try JSONDecoder().decode(MediaSource.self, from: Data(unmarkedJSON.utf8))
        let pickedUnmarked = TrackPreferenceMatcher.selectInitialTracks(from: unmarkedSrc, preferredAudioLanguage: nil, preferredSubtitleLanguage: nil)
        XCTAssertEqual(pickedUnmarked.subtitleEmbyIndex, 2, "Unmarked English subtitle must auto-select when no Chinese track exists")
        XCTAssertEqual(pickedUnmarked.subtitleMpvId, 1)
    }

    func testPlaybackResumePolicyResetsFinishedAndNearEndEpisodes() {
        // Negligible start offset -> 0
        XCTAssertEqual(PlaybackResumePolicy.effectiveStartSeconds(resumeSeconds: 3.5, duration: 2700), 0)
        // Normal mid-episode resume -> preserved
        XCTAssertEqual(PlaybackResumePolicy.effectiveStartSeconds(resumeSeconds: 1200, duration: 2700), 1200)
        // 100% finished episode -> reset to 0!
        XCTAssertEqual(PlaybackResumePolicy.effectiveStartSeconds(resumeSeconds: 2700, duration: 2700), 0)
        // >= 95% near-end episode -> reset to 0!
        XCTAssertEqual(PlaybackResumePolicy.effectiveStartSeconds(resumeSeconds: 2580, duration: 2700), 0)
        // Within 15s of end -> reset to 0!
        XCTAssertEqual(PlaybackResumePolicy.effectiveStartSeconds(resumeSeconds: 110, duration: 120), 0)
        // Nil / NaN -> 0
        XCTAssertEqual(PlaybackResumePolicy.effectiveStartSeconds(resumeSeconds: nil, duration: 2700), 0)
        XCTAssertEqual(PlaybackResumePolicy.effectiveStartSeconds(resumeSeconds: .nan, duration: 2700), 0)
    }
}
