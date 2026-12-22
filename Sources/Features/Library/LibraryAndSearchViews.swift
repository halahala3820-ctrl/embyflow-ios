import SwiftUI
import EmbyCore

public struct LibrariesOverviewView: View {
    @EnvironmentObject private var appState: AppState
    private let columns = [GridItem(.adaptive(minimum: 164), spacing: 14)]

    public init() {}

    public var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(appState.views) { view in
                    NavigationLink(value: AppRoute.library(view)) {
                        ZStack(alignment: .bottomLeading) {
                            CachedEmbyImage(
                                url: EmbyClient.imageURL(
                                    baseURL: appState.activeServer?.activeBaseURL ?? "",
                                    itemId: view.id,
                                    type: "Primary",
                                    tag: view.imageTags?["Primary"],
                                    maxWidth: 480
                                )
                            )
                            .aspectRatio(AppTheme.wideAspect, contentMode: .fit)

                            LinearGradient(
                                colors: [.clear, .black.opacity(0.25), .black.opacity(0.76)],
                                startPoint: .top,
                                endPoint: .bottom
                            )

                            Text(view.localizedLibraryName)
                                .font(.headline)
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .padding(.bottom, 10)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                        )
                        .shadow(color: .black.opacity(0.16), radius: 7, x: 0, y: 4)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding()
        }
        .navigationTitle("片库")
    }
}

/// Multi-dimensional Chinese streaming-style Library screen supporting:
/// - Region/Channel instant switching (国产 / 欧美 / 亚洲 / 日韩...)
/// - Real server-side Genre filtering (`/Genres?ParentId=...`)
/// - Year / Decade filtering (`2026..2020`, `2010年代`, `2000年代`, `更早`)
/// - Rating threshold (`8.5分+`, `8分+`, `7分+`), Sort order, and Unplayed toggle.
public struct LibraryGridView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var activeLibrary: MediaItem
    @State private var availableGenres: [String] = []
    @State private var criteria = LibraryFilterCriteria()
    @State private var showFilterPanel: Bool = true

    @State private var items: [MediaItem] = []
    @State private var totalCount: Int = 0
    @State private var hasMore: Bool = false
    @State private var isLoading: Bool = false
    @State private var errorText: String?

    public init(library: MediaItem) {
        _activeLibrary = State(initialValue: library)
    }

    private var columns: [GridItem] {
        let minWidth: CGFloat = sizeClass == .regular ? 148 : 108
        return [GridItem(.adaptive(minimum: minWidth), spacing: 14)]
    }

    private var horizontalPad: CGFloat { sizeClass == .regular ? 22 : 16 }

    private var siblingRegions: [(label: String, library: MediaItem)] {
        RegionChannelGrouper.siblingRegions(for: activeLibrary, allViews: appState.views)
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Sticky pinned Chinese filter bar (always accessible while scrolling posters!)
            if showFilterPanel {
                filterPanel
            } else {
                collapsedFilterSummary
                    .padding(.vertical, 8)
                    .background(.bar)
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let errorText, items.isEmpty {
                        EmbyEmptyStateView("加载失败", systemImage: "exclamationmark.triangle", description: errorText)
                            .padding(.top, 40)
                    } else if isLoading && items.isEmpty {
                        ProgressView(criteria.hasClientFilter ? "正在按条件筛选影片..." : "正在加载片库...")
                            .frame(maxWidth: .infinity)
                            .padding(.top, 60)
                    } else if !isLoading && items.isEmpty {
                        EmbyEmptyStateView(
                            "暂无符合筛选条件的影片",
                            systemImage: "line.3.horizontal.decrease.circle",
                            description: "试试放宽年份、评分或切换其他类型",
                            actionTitle: "重置筛选"
                        ) {
                            criteria.reset()
                        }
                        .padding(.top, 40)
                    } else {
                        if criteria.hasClientFilter {
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(AppTheme.accent)
                                Text("已按条件精准筛选：共匹配 \(totalCount) 部（\(summaryText)）")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                Button(showFilterPanel ? "收起筛选" : "展开筛选") {
                                    withAnimation(.easeInOut(duration: 0.2)) { showFilterPanel.toggle() }
                                }
                                .font(.caption.weight(.medium))
                            }
                            .padding(.horizontal, horizontalPad)
                        }

                        LazyVGrid(columns: columns, spacing: 18) {
                            ForEach(items) { item in
                                NavigationLink(value: AppRoute.item(item.id)) {
                                    PosterCard(item: item, baseURL: appState.activeServer?.activeBaseURL ?? "", width: nil)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("library_poster_\(item.id)")
                                .onAppear {
                                    if item.id == items.last?.id, hasMore, !isLoading {
                                        Task { await loadMore() }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, horizontalPad)
                        .padding(.bottom, 24)

                        if isLoading {
                            ProgressView().frame(maxWidth: .infinity).padding()
                        }
                    }
                }
                .padding(.top, 12)
            }
        }
        .navigationTitle(totalCount > 0 ? "\(activeLibrary.localizedLibraryName) (\(totalCount))" : activeLibrary.localizedLibraryName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !criteria.isDefault {
                    Button("重置") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            criteria.reset()
                        }
                    }
                    .font(.subheadline)
                }
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showFilterPanel.toggle()
                    }
                } label: {
                    Image(systemName: showFilterPanel ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
            }
        }
        .task(id: activeLibrary.id) {
            await loadGenres()
        }
        .task(id: "\(activeLibrary.id)-\(criteria.hashValue)") {
            await reload()
        }
    }

    // MARK: - Chinese Multi-Row Filter Bar

    private var filterPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Row 1: Region / Country sibling libraries (国产 / 欧美 / 亚洲 / 日韩...)
            if !siblingRegions.isEmpty {
                filterRow(title: "地区") {
                    ForEach(siblingRegions, id: \.library.id) { entry in
                        filterPill(
                            entry.label,
                            selected: entry.library.id == activeLibrary.id
                        ) {
                            activeLibrary = entry.library
                        }
                    }
                }
            }

            // Row 2: Genres (loaded live from server)
            if !availableGenres.isEmpty {
                filterRow(title: "类型") {
                    filterPill("全部", selected: criteria.genre == nil) {
                        criteria.genre = nil
                    }
                    ForEach(availableGenres, id: \.self) { genre in
                        filterPill(genre, selected: criteria.genre == genre) {
                            criteria.genre = (criteria.genre == genre) ? nil : genre
                        }
                    }
                }
            }

            // Row 3: Years & Decades
            filterRow(title: "年份") {
                ForEach(YearFilterPreset.allCases) { preset in
                    filterPill(
                        preset == .all ? "全部" : preset.rawValue,
                        selected: criteria.year == preset
                    ) {
                        criteria.year = preset
                    }
                }
            }

            // Row 4: Sort + Rating + Unplayed
            filterRow(title: "排序") {
                ForEach(LibrarySortOption.allCases) { sort in
                    filterPill(sort.displayTitle, selected: criteria.sort == sort) {
                        criteria.sort = sort
                    }
                }
                ForEach(RatingFilterPreset.allCases.filter { $0 != .all }) { rating in
                    filterPill(rating.rawValue, selected: criteria.rating == rating) {
                        criteria.rating = (criteria.rating == rating) ? .all : rating
                    }
                }
                filterPill("仅看 4K", selected: criteria.only4K) {
                    criteria.only4K.toggle()
                }
                filterPill("仅看未看", selected: criteria.onlyUnplayed) {
                    criteria.onlyUnplayed.toggle()
                }
            }
        }
        .padding(.vertical, 10)
        .background(Color.secondary.opacity(0.06))
    }

    private var collapsedFilterSummary: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { showFilterPanel = true }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.caption.weight(.semibold))
                Text(summaryText)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer()
                Text("展开筛选")
                    .font(.caption)
                    .foregroundStyle(AppTheme.accent)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(.horizontal, horizontalPad)
        }
        .buttonStyle(.plain)
    }

    private var summaryText: String {
        var parts: [String] = [activeLibrary.localizedLibraryName]
        if let g = criteria.genre { parts.append(g) }
        if criteria.year != .all { parts.append(criteria.year.rawValue) }
        if criteria.rating != .all { parts.append(criteria.rating.rawValue) }
        if criteria.only4K { parts.append("4K") }
        if criteria.onlyUnplayed { parts.append("未看") }
        parts.append(criteria.sort.displayTitle)
        return parts.joined(separator: " · ")
    }

    private func filterRow<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .leading)
                .padding(.leading, horizontalPad)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    content()
                }
                .padding(.trailing, horizontalPad)
            }
        }
    }

    private func filterPill(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? .white : .primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(selected ? AppTheme.accent : Color.secondary.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Data Loading

    private func loadGenres() async {
        if appState.isDemoMode {
            availableGenres = ["剧情", "科幻", "悬疑", "动作", "喜剧", "爱情", "动画", "奇幻"]
            return
        }
        guard let server = appState.activeServer, let token = appState.activeToken else { return }
        if let list = try? await appState.client.fetchGenres(profile: server, token: token, parentId: activeLibrary.id),
           !list.isEmpty {
            availableGenres = list
        } else {
            availableGenres = ["剧情", "喜剧", "动作", "科幻", "悬疑", "爱情", "动画", "奇幻", "犯罪", "惊悚", "战争", "纪录"]
        }
    }

    private func reload() async {
        items = []
        totalCount = 0
        hasMore = false
        await loadMore()
    }

    private func loadMore() async {
        if appState.isDemoMode {
            let pool = DemoFixtures.heroItems + DemoFixtures.latestItems
            var seen = Set<String>()
            let unique = pool.filter { seen.insert($0.id).inserted }
            items = unique.filter { criteria.matches($0) }
            totalCount = items.count
            hasMore = false
            return
        }
        guard let server = appState.activeServer, let token = appState.activeToken else { return }
        isLoading = true
        errorText = nil
        defer { isLoading = false }

        do {
            let page = try await appState.client.fetchFilteredLibraryPage(
                profile: server,
                token: token,
                parentId: activeLibrary.id,
                criteria: criteria,
                offset: items.count,
                pageSize: 48
            )
            var existingIds = Set(items.map(\.id))
            let fresh = page.items.filter { existingIds.insert($0.id).inserted }
            items.append(contentsOf: fresh)
            totalCount = page.totalMatchedCount
            hasMore = page.hasMore && !fresh.isEmpty
        } catch is CancellationError {
            return
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            return
        } catch EmbyError.unauthorized {
            appState.handleUnauthorized()
        } catch {
            if !Task.isCancelled {
                errorText = error.localizedDescription
            }
        }
    }
}

/// Smart Fuzzy + Person (Director/Actor) + Genre Search screen.
/// Searching "新海诚", "宫崎骏", "诺兰", "周星驰", or partial/Traditional titles resolves
/// both matching People cards and their full filmography seamlessly.
public struct SearchView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.horizontalSizeClass) private var sizeClass

    private enum SearchCategoryTab: String, CaseIterable {
        case all = "全部"
        case movies = "电影"
        case series = "剧集"
        case people = "影人"
    }

    @State private var query: String = ""
    @State private var result = SmartSearchResult()
    @State private var isSearching: Bool = false
    @State private var activeCategory: SearchCategoryTab = .all
    @State private var hotSuggestions: [String] = ["新海诚", "宫崎骏", "诺兰", "周星驰", "星际穿越", "科幻", "悬疑", "动画"]

    private var filteredSearchItems: [MediaItem] {
        switch activeCategory {
        case .all: return result.items
        case .movies: return result.items.filter { $0.type == "Movie" }
        case .series: return result.items.filter { $0.type == "Series" || $0.type == "Episode" }
        case .people: return []
        }
    }

    public init(initialQuery: String = "") {
        _query = State(initialValue: initialQuery)
    }

    private var baseURL: String { appState.activeServer?.activeBaseURL ?? "" }
    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: sizeClass == .regular ? 148 : 108), spacing: 14)]
    }

    public var body: some View {
        ScrollView {
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                VStack(alignment: .leading, spacing: 22) {
                    if !appState.searchHistory.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("最近搜索").font(.headline)
                                Spacer()
                                Button("清空") { appState.clearSearchHistory() }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: 10)], alignment: .leading, spacing: 10) {
                                ForEach(appState.searchHistory, id: \.self) { term in
                                    Button {
                                        query = term
                                    } label: {
                                        Text(term)
                                            .font(.subheadline)
                                            .lineLimit(1)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 7)
                                            .frame(maxWidth: .infinity)
                                            .background(Color.secondary.opacity(0.12), in: Capsule())
                                            .foregroundStyle(.primary)
                                    }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button("删除此记录", role: .destructive) {
                                            appState.removeSearchHistory(term)
                                        }
                                    }
                                }
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("热门搜索 · 支持片名 / 导演 / 演员 / 类型").font(.headline)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 10)], alignment: .leading, spacing: 10) {
                            ForEach(hotSuggestions, id: \.self) { term in
                                Button {
                                    query = term
                                } label: {
                                    Text(term)
                                        .font(.subheadline)
                                        .lineLimit(1)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .frame(maxWidth: .infinity)
                                        .background(AppTheme.accent.opacity(0.12), in: Capsule())
                                        .foregroundStyle(AppTheme.accent)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    EmbyEmptyStateView(
                        "搜片名、导演、演员或类型",
                        systemImage: "magnifyingglass",
                        description: "支持模糊搜索与简繁体自动识别，例如搜「新海诚」「诺兰」「铃芽」「科幻」"
                    )
                    .padding(.top, 12)
                }
                .padding()
            } else if isSearching && result.items.isEmpty && result.persons.isEmpty {
                ProgressView("正在全库智能检索...").padding(.top, 80)
            } else if result.items.isEmpty && result.persons.isEmpty {
                EmbyEmptyStateView(
                    "未找到相关结果",
                    systemImage: "magnifyingglass",
                    description: "没有找到与「\(query)」匹配的影片或影人，可以尝试更短的关键词"
                )
                .padding(.top, 80)
            } else {
                VStack(alignment: .leading, spacing: 18) {
                    // Chinese streaming-style result category filter bar (全部 / 电影 / 剧集 / 影人)
                    Picker("分类", selection: $activeCategory) {
                        ForEach(SearchCategoryTab.allCases, id: \.self) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)

                    if let hint = result.hint {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkles")
                                .foregroundStyle(AppTheme.accent)
                            Text(hint)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal)
                    }

                    // Matched Directors / Actors horizontal avatar row
                    if !result.persons.isEmpty && (activeCategory == .all || activeCategory == .people) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("相关影人（\(result.persons.count)）").font(.headline).padding(.horizontal)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 14) {
                                    ForEach(result.persons) { person in
                                        NavigationLink(value: AppRoute.person(person)) {
                                            VStack(spacing: 6) {
                                                CachedEmbyImage(
                                                    url: EmbyClient.imageURL(
                                                        baseURL: baseURL,
                                                        itemId: person.id,
                                                        type: "Primary",
                                                        tag: person.primaryImageTag,
                                                        maxWidth: 200
                                                    )
                                                )
                                                .frame(width: 64, height: 64)
                                                .clipShape(Circle())
                                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))

                                                Text(person.name)
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                            }
                                            .frame(width: 76)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.horizontal)
                            }
                        }
                    }

                    // Matched Movies & Series
                    if !filteredSearchItems.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("相关影视（\(filteredSearchItems.count)）")
                                .font(.headline)
                                .padding(.horizontal)
                            LazyVGrid(columns: columns, spacing: 18) {
                                ForEach(filteredSearchItems) { item in
                                    NavigationLink(value: AppRoute.item(item.seriesId ?? item.id)) {
                                        PosterCard(item: item, baseURL: baseURL, width: nil)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("search_poster_\(item.id)")
                                }
                            }
                            .padding(.horizontal)
                        }
                    } else if activeCategory != .all {
                        EmbyEmptyStateView("该分类下暂无匹配结果", systemImage: "film.stack")
                            .padding(.top, 36)
                    }
                }
                .padding(.vertical)
            }
        }
        .navigationTitle("搜索")
        .searchable(text: $query, prompt: "搜片名、导演（如新海诚）、演员、类型...")
        .onSubmit(of: .search) {
            appState.recordSearch(query)
        }
        .task {
            if !appState.isDemoMode, let server = appState.activeServer, let token = appState.activeToken {
                let dynamic = await appState.client.fetchHotSearchSuggestions(profile: server, token: token)
                if !dynamic.isEmpty { hotSuggestions = dynamic }
            }
        }
        .task(id: query) {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                result = SmartSearchResult()
                return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await performSearch(trimmed)
        }
    }

    private func performSearch(_ term: String) async {
        if appState.isDemoMode {
            let pool = DemoFixtures.heroItems + DemoFixtures.latestItems
            var seen = Set<String>()
            let unique = pool.filter { seen.insert($0.id).inserted }
            let norm = SearchQueryNormalizer.normalize(term)
            let matched = unique.filter { item in
                SearchQueryNormalizer.normalize(item.name).contains(norm)
                    || SearchQueryNormalizer.characterOverlapRatio(query: term, target: item.name) >= 0.45
                    || LibraryFilterCriteria(genre: term).matches(item)
            }
            result = SmartSearchResult(
                persons: [],
                items: matched.isEmpty ? unique : SearchQueryNormalizer.rank(matched, query: term),
                hint: "已为你找到与「\(term)」相关的演示影片"
            )
            return
        }
        guard let server = appState.activeServer, let token = appState.activeToken else { return }
        isSearching = true
        defer { isSearching = false }
        let res = await appState.client.smartSearch(
            profile: server,
            token: token,
            queryTerm: term,
            personIndex: appState.personIndex
        )
        result = res
        if !res.items.isEmpty || !res.persons.isEmpty {
            appState.recordSearch(term)
        }
    }
}

public struct PersonWorksView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.horizontalSizeClass) private var sizeClass

    let person: PersonRef
    @State private var items: [MediaItem] = []
    @State private var isLoading: Bool = true

    public init(person: PersonRef) {
        self.person = person
    }

    private var baseURL: String { appState.activeServer?.activeBaseURL ?? "" }
    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: sizeClass == .regular ? 148 : 108), spacing: 14)]
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                HStack(spacing: 16) {
                    CachedEmbyImage(
                        url: EmbyClient.imageURL(
                            baseURL: baseURL,
                            itemId: person.id,
                            type: "Primary",
                            tag: person.primaryImageTag,
                            maxWidth: 240
                        )
                    )
                    .frame(width: 84, height: 84)
                    .clipShape(Circle())

                    VStack(alignment: .leading, spacing: 4) {
                        Text(person.name).font(.title2.bold())
                        if let type = person.type, !type.isEmpty {
                            Text(type).font(.subheadline).foregroundStyle(.secondary)
                        }
                        if !items.isEmpty {
                            Text("站内共收录 \(items.count) 部作品").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }
                .padding(.horizontal)

                if isLoading && items.isEmpty {
                    ProgressView("加载作品列表...").padding(.top, 40)
                } else if items.isEmpty {
                    EmbyEmptyStateView("暂无相关作品", systemImage: "person.crop.circle")
                        .padding(.top, 40)
                } else {
                    LazyVGrid(columns: columns, spacing: 18) {
                        ForEach(items) { item in
                            NavigationLink(value: AppRoute.item(item.id)) {
                                PosterCard(item: item, baseURL: baseURL, width: nil)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }
            }
            .padding(.vertical)
        }
        .navigationTitle(person.name)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: person.id) {
            await loadWorks()
        }
    }

    private func loadWorks() async {
        guard let server = appState.activeServer, let token = appState.activeToken else { return }
        isLoading = true
        defer { isLoading = false }
        if let list = try? await appState.client.fetchPersonItems(profile: server, token: token, personId: person.id) {
            items = list
        }
    }
}

public struct FavoritesView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var items: [MediaItem] = []
    @State private var isLoading: Bool = false

    public init() {}

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: sizeClass == .regular ? 148 : 108), spacing: 14)]
    }

    public var body: some View {
        ScrollView {
            if items.isEmpty && !isLoading {
                EmbyEmptyStateView("暂无收藏", systemImage: "heart", description: "在影片详情页点击收藏后将展示在这里")
                    .padding(.top, 80)
            } else {
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(items) { item in
                        NavigationLink(value: AppRoute.item(item.seriesId ?? item.id)) {
                            PosterCard(item: item, baseURL: appState.activeServer?.activeBaseURL ?? "", width: nil)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding()
            }
        }
        .navigationTitle("收藏")
        .refreshable { await loadFavorites() }
        .task { await loadFavorites() }
    }

    private func loadFavorites() async {
        guard let server = appState.activeServer, let token = appState.activeToken else { return }
        isLoading = true
        defer { isLoading = false }
        if let page = try? await appState.client.fetchFavorites(profile: server, token: token) {
            items = page.items
        }
    }
}
