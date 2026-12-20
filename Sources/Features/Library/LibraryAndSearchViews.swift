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
                    NavigationLink(destination: LibraryGridView(library: view)) {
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

public struct LibraryGridView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.horizontalSizeClass) private var sizeClass

    let library: MediaItem

    @State private var items: [MediaItem] = []
    @State private var totalCount: Int = 0
    @State private var isLoading: Bool = false
    @State private var sortBy: String = "DateCreated"
    @State private var onlyUnplayed: Bool = false
    @State private var errorText: String?

    public init(library: MediaItem) {
        self.library = library
    }

    private var columns: [GridItem] {
        let minWidth: CGFloat = sizeClass == .regular ? 148 : 108
        return [GridItem(.adaptive(minimum: minWidth), spacing: 14)]
    }

    public var body: some View {
        ScrollView {
            if let errorText, items.isEmpty {
                EmbyEmptyStateView("加载失败", systemImage: "exclamationmark.triangle", description: errorText)
                    .padding(.top, 60)
            } else {
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(items) { item in
                        NavigationLink(value: item.id) {
                            PosterCard(item: item, baseURL: appState.activeServer?.activeBaseURL ?? "", width: nil)
                        }
                        .buttonStyle(.plain)
                        .onAppear {
                            if item.id == items.last?.id, items.count < totalCount, !isLoading {
                                Task { await loadMore() }
                            }
                        }
                    }
                }
                .padding()

                if isLoading {
                    ProgressView().padding()
                }
            }
        }
        .navigationTitle(totalCount > 0 ? "\(library.localizedLibraryName) (\(totalCount))" : library.localizedLibraryName)
        .navigationDestination(for: String.self) { itemId in
            ItemDetailView(itemId: itemId)
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Picker("排序方式", selection: $sortBy) {
                        Text("最近添加").tag("DateCreated")
                        Text("上映年份").tag("PremiereDate")
                        Text("社区评分").tag("CommunityRating")
                        Text("片名排序").tag("SortName")
                    }
                    Toggle("仅看未播放", isOn: $onlyUnplayed)
                } label: {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                }
            }
        }
        .task(id: "\(library.id)-\(sortBy)-\(onlyUnplayed)") {
            await reload()
        }
    }

    private func reload() async {
        items = []
        totalCount = 0
        await loadMore()
    }

    private func loadMore() async {
        guard let server = appState.activeServer, let token = appState.activeToken else { return }
        isLoading = true
        errorText = nil
        defer { isLoading = false }

        do {
            let page = try await appState.client.fetchLibraryItems(
                profile: server,
                token: token,
                parentId: library.id,
                startIndex: items.count,
                limit: 48,
                sortBy: sortBy,
                sortOrder: sortBy == "SortName" ? "Ascending" : "Descending",
                onlyUnplayed: onlyUnplayed
            )
            items.append(contentsOf: page.items)
            totalCount = page.totalRecordCount ?? items.count
        } catch EmbyError.unauthorized {
            appState.handleUnauthorized()
        } catch {
            errorText = error.localizedDescription
        }
    }
}

public struct SearchView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var query: String = ""
    @State private var results: [MediaItem] = []
    @State private var isSearching: Bool = false

    public init() {}

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: sizeClass == .regular ? 148 : 108), spacing: 14)]
    }

    public var body: some View {
        ScrollView {
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                VStack(alignment: .leading, spacing: 18) {
                    if !appState.searchHistory.isEmpty {
                        HStack {
                            Text("最近搜索").font(.headline)
                            Spacer()
                            Button("清空") { appState.clearSearchHistory() }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 10)], alignment: .leading, spacing: 10) {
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

                    EmbyEmptyStateView("搜索影视库", systemImage: "magnifyingglass", description: "输入电影、剧集或演员关键词")
                        .padding(.top, appState.searchHistory.isEmpty ? 60 : 20)
                }
                .padding()
            } else if isSearching && results.isEmpty {
                ProgressView("搜索中...").padding(.top, 80)
            } else if results.isEmpty {
                EmbyEmptyStateView("未找到相关结果", systemImage: "magnifyingglass", description: "没有找到与「\(query)」匹配的影片")
                    .padding(.top, 80)
            } else {
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(results) { item in
                        NavigationLink(value: item.seriesId ?? item.id) {
                            PosterCard(item: item, baseURL: appState.activeServer?.activeBaseURL ?? "", width: nil)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding()
            }
        }
        .navigationTitle("搜索")
        .searchable(text: $query, prompt: "搜索电影、剧集、单集...")
        .onSubmit(of: .search) {
            appState.recordSearch(query)
        }
        .navigationDestination(for: String.self) { itemId in
            ItemDetailView(itemId: itemId)
        }
        .task(id: query) {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                results = []
                return
            }
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled else { return }
            await performSearch(trimmed)
        }
    }

    private func performSearch(_ term: String) async {
        guard let server = appState.activeServer, let token = appState.activeToken else { return }
        isSearching = true
        defer { isSearching = false }
        if let page = try? await appState.client.searchItems(profile: server, token: token, queryTerm: term) {
            results = page.items
            if !page.items.isEmpty {
                appState.recordSearch(term)
            }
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
                            NavigationLink(value: item.id) {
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
        .navigationDestination(for: String.self) { itemId in
            ItemDetailView(itemId: itemId)
        }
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
                        NavigationLink(value: item.seriesId ?? item.id) {
                            PosterCard(item: item, baseURL: appState.activeServer?.activeBaseURL ?? "", width: nil)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding()
            }
        }
        .navigationTitle("收藏")
        .navigationDestination(for: String.self) { itemId in
            ItemDetailView(itemId: itemId)
        }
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
