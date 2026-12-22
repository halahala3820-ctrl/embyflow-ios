import Foundation

// MARK: - Multi-Dimensional Library Filter Criteria

public enum LibrarySortOption: String, CaseIterable, Identifiable, Sendable {
    case dateCreated = "DateCreated"
    case premiereDate = "PremiereDate"
    case communityRating = "CommunityRating"
    case sortName = "SortName"

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .dateCreated: return "最近更新"
        case .premiereDate: return "最新上映"
        case .communityRating: return "高分优先"
        case .sortName: return "片名排序"
        }
    }

    public var sortOrder: String {
        self == .sortName ? "Ascending" : "Descending"
    }
}

public enum YearFilterPreset: String, CaseIterable, Identifiable, Sendable {
    case all = "全部年份"
    case y2026 = "2026"
    case y2025 = "2025"
    case y2024 = "2024"
    case y2023 = "2023"
    case y2022 = "2022"
    case y2021 = "2021"
    case y2020 = "2020"
    case decade2010s = "2010年代"
    case decade2000s = "2000年代"
    case earlier = "更早"

    public var id: String { rawValue }

    /// Comma-separated Emby `Years` parameter value (`nil` means all years).
    public var yearsQueryValue: String? {
        switch self {
        case .all: return nil
        case .y2026, .y2025, .y2024, .y2023, .y2022, .y2021, .y2020:
            return rawValue
        case .decade2010s:
            return (2010...2019).map(String.init).joined(separator: ",")
        case .decade2000s:
            return (2000...2009).map(String.init).joined(separator: ",")
        case .earlier:
            return (1970...1999).map(String.init).joined(separator: ",")
        }
    }

    public func matches(year: Int?) -> Bool {
        guard self != .all else { return true }
        guard let year else { return false }
        switch self {
        case .all: return true
        case .y2026: return year == 2026
        case .y2025: return year == 2025
        case .y2024: return year == 2024
        case .y2023: return year == 2023
        case .y2022: return year == 2022
        case .y2021: return year == 2021
        case .y2020: return year == 2020
        case .decade2010s: return (2010...2019).contains(year)
        case .decade2000s: return (2000...2009).contains(year)
        case .earlier: return year < 2000
        }
    }
}

public enum RatingFilterPreset: String, CaseIterable, Identifiable, Sendable {
    case all = "全部评分"
    case above85 = "8.5分+"
    case above80 = "8分+"
    case above70 = "7分+"

    public var id: String { rawValue }

    public var minRating: Double? {
        switch self {
        case .all: return nil
        case .above85: return 8.5
        case .above80: return 8.0
        case .above70: return 7.0
        }
    }
}

public struct LibraryFilterCriteria: Equatable, Hashable, Sendable {
    public var genre: String?
    public var year: YearFilterPreset
    public var rating: RatingFilterPreset
    public var sort: LibrarySortOption
    public var onlyUnplayed: Bool
    public var only4K: Bool

    public init(
        genre: String? = nil,
        year: YearFilterPreset = .all,
        rating: RatingFilterPreset = .all,
        sort: LibrarySortOption = .dateCreated,
        onlyUnplayed: Bool = false,
        only4K: Bool = false
    ) {
        self.genre = genre
        self.year = year
        self.rating = rating
        self.sort = sort
        self.onlyUnplayed = onlyUnplayed
        self.only4K = only4K
    }

    public var activeCount: Int {
        var c = 0
        if genre != nil { c += 1 }
        if year != .all { c += 1 }
        if rating != .all { c += 1 }
        if onlyUnplayed { c += 1 }
        if only4K { c += 1 }
        return c
    }

    public var hasClientFilter: Bool {
        activeCount > 0
    }

    public var isDefault: Bool {
        activeCount == 0 && sort == .dateCreated
    }

    public mutating func reset() {
        genre = nil
        year = .all
        rating = .all
        sort = .dateCreated
        onlyUnplayed = false
        only4K = false
    }

    /// Strict client-side filter matcher. Guarantees accurate results even on Emby servers
    /// (such as custom reverse-proxied servers) that ignore `Genres`, `Years`, or `MinCommunityRating`.
    public func matches(_ item: MediaItem) -> Bool {
        if onlyUnplayed && item.userData?.played == true {
            return false
        }
        if only4K && !item.isLikely4K {
            return false
        }
        if !year.matches(year: item.productionYear) {
            return false
        }
        if let minRating = rating.minRating {
            guard let itemRating = item.communityRating, itemRating >= minRating else {
                return false
            }
        }
        if let targetGenre = genre, !targetGenre.isEmpty {
            guard Self.item(item, matchesGenre: targetGenre) else {
                return false
            }
        }
        return true
    }

    /// Bilingual Chinese <-> English genre equivalence table so selecting "科幻" matches "Sci-Fi & Fantasy", etc.
    private static let genreAliases: [String: [String]] = [
        "剧情": ["剧情", "drama"],
        "喜剧": ["喜剧", "comedy"],
        "动作": ["动作", "action", "action & adventure"],
        "科幻": ["科幻", "sci-fi", "science fiction", "sci-fi & fantasy"],
        "悬疑": ["悬疑", "mystery"],
        "爱情": ["爱情", "romance"],
        "犯罪": ["犯罪", "crime"],
        "动画": ["动画", "动漫", "animation"],
        "奇幻": ["奇幻", "fantasy", "sci-fi & fantasy"],
        "冒险": ["冒险", "adventure", "action & adventure"],
        "惊悚": ["惊悚", "thriller"],
        "恐怖": ["恐怖", "horror"],
        "战争": ["战争", "war", "war & politics"],
        "历史": ["历史", "history"],
        "家庭": ["家庭", "family"],
        "纪录": ["纪录", "纪录片", "documentary"],
        "音乐": ["音乐", "music"],
        "儿童": ["儿童", "少儿", "kids"],
        "西部": ["西部", "western"],
        "武侠": ["武侠", "martial arts"],
        "古装": ["古装", "costume"]
    ]

    public static func item(_ item: MediaItem, matchesGenre selectedGenre: String) -> Bool {
        guard let itemGenres = item.genres, !itemGenres.isEmpty else { return false }
        let target = selectedGenre.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty else { return true }

        // Expand canonical aliases if available
        let candidates: [String] = genreAliases[selectedGenre]
            ?? genreAliases.first(where: { $0.value.contains(target) })?.value
            ?? [target]

        for g in itemGenres {
            let norm = g.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if norm == target || norm.contains(target) || target.contains(norm) {
                return true
            }
            if candidates.contains(where: { alias in norm == alias || norm.contains(alias) }) {
                return true
            }
        }
        return false
    }
}

public struct FilteredLibraryPage: Sendable {
    public let items: [MediaItem]
    public let totalMatchedCount: Int
    public let hasMore: Bool
    public let isClientFiltered: Bool

    public init(items: [MediaItem], totalMatchedCount: Int, hasMore: Bool, isClientFiltered: Bool) {
        self.items = items
        self.totalMatchedCount = totalMatchedCount
        self.hasMore = hasMore
        self.isClientFiltered = isClientFiltered
    }
}

/// Groups Emby regional libraries into natural sibling Region tabs (e.g. 国产 / 欧美 / 亚洲 / 国漫 / 日漫)
/// so users can seamlessly switch country/region right inside the Library filter bar.
public enum RegionChannelGrouper {
    public static func siblingRegions(for current: MediaItem, allViews: [MediaItem]) -> [(label: String, library: MediaItem)] {
        let curName = current.localizedLibraryName
        let groupKind = classify(name: curName, collectionType: current.collectionType)
        guard groupKind != .standalone else { return [] }

        var siblings: [(String, MediaItem)] = []
        for view in allViews {
            let name = view.localizedLibraryName
            if classify(name: name, collectionType: view.collectionType) == groupKind {
                siblings.append((shortRegionLabel(for: name), view))
            }
        }
        return siblings.count > 1 ? siblings : []
    }

    private enum ChannelGroup {
        case movie, drama, anime, standalone
    }

    private static func classify(name: String, collectionType: String?) -> ChannelGroup {
        if name.contains("动漫") || name == "国漫" || name == "日漫" || name == "番剧" {
            return .anime
        }
        if name.contains("电影") || collectionType?.lowercased() == "movies" {
            if name.contains("演唱") { return .standalone }
            return .movie
        }
        if name.hasSuffix("剧") || name.contains("剧集") {
            return .drama
        }
        return .standalone
    }

    private static func shortRegionLabel(for localizedName: String) -> String {
        if localizedName.hasPrefix("国产") || localizedName == "国漫" { return "国产" }
        if localizedName.hasPrefix("欧美") { return "欧美" }
        if localizedName.hasPrefix("亚洲") { return "亚洲" }
        if localizedName.hasPrefix("日韩") || localizedName == "日漫" { return "日韩" }
        if localizedName.hasPrefix("港台") { return "港台" }
        if localizedName.hasPrefix("动画") { return "动画" }
        return localizedName
    }
}

// MARK: - Smart Fuzzy & Person Search Engine

public struct SmartSearchResult: Sendable {
    public let persons: [PersonRef]
    public let items: [MediaItem]
    public let hint: String?

    public init(persons: [PersonRef] = [], items: [MediaItem] = [], hint: String? = nil) {
        self.persons = persons
        self.items = items
        self.hint = hint
    }
}

/// Thread-safe on-device index mapping person names (directors / actors) to real server `PersonRef`s.
/// Automatically learns from every loaded library item & detail page so person search works
/// even on Emby servers where `/Persons?SearchTerm=` is disabled.
public actor LocalPersonIndex {
    private var entries: [String: PersonRef] = [:]

    public init() {}

    public func ingest(people: [PersonRef]) {
        for person in people {
            let key = SearchQueryNormalizer.normalize(person.name)
            guard !key.isEmpty else { continue }
            if entries[key] == nil {
                entries[key] = person
            }
        }
    }

    public func ingest(items: [MediaItem]) {
        for item in items {
            if let people = item.people, !people.isEmpty {
                ingest(people: people)
            }
        }
    }

    public func search(query: String, limit: Int = 8) -> [PersonRef] {
        let q = SearchQueryNormalizer.normalize(query)
        guard !q.isEmpty else { return [] }
        var scored: [(score: Int, person: PersonRef)] = []
        for (key, person) in entries {
            if key == q {
                scored.append((100, person))
            } else if key.hasPrefix(q) {
                scored.append((80, person))
            } else if key.contains(q) {
                scored.append((60, person))
            } else if q.count >= 2 && SearchQueryNormalizer.isSubsequence(q, of: key) {
                scored.append((40, person))
            }
        }
        scored.sort { $0.score > $1.score }
        return Array(scored.prefix(limit).map(\.person))
    }

    public var count: Int { entries.count }
}

/// Pure-Swift fuzzy query normalizer, Traditional->Simplified converter, sub-token generator,
/// relevance ranker, and portable filmmaker/actor anchor resolver (zero hardcoded server IDs).
public enum SearchQueryNormalizer {
    private static let tradToSimp: [Character: Character] = [
        "誠": "诚", "馳": "驰", "駿": "骏", "國": "国", "電": "电", "劇": "剧",
        "愛": "爱", "戰": "战", "夢": "梦", "風": "风", "龍": "龙", "點": "点",
        "時": "时", "間": "间", "門": "门", "開": "开", "關": "关", "體": "体",
        "萬": "万", "與": "与", "為": "为", "無": "无", "來": "来", "這": "这",
        "個": "个", "們": "们", "對": "对", "後": "后", "裡": "里", "麼": "么",
        "還": "还", "經": "经", "過": "过", "進": "进", "動": "动", "畫": "画",
        "視": "视", "號": "号", "頭": "头", "長": "长", "東": "东", "車": "车",
        "馬": "马", "鳥": "鸟", "魚": "鱼", "黃": "黄", "紅": "红", "藍": "蓝",
        "綠": "绿", "銀": "银", "鐵": "铁", "鋼": "钢", "劍": "剑", "俠": "侠",
        "傳": "传", "記": "记", "錄": "录", "學": "学", "師": "师", "醫": "医",
        "殺": "杀", "獄": "狱", "聖": "圣", "靈": "灵", "戀": "恋", "親": "亲",
        "兒": "儿", "孫": "孙", "歲": "岁", "場": "场", "處": "处", "條": "条",
        "隻": "只", "雙": "双", "單": "单", "幾": "几", "誰": "谁", "讓": "让",
        "說": "说", "話": "话", "語": "语", "詞": "词", "詩": "诗", "樂": "乐",
        "聲": "声", "聽": "听", "見": "见", "觀": "观", "覽": "览", "讀": "读",
        "寫": "写", "書": "书", "紙": "纸", "網": "网", "線": "线", "機": "机",
        "腦": "脑", "際": "际", "雲": "云", "霧": "雾", "島": "岛", "嶺": "岭",
        "峽": "峡", "橋": "桥", "鎮": "镇", "鄉": "乡", "園": "园", "館": "馆",
        "樓": "楼", "廳": "厅", "燈": "灯", "鏡": "镜", "鐘": "钟", "錶": "表",
        "錢": "钱", "寶": "宝", "貝": "贝", "財": "财", "運": "运", "緣": "缘",
        "宮": "宫", "蘭": "兰", "藝": "艺", "謀": "谋", "衛": "卫",
        "騰": "腾", "偉": "伟", "華": "华", "榮": "荣", "發": "发",
        "凱": "凯", "剛": "刚", "陽": "阳", "鈴": "铃", "葉": "叶",
        "櫻": "樱", "貓": "猫", "飛": "飞", "獨": "独"
    ]

    /// Portable anchor movie titles for well-known directors & actors.
    /// Used ONLY as a fallback when the Emby server disables `/Persons?SearchTerm=`:
    /// we search an anchor title with `Fields=People` to dynamically discover the real
    /// `PersonRef.id` on the user's server, then load their entire real filmography!
    public struct PersonAnchor: Sendable {
        public let aliases: [String]
        public let anchorTitles: [String]
        public let targetPersonNames: [String]
    }

    public static let knownPersonAnchors: [PersonAnchor] = [
        PersonAnchor(aliases: ["新海诚", "makoto shinkai", "shinkai"], anchorTitles: ["铃芽之旅", "你的名字", "天气之子"], targetPersonNames: ["新海诚", "Makoto Shinkai"]),
        PersonAnchor(aliases: ["宫崎骏", "hayao miyazaki", "miyazaki"], anchorTitles: ["千与千寻", "龙猫", "你想活出怎样的人生"], targetPersonNames: ["宫崎骏", "Hayao Miyazaki"]),
        PersonAnchor(aliases: ["诺兰", "克里斯托弗诺兰", "nolan", "christopher nolan"], anchorTitles: ["星际穿越", "奥本海默", "盗梦空间"], targetPersonNames: ["克里斯托弗·诺兰", "诺兰", "Christopher Nolan"]),
        PersonAnchor(aliases: ["周星驰", "星爷", "stephen chow"], anchorTitles: ["功夫", "喜剧之王", "大话西游"], targetPersonNames: ["周星驰", "Stephen Chow"]),
        PersonAnchor(aliases: ["张艺谋"], anchorTitles: ["满江红", "第二十条", "活着"], targetPersonNames: ["张艺谋"]),
        PersonAnchor(aliases: ["王家卫"], anchorTitles: ["花样年华", "重庆森林", "繁花"], targetPersonNames: ["王家卫"]),
        PersonAnchor(aliases: ["姜文"], anchorTitles: ["让子弹飞", "阳光灿烂的日子"], targetPersonNames: ["姜文"]),
        PersonAnchor(aliases: ["郭帆"], anchorTitles: ["流浪地球2", "流浪地球"], targetPersonNames: ["郭帆"]),
        PersonAnchor(aliases: ["沈腾"], anchorTitles: ["飞驰人生", "夏洛特烦恼", "独行月球"], targetPersonNames: ["沈腾"]),
        PersonAnchor(aliases: ["吴京"], anchorTitles: ["流浪地球", "战狼"], targetPersonNames: ["吴京"]),
        PersonAnchor(aliases: ["贾玲"], anchorTitles: ["热辣滚烫", "你好，李焕英"], targetPersonNames: ["贾玲"]),
        PersonAnchor(aliases: ["成龙", "jackie chan"], anchorTitles: ["警察故事", "尖峰时刻", "捕风追影"], targetPersonNames: ["成龙", "Jackie Chan"]),
        PersonAnchor(aliases: ["梁朝伟", "tony leung"], anchorTitles: ["无间道", "花样年华"], targetPersonNames: ["梁朝伟"]),
        PersonAnchor(aliases: ["刘德华", "andy lau"], anchorTitles: ["无间道", "流浪地球2"], targetPersonNames: ["刘德华"]),
        PersonAnchor(aliases: ["张国荣"], anchorTitles: ["霸王别姬", "英雄本色"], targetPersonNames: ["张国荣"]),
        PersonAnchor(aliases: ["李安", "ang lee"], anchorTitles: ["卧虎藏龙", "少年派的奇幻漂流"], targetPersonNames: ["李安", "Ang Lee"]),
        PersonAnchor(aliases: ["徐克"], anchorTitles: ["龙门飞甲", "狄仁杰"], targetPersonNames: ["徐克"]),
        PersonAnchor(aliases: ["杜琪峰"], anchorTitles: ["黑社会", "枪火", "毒战"], targetPersonNames: ["杜琪峰"]),
        PersonAnchor(aliases: ["宁浩"], anchorTitles: ["疯狂的石头", "我不是药神"], targetPersonNames: ["宁浩"]),
        PersonAnchor(aliases: ["今敏", "satoshi kon"], anchorTitles: ["红辣椒", "未麻的部屋", "千年女优"], targetPersonNames: ["今敏", "Satoshi Kon"]),
        PersonAnchor(aliases: ["细田守"], anchorTitles: ["夏日大作战", "狼的孩子雨和雪"], targetPersonNames: ["细田守"]),
        PersonAnchor(aliases: ["庵野秀明"], anchorTitles: ["新世纪福音战士", "新·哥斯拉"], targetPersonNames: ["庵野秀明"]),
        PersonAnchor(aliases: ["是枝裕和"], anchorTitles: ["小偷家族", "海街日记"], targetPersonNames: ["是枝裕和"]),
        PersonAnchor(aliases: ["奉俊昊"], anchorTitles: ["寄生虫", "杀人回忆"], targetPersonNames: ["奉俊昊"]),
        PersonAnchor(aliases: ["卡梅隆", "詹姆斯卡梅隆", "james cameron"], anchorTitles: ["阿凡达", "泰坦尼克号"], targetPersonNames: ["詹姆斯·卡梅隆", "James Cameron"]),
        PersonAnchor(aliases: ["维伦纽瓦", "丹尼斯维伦纽瓦", "denis villeneuve"], anchorTitles: ["沙丘", "银翼杀手2049", "降临"], targetPersonNames: ["丹尼斯·维伦纽瓦", "Denis Villeneuve"]),
        PersonAnchor(aliases: ["斯皮尔伯格", "steven spielberg"], anchorTitles: ["头号玩家", "拯救大兵瑞恩", "辛德勒的名单"], targetPersonNames: ["史蒂文·斯皮尔伯格", "Steven Spielberg"]),
        PersonAnchor(aliases: ["昆汀", "quentin tarantino"], anchorTitles: ["低俗小说", "被解救的姜戈"], targetPersonNames: ["昆汀·塔伦蒂诺", "Quentin Tarantino"]),
        PersonAnchor(aliases: ["大卫芬奇", "david fincher"], anchorTitles: ["搏击俱乐部", "七宗罪", "消失的爱人"], targetPersonNames: ["大卫·芬奇", "David Fincher"]),
        PersonAnchor(aliases: ["莱昂纳多", "小李子", "leonardo dicaprio"], anchorTitles: ["盗梦空间", "泰坦尼克号"], targetPersonNames: ["莱昂纳多·迪卡普里奥", "Leonardo DiCaprio"]),
        PersonAnchor(aliases: ["汤姆克鲁斯", "阿汤哥", "tom cruise"], anchorTitles: ["碟中谍", "壮志凌云"], targetPersonNames: ["汤姆·克鲁斯", "Tom Cruise"]),
        PersonAnchor(aliases: ["易烊千玺"], anchorTitles: ["少年的你", "满江红", "长安十二时辰"], targetPersonNames: ["易烊千玺"]),
        PersonAnchor(aliases: ["胡歌"], anchorTitles: ["琅琊榜", "繁花", "仙剑奇侠传"], targetPersonNames: ["胡歌"]),
        PersonAnchor(aliases: ["张译"], anchorTitles: ["狂飙", "悬崖之上", "满江红"], targetPersonNames: ["张译"]),
        PersonAnchor(aliases: ["张颂文"], anchorTitles: ["狂飙", "隐秘的角落"], targetPersonNames: ["张颂文"]),
        PersonAnchor(aliases: ["黄渤"], anchorTitles: ["疯狂的石头", "封神", "无人区"], targetPersonNames: ["黄渤"]),
        PersonAnchor(aliases: ["马丽"], anchorTitles: ["夏洛特烦恼", "独行月球", "第二十条"], targetPersonNames: ["马丽"]),
        PersonAnchor(aliases: ["刘亦菲"], anchorTitles: ["去有风的地方", "玫瑰的故事", "梦华录"], targetPersonNames: ["刘亦菲"]),
        PersonAnchor(aliases: ["徐峥"], anchorTitles: ["我不是药神", "泰囧", "人在囧途"], targetPersonNames: ["徐峥"]),
        PersonAnchor(aliases: ["王宝强"], anchorTitles: ["唐人街探案", "八角笼中", "树先生"], targetPersonNames: ["王宝强"]),
        PersonAnchor(aliases: ["雷佳音"], anchorTitles: ["长安十二时辰", "人世间", "第二十条"], targetPersonNames: ["雷佳音"]),
        PersonAnchor(aliases: ["于和伟"], anchorTitles: ["三体", "觉醒年代", "坚如磐石"], targetPersonNames: ["于和伟"]),
        PersonAnchor(aliases: ["赵丽颖"], anchorTitles: ["风吹半夏", "知否知否应是绿肥红瘦", "第二十条"], targetPersonNames: ["赵丽颖"]),
        PersonAnchor(aliases: ["张若昀"], anchorTitles: ["庆余年", "雪中悍刀行"], targetPersonNames: ["张若昀"]),
        PersonAnchor(aliases: ["朱一龙"], anchorTitles: ["消失的她", "人生大事"], targetPersonNames: ["朱一龙"]),
        PersonAnchor(aliases: ["肖战"], anchorTitles: ["陈情令", "梦中的那片海"], targetPersonNames: ["肖战"]),
        PersonAnchor(aliases: ["王一博"], anchorTitles: ["无名", "热烈", "长空之王"], targetPersonNames: ["王一博"]),
        PersonAnchor(aliases: ["白敬亭"], anchorTitles: ["开端", "南来北往", "卿卿日常"], targetPersonNames: ["白敬亭"]),
        PersonAnchor(aliases: ["岩井俊二"], anchorTitles: ["情书", "关于莉莉周的一切"], targetPersonNames: ["岩井俊二"]),
        PersonAnchor(aliases: ["黑泽明"], anchorTitles: ["七武士", "罗生门"], targetPersonNames: ["黑泽明"]),
        PersonAnchor(aliases: ["马丁斯科塞斯", "斯科塞斯"], anchorTitles: ["无间行者", "华尔街之狼", "出租车司机"], targetPersonNames: ["马丁·斯科塞斯", "Martin Scorsese"]),
        PersonAnchor(aliases: ["雷德利斯科特"], anchorTitles: ["火星救援", "角斗士", "异形"], targetPersonNames: ["雷德利·斯科特", "Ridley Scott"]),
        PersonAnchor(aliases: ["基努里维斯"], anchorTitles: ["黑客帝国", "疾速追杀"], targetPersonNames: ["基努·里维斯", "Keanu Reeves"]),
        PersonAnchor(aliases: ["小罗伯特唐尼", "钢铁侠"], anchorTitles: ["钢铁侠", "复仇者联盟", "奥本海默"], targetPersonNames: ["小罗伯特·唐尼", "Robert Downey Jr."]),
        PersonAnchor(aliases: ["漫威", "复仇者"], anchorTitles: ["复仇者联盟", "钢铁侠", "蜘蛛侠"], targetPersonNames: ["凯文·费奇", "Kevin Feige"]),
        PersonAnchor(aliases: ["吉卜力"], anchorTitles: ["千与千寻", "龙猫", "哈尔的移动城堡"], targetPersonNames: ["宫崎骏", "高畑勋"]),
        PersonAnchor(aliases: ["陈思诚"], anchorTitles: ["唐人街探案", "消失的她", "误杀"], targetPersonNames: ["陈思诚"]),
        PersonAnchor(aliases: ["林超贤"], anchorTitles: ["红海行动", "湄公河行动", "长津湖"], targetPersonNames: ["林超贤"]),
        PersonAnchor(aliases: ["吴宇森"], anchorTitles: ["英雄本色", "喋血双雄", "变脸"], targetPersonNames: ["吴宇森"]),
        PersonAnchor(aliases: ["杨紫"], anchorTitles: ["长相思", "香蜜沉沉烬如霜", "亲爱的，热爱的"], targetPersonNames: ["杨紫"]),
        PersonAnchor(aliases: ["迪丽热巴"], anchorTitles: ["你是我的荣耀", "三生三世十里桃花"], targetPersonNames: ["迪丽热巴"]),
        PersonAnchor(aliases: ["杨幂"], anchorTitles: ["三生三世十里桃花", "仙剑奇侠传三"], targetPersonNames: ["杨幂"]),
        PersonAnchor(aliases: ["成毅"], anchorTitles: ["莲花楼", "琉璃"], targetPersonNames: ["成毅"]),
        PersonAnchor(aliases: ["汤姆汉克斯", "tom hanks"], anchorTitles: ["阿甘正传", "拯救大兵瑞恩", "荒岛余生"], targetPersonNames: ["汤姆·汉克斯", "Tom Hanks"]),
        PersonAnchor(aliases: ["布拉德皮特", "brad pitt"], anchorTitles: ["搏击俱乐部", "七宗罪", "子弹列车"], targetPersonNames: ["布拉德·皮特", "Brad Pitt"]),
        PersonAnchor(aliases: ["马特达蒙", "matt damon"], anchorTitles: ["火星救援", "谍影重重", "心灵捕手"], targetPersonNames: ["马特·达蒙", "Matt Damon"]),
        PersonAnchor(aliases: ["宋康昊"], anchorTitles: ["寄生虫", "杀人回忆", "辩护人"], targetPersonNames: ["宋康昊"]),
        PersonAnchor(aliases: ["新垣结衣"], anchorTitles: ["逃避虽可耻但有用", "胜者即是正义", "恋空"], targetPersonNames: ["新垣结衣"])
    ]

    public static let commonChineseGenres: Set<String> = [
        "剧情", "喜剧", "动作", "科幻", "悬疑", "爱情", "惊悚", "恐怖",
        "犯罪", "动画", "奇幻", "冒险", "战争", "历史", "家庭", "纪录", "音乐", "西部", "儿童", "武侠", "古装"
    ]

    private static let noiseSuffixes: [String] = [
        "电影", "电视剧", "剧集", "动漫", "动画", "番剧", "国漫", "日漫", "美剧", "韩剧", "港剧",
        "全集", "合集", "系列", "高清", "蓝光", "4k", "hdr", "未删减", "完整版", "第1季", "第2季", "第3季"
    ]

    /// Normalizes a query: Traditional->Simplified, lowercased, strips spaces & punctuation.
    public static func normalize(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = ""
        out.reserveCapacity(trimmed.count)
        for ch in trimmed {
            if ch.isWhitespace || ch.isPunctuation || ch.isSymbol {
                continue
            }
            let simp = tradToSimp[ch] ?? ch
            out.append(contentsOf: String(simp).lowercased())
        }
        return out
    }

    /// Converts Traditional Chinese characters while preserving spacing for Emby API queries.
    public static func simplifiedQuery(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.map { tradToSimp[$0] ?? $0 })
    }

    /// Strips noisy trailing terms like "新海诚电影" -> "新海诚", "星际穿越4K" -> "星际穿越".
    public static func stripNoiseSuffixes(_ text: String) -> String {
        var current = simplifiedQuery(text)
        let lower = current.lowercased()
        for suffix in noiseSuffixes {
            if lower.hasSuffix(suffix) && current.count > suffix.count + 1 {
                current = String(current.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        return current
    }

    /// Generates rich fallback fuzzy tokens (stripped noise, space segments, prefix/suffix/sliding 2-char CJK bigrams)
    /// so typos like "星际传越" or "铃芽的门" still hit "星际穿越" and "铃芽之旅".
    public static func fallbackTokens(for query: String) -> [String] {
        let simp = simplifiedQuery(query)
        var tokens: [String] = []

        let stripped = stripNoiseSuffixes(simp)
        if stripped.count >= 2 && stripped != simp {
            tokens.append(stripped)
        }

        // 1. Space/punctuation split segments (e.g. "星际 穿越" -> ["星际", "穿越"])
        let parts = simp.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .filter { $0.count >= 2 }
        if parts.count > 1 {
            tokens.append(contentsOf: parts)
        }

        // 2. Compact without spaces/punctuation (e.g. "流浪地球 2" -> "流浪地球2")
        let compact = normalize(stripped)
        if compact.count >= 2 && compact != simp.lowercased() {
            tokens.append(compact)
        }

        // 3. Prefix, suffix, and overlapping 2-char windows for typo-tolerant fuzzy search
        let chars = Array(compact)
        if chars.count >= 3 {
            let prefix2 = String(chars.prefix(2))
            let suffix2 = String(chars.suffix(2))
            tokens.append(prefix2)
            if chars.count >= 4 {
                tokens.append(String(chars.prefix(3)))
                tokens.append(suffix2)
                // Middle bigram (catches typos at start or end, e.g. "星际传越" -> "际传", "的铃芽门" -> "铃芽")
                tokens.append(String(chars[1..<3]))
            } else {
                tokens.append(suffix2)
            }
        }

        var seen = Set<String>([simp.lowercased()])
        return tokens.filter { $0.count >= 2 && seen.insert($0.lowercased()).inserted }
    }

    /// Finds matching known filmmaker/actor anchor if query matches (exact, prefix, contains, or stripped noise).
    public static func matchKnownPersonAnchor(for query: String) -> PersonAnchor? {
        let q = normalize(query)
        let strippedQ = normalize(stripNoiseSuffixes(query))
        guard q.count >= 2 else { return nil }
        return knownPersonAnchors.first { anchor in
            anchor.aliases.contains { alias in
                let a = normalize(alias)
                return a == q || a == strippedQ || a.contains(q) || q.contains(a) || (!strippedQ.isEmpty && (a.contains(strippedQ) || strippedQ.contains(a)))
            }
        }
    }

    /// Returns true if all characters of `needle` appear in order inside `haystack`.
    public static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        guard !needle.isEmpty else { return true }
        var nIdx = needle.startIndex
        for ch in haystack {
            if ch == needle[nIdx] {
                nIdx = needle.index(after: nIdx)
                if nIdx == needle.endIndex { return true }
            }
        }
        return false
    }

    /// Character-overlap ratio (0.0...1.0) between normalized query and target title (handles single-char typos like "星际传越" vs "星际穿越").
    public static func characterOverlapRatio(query: String, target: String) -> Double {
        let q = Array(normalize(query))
        let t = Set(normalize(target))
        guard !q.isEmpty, !t.isEmpty else { return 0 }
        let hits = q.filter { t.contains($0) }.count
        return Double(hits) / Double(q.count)
    }

    /// Ranks combined search candidates by fuzzy relevance to the user's query.
    public static func rank(_ items: [MediaItem], query: String, personWorkIds: Set<String> = []) -> [MediaItem] {
        let q = normalize(stripNoiseSuffixes(query))
        guard !q.isEmpty else { return items }

        var seen = Set<String>()
        let unique = items.filter { seen.insert($0.id).inserted }

        return unique.sorted { a, b in
            let sa = relevanceScore(a, normalizedQuery: q, isPersonWork: personWorkIds.contains(a.id))
            let sb = relevanceScore(b, normalizedQuery: q, isPersonWork: personWorkIds.contains(b.id))
            if sa != sb { return sa > sb }
            return (a.communityRating ?? 0) > (b.communityRating ?? 0)
        }
    }

    private static func relevanceScore(_ item: MediaItem, normalizedQuery q: String, isPersonWork: Bool) -> Int {
        let name = normalize(item.name)
        let orig = normalize(item.originalTitle ?? "")
        var score = 0
        if name == q || orig == q {
            score = 1000
        } else if name.hasPrefix(q) || orig.hasPrefix(q) {
            score = 820
        } else if name.contains(q) || orig.contains(q) {
            score = 680
        } else if isPersonWork {
            score = 600
        } else if isSubsequence(q, of: name) || (!orig.isEmpty && isSubsequence(q, of: orig)) {
            score = 500
        } else {
            let overlap = max(characterOverlapRatio(query: q, target: name), characterOverlapRatio(query: q, target: orig))
            if overlap >= 0.70 {
                score = 460
            } else if overlap >= 0.45 {
                score = 340
            } else {
                score = 180
            }
        }
        // Prefer Movies & Series over individual Episodes when scores tie
        if item.type == "Movie" || item.type == "Series" {
            score += 40
        }
        return score
    }
}
