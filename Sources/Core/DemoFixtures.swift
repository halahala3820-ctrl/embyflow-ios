import Foundation
import EmbyCore

/// Rich offline fixtures used EXCLUSIVELY when launched with `--ui-testing-demo`
/// so automated iPhone 16 Pro & iPad Pro visual tests can verify every real SwiftUI
/// screen (Home, 17 Libraries, Detail, Settings, Player + 120Hz Danmaku) deterministically.
public enum DemoFixtures {
    public static let server = ServerProfile(
        name: "UHD Media Server",
        routes: ["https://v1.uhdnow.com"],
        activeRouteIndex: 0,
        userId: "demo-user",
        username: "demo",
        serverId: "UHD"
    )

    public static let views: [MediaItem] = decodeJSON("""
    [
      {"Id":"lib-1","Name":"华语电影","Type":"CollectionFolder","CollectionType":"movies"},
      {"Id":"lib-2","Name":"华语剧集","Type":"CollectionFolder","CollectionType":"tvshows"},
      {"Id":"lib-3","Name":"欧美电影","Type":"CollectionFolder","CollectionType":"movies"},
      {"Id":"lib-4","Name":"欧美剧集","Type":"CollectionFolder","CollectionType":"tvshows"},
      {"Id":"lib-5","Name":"日韩动漫","Type":"CollectionFolder","CollectionType":"tvshows"},
      {"Id":"lib-6","Name":"纪录片剧集","Type":"CollectionFolder","CollectionType":"tvshows"},
      {"Id":"lib-7","Name":"动画电影","Type":"CollectionFolder","CollectionType":"movies"},
      {"Id":"lib-8","Name":"综艺节目","Type":"CollectionFolder","CollectionType":"tvshows"}
    ]
    """)

    public static let heroItems: [MediaItem] = decodeJSON("""
    [
      {
        "Id":"demo-movie-1",
        "Name":"星际穿越 (4K HDR 收藏版)",
        "OriginalTitle":"Interstellar",
        "Type":"Movie",
        "Overview":"近未来地球黄沙遍野、粮食枯竭，前宇航员库珀穿越土星附近的虫洞，踏上寻找人类新家园的星际远征。",
        "ProductionYear":2014,
        "CommunityRating":9.4,
        "OfficialRating":"PG-13",
        "RunTimeTicks":101400000000,
        "Genres":["科幻","冒险","剧情"],
        "UserData":{"PlaybackPositionTicks":31200000000,"PlayedPercentage":30.8,"IsFavorite":true,"Played":false},
        "MediaSources":[
          {
            "Id":"src-4k",
            "Name":"4K DV Remux",
            "Container":"mkv",
            "Size":68451041280,
            "Bitrate":54200000,
            "SupportsDirectPlay":true,
            "MediaStreams":[
              {"Index":0,"Type":"Video","Codec":"hevc","Width":3840,"Height":2160,"VideoRangeType":"DOVIWithHDR10"},
              {"Index":1,"Type":"Audio","Codec":"truehd","Language":"eng","DisplayTitle":"English TrueHD Atmos 7.1","Channels":8,"IsDefault":true},
              {"Index":2,"Type":"Audio","Codec":"eac3","Language":"chi","DisplayTitle":"国语配音 EAC3 5.1","Channels":6,"IsDefault":false},
              {"Index":3,"Type":"Subtitle","Codec":"ass","Language":"chi","DisplayTitle":"简体中文特效 ASS","IsExternal":false},
              {"Index":4,"Type":"Subtitle","Codec":"subrip","Language":"eng","DisplayTitle":"English SRT","IsExternal":false}
            ]
          },
          {
            "Id":"src-1080",
            "Name":"1080p WebDL",
            "Container":"mkv",
            "Size":12451041280,
            "Bitrate":11800000,
            "SupportsDirectPlay":true,
            "MediaStreams":[
              {"Index":0,"Type":"Video","Codec":"hevc","Width":1920,"Height":1080,"VideoRange":"SDR"},
              {"Index":1,"Type":"Audio","Codec":"eac3","Language":"eng","Channels":6,"IsDefault":true}
            ]
          }
        ],
        "People":[
          {"Id":"p1","Name":"马修·麦康纳","Role":"库珀","Type":"Actor"},
          {"Id":"p2","Name":"安妮·海瑟薇","Role":"布兰德","Type":"Actor"},
          {"Id":"p3","Name":"克里斯托弗·诺兰","Role":"导演","Type":"Director"}
        ]
      }
    ]
    """)

    public static let resumeItems: [MediaItem] = decodeJSON("""
    [
      {
        "Id":"demo-ep-3",
        "Name":"三体 · 红岸基地",
        "SeriesId":"demo-series-1",
        "SeriesName":"三体",
        "ParentIndexNumber":1,
        "IndexNumber":3,
        "Type":"Episode",
        "RunTimeTicks":27000000000,
        "UserData":{"PlaybackPositionTicks":12400000000,"PlayedPercentage":45.9,"Played":false}
      },
      {
        "Id":"demo-movie-1",
        "Name":"星际穿越 (4K HDR 收藏版)",
        "Type":"Movie",
        "RunTimeTicks":101400000000,
        "UserData":{"PlaybackPositionTicks":31200000000,"PlayedPercentage":30.8,"Played":false}
      }
    ]
    """)

    public static let latestItems: [MediaItem] = decodeJSON("""
    [
      {"Id":"demo-movie-1","Name":"星际穿越","Type":"Movie","ProductionYear":2014,"CommunityRating":9.4,"Genres":["科幻","冒险","剧情"]},
      {"Id":"demo-m2","Name":"沙丘 2","Type":"Movie","ProductionYear":2024,"CommunityRating":8.6,"Genres":["科幻","冒险","动作"]},
      {"Id":"demo-m3","Name":"奥本海默","Type":"Movie","ProductionYear":2023,"CommunityRating":8.8,"Genres":["剧情","历史"]},
      {"Id":"demo-m4","Name":"流浪地球 2","Type":"Movie","ProductionYear":2023,"CommunityRating":8.3,"Genres":["科幻","冒险","动作"]},
      {"Id":"demo-m5","Name":"葬送的芙莉莲","Type":"Series","ProductionYear":2023,"CommunityRating":9.5,"Genres":["动画","奇幻","冒险"],"UserData":{"UnplayedItemCount":8}}
    ]
    """)

    public static let danmakuSamples: [DanmakuComment] = [
        DanmakuComment(id: "d1", time: 3117.5, mode: .scroll, colorRGB: 0xFFFFFF, text: "4K 杜比视界太震撼了！", repeatCount: 3),
        DanmakuComment(id: "d2", time: 3118.4, mode: .top, colorRGB: 0x38BDF8, text: "MPVKit 硬件解码丝滑 120Hz"),
        DanmakuComment(id: "d3", time: 3119.0, mode: .scroll, colorRGB: 0xFACC15, text: "前方高能名场面预警"),
        DanmakuComment(id: "d4", time: 3119.4, mode: .scroll, colorRGB: 0xFFFFFF, text: "不要温和地走进那个良夜")
    ]

    private static func decodeJSON<T: Decodable>(_ raw: String) -> T {
        try! JSONDecoder().decode(T.self, from: Data(raw.utf8))
    }
}
