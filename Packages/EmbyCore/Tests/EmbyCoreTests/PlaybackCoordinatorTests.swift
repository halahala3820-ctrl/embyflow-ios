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
}
