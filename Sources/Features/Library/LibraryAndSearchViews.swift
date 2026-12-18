import SwiftUI
import EmbyCore

public struct LibrariesOverviewView: View {
    @Environment(AppState.self) private var appState
    private let columns = [GridItem(.adaptive(minimum: 160), spacing: 14)]

    public init() {}

    public var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(appState.views) { view in
                    NavigationLink(destination: LibraryGridView(library: view)) {
                        VStack(alignment: .leading, spacing: 6) {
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
                            .clipShape(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))

                            Text(view.name)
                                .font(.headline)
                                .foregroundStyle(.primary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding()
        }
        .navigationTitle("媒体库")
    }
}

public struct LibraryGridView: View {
    @Environment(AppState.self) private var appState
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
                ContentUnavailableView("加载失败", systemImage: "exclamationmark.triangle", description: Text(errorText))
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
        .navigationTitle(library.name)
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
    @Environment(AppState.self) private var appState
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
                ContentUnavailableView("搜索影视库", systemImage: "magnifyingglass", description: Text("输入电影、剧集或演员关键词"))
                    .padding(.top, 80)
            } else if isSearching && results.isEmpty {
                ProgressView("搜索中...").padding(.top, 80)
            } else if results.isEmpty {
                ContentUnavailableView.search(text: query).padding(.top, 80)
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
        .navigationDestination(for: String.self) { itemId in
            ItemDetailView(itemId: itemId)
        }
        .task(id: query) {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 1 else {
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
        }
    }
}

public struct FavoritesView: View {
    @Environment(AppState.self) private var appState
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
                ContentUnavailableView("暂无收藏", systemImage: "heart", description: Text("在影片详情页点击收藏后将展示在这里"))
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
