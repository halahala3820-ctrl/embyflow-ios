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
      {"Id":"demo-movie-1","Name":"星际穿越","Type":"Movie","ProductionYear":2014,"CommunityRating":9.4,"Genres":["科幻","冒险","剧情"],"Overview":"近未来地球面临沙尘暴与饥荒危机，库珀穿越虫洞寻找人类新家园。"},
      {"Id":"demo-m2","Name":"沙丘 2","Type":"Movie","ProductionYear":2024,"CommunityRating":8.6,"Genres":["科幻","冒险","动作"],"Overview":"保罗·厄崔迪与弗雷曼人联手踏上复仇与命运之路。"},
      {"Id":"demo-m3","Name":"奥本海默","Type":"Movie","ProductionYear":2023,"CommunityRating":8.8,"Genres":["剧情","历史"],"Overview":"曼哈顿计划背后改变世界历史进程的天才物理学家传记。"},
      {"Id":"demo-m4","Name":"流浪地球 2","Type":"Movie","ProductionYear":2023,"CommunityRating":8.3,"Genres":["科幻","冒险","动作"],"Overview":"太阳危机降临，人类倾尽全力修建行星发动机与太空电梯。"},
      {"Id":"demo-m5","Name":"葬送的芙莉莲","Type":"Series","ProductionYear":2023,"CommunityRating":9.5,"Genres":["动画","奇幻","冒险"],"Overview":"打倒魔王之后，长寿精灵魔法使踏上理解人类与记忆的旅程。","UserData":{"UnplayedItemCount":8}}
    ]
    """)

    public static let rankingDemoPool: [MediaItem] = decodeJSON("""
    [
      {"Id":"demo-movie-1","Name":"星际穿越 (4K 杜比视界)","Type":"Movie","ProductionYear":2024,"CommunityRating":9.4,"Genres":["科幻","冒险"],"Overview":"近未来地球黄沙遍野，库珀穿越虫洞寻找人类新家园。","MediaSources":[{"Id":"s1","MediaStreams":[{"Index":0,"Type":"Video","Width":3840,"Height":2160,"VideoRangeType":"DOVIWithHDR10"}]}]},
      {"Id":"demo-m2","Name":"沙丘 2","Type":"Movie","ProductionYear":2024,"CommunityRating":8.6,"Genres":["科幻","冒险"],"Overview":"保罗·厄崔迪携手弗雷曼人向帝国宣战，宏大视听史诗。"},
      {"Id":"demo-m3","Name":"奥本海默","Type":"Movie","ProductionYear":2023,"CommunityRating":8.8,"Genres":["剧情","历史"],"Overview":"克里斯托弗·诺兰执导，聚焦原子弹之父的传奇人生。"},
      {"Id":"demo-s1","Name":"三体","Type":"Series","ProductionYear":2024,"CommunityRating":8.7,"Genres":["科幻","悬疑"],"Overview":"纳米材料学家汪淼揭开三体文明降临地球的惊天秘密。","UserData":{"UnplayedItemCount":12}},
      {"Id":"demo-s2","Name":"繁花","Type":"Series","ProductionYear":2024,"CommunityRating":8.7,"Genres":["剧情","年代"],"Overview":"九十年代上海黄河路商海浮沉与时代传奇。"},
      {"Id":"demo-v1","Name":"歌手 2025","Type":"Series","ProductionYear":2025,"CommunityRating":8.4,"Genres":["综艺","真人秀","音乐"],"Overview":"华语与国际顶级唱将全开麦直播竞演。","UserData":{"UnplayedItemCount":4}},
      {"Id":"demo-v2","Name":"现在就出发","Type":"Series","ProductionYear":2025,"CommunityRating":8.6,"Genres":["综艺","真人秀"],"Overview":"好友结伴奔赴自然山海，欢乐爆笑治愈旅行综艺。"},
      {"Id":"demo-m5","Name":"葬送的芙莉莲","Type":"Series","ProductionYear":2024,"CommunityRating":9.5,"Genres":["动画","奇幻"],"Overview":"打倒魔王之后，精灵魔法使踏上追寻回忆与羁绊的温柔旅途。"},
      {"Id":"demo-doc1","Name":"地球脉动 第三季","Type":"Series","ProductionYear":2024,"CommunityRating":9.6,"Genres":["纪录片","自然"],"Overview":"BBC 顶级 4K HDR 自然纪录片，震撼呈现全球生命奇观。"}
    ]
    """)

    public static func rankingEntries(for category: RankingCategory, board: RankingBoardType) -> [RankedMediaEntry] {
        let filtered: [MediaItem]
        switch category {
        case .all:
            filtered = rankingDemoPool
        case .movies:
            filtered = rankingDemoPool.filter { $0.type == "Movie" }
        case .series:
            filtered = rankingDemoPool.filter { $0.type == "Series" && !($0.genres ?? []).contains("综艺") && !($0.genres ?? []).contains("动画") && !($0.genres ?? []).contains("纪录片") }
        case .variety:
            filtered = rankingDemoPool.filter { ($0.genres ?? []).contains("综艺") }
        case .anime:
            filtered = rankingDemoPool.filter { ($0.genres ?? []).contains("动画") }
        case .documentary:
            filtered = rankingDemoPool.filter { ($0.genres ?? []).contains("纪录片") }
        }
        let cands = filtered.enumerated().map { idx, item in
            RankingCandidate(item: item, freshnessOrder: idx)
        }
        return RankingsCalculator.rank(candidates: cands, category: category, board: board, limit: 20, nowYear: 2025)
    }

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
