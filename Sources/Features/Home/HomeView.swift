import SwiftUI
import EmbyCore

private struct HomeSnapshotPayload: Codable {
    let hero: [MediaItem]
    let views: [MediaItem]
    let resume: [MediaItem]
    let latestByLibrary: [String: [MediaItem]]
}

public struct HomeView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var heroItems: [MediaItem] = []
    @State private var resumeItems: [MediaItem] = []
    @State private var latestByLibrary: [String: [MediaItem]] = [:]
    @State private var isLoading: Bool = false
    @State private var errorText: String?

    public init() {}

    private var baseURL: String { appState.activeServer?.activeBaseURL ?? "" }
    private var heroHeight: CGFloat { sizeClass == .regular ? 430 : 300 }

    public var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 26) {
                if !heroItems.isEmpty {
                    heroCarousel
                } else if isLoading {
                    RoundedRectangle(cornerRadius: 0)
                        .fill(Color.secondary.opacity(0.14))
                        .frame(height: heroHeight)
                }

                if let errorText, heroItems.isEmpty && appState.views.isEmpty {
                    ContentUnavailableView {
                        Label("加载失败", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(errorText)
                    } actions: {
                        Button("重试") { Task { await refreshHome(forceHero: true) } }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding(.vertical, 48)
                }

                if !resumeItems.isEmpty {
                    sectionHeader("继续观看", count: resumeItems.count)
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 14) {
                            ForEach(resumeItems) { item in
                                NavigationLink(value: item.seriesId ?? item.id) {
                                    WideContinueCard(
                                        item: item,
                                        baseURL: baseURL,
                                        width: sizeClass == .regular ? 290 : 245
                                    ) {
                                        appState.activePlayback = PlaybackRequest(item: item)
                                    }
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button {
                                        appState.activePlayback = PlaybackRequest(item: item)
                                    } label: {
                                        Label("立即继续播放", systemImage: "play.fill")
                                    }
                                    Button {
                                        Task { await markPlayed(item) }
                                    } label: {
                                        Label("标记为已看（移出续看）", systemImage: "checkmark.circle")
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, horizontalPadding)
                    }
                }

                if !appState.views.isEmpty {
                    sectionHeader("我的媒体", count: appState.views.count)
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 14) {
                            ForEach(appState.views) { view in
                                NavigationLink(destination: LibraryGridView(library: view)) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        CachedEmbyImage(
                                            url: EmbyClient.imageURL(
                                                baseURL: baseURL,
                                                itemId: view.id,
                                                type: "Primary",
                                                tag: view.imageTags?["Primary"],
                                                maxWidth: 480
                                            )
                                        )
                                        .frame(width: sizeClass == .regular ? 220 : 176, height: sizeClass == .regular ? 124 : 99)
                                        .clipShape(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))

                                        Text(view.name)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, horizontalPadding)
                    }
                }

                ForEach(appState.views) { view in
                    if let items = latestByLibrary[view.id], !items.isEmpty {
                        HStack {
                            Text("最新 · \(view.name)")
                                .font(.title3.bold())
                            Spacer()
                            NavigationLink("全部", destination: LibraryGridView(library: view))
                                .font(.subheadline)
                        }
                        .padding(.horizontal, horizontalPadding)

                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 14) {
                                ForEach(items) { item in
                                    NavigationLink(value: item.id) {
                                        PosterCard(
                                            item: item,
                                            baseURL: baseURL,
                                            width: sizeClass == .regular ? 156 : 128
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, horizontalPadding)
                        }
                    }
                }
            }
            .padding(.bottom, 32)
        }
        .navigationTitle("首页")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: String.self) { itemId in
            ItemDetailView(itemId: itemId)
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                RouteQuickMenu()
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await refreshHome(forceHero: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .refreshable {
            await refreshHome(forceHero: true)
        }
        .task(id: "\(appState.activeServer?.id.uuidString ?? "")-\(appState.activeServer?.activeRouteIndex ?? 0)") {
            await loadWithSWR()
        }
    }

    private var horizontalPadding: CGFloat {
        sizeClass == .regular ? 24 : 16
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).font(.title3.bold())
            Text("\(count)").font(.subheadline).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, horizontalPadding)
    }

    private var heroCarousel: some View {
        TabView {
            ForEach(heroItems) { item in
                ZStack(alignment: .bottomLeading) {
                    CachedEmbyImage(
                        url: EmbyClient.imageURL(
                            baseURL: baseURL,
                            itemId: item.id,
                            type: "Backdrop",
                            tag: item.backdropImageTags?.first,
                            maxWidth: 1400
                        )
                    )
                    .frame(height: heroHeight)
                    .clipped()

                    LinearGradient(
                        colors: [.clear, .black.opacity(0.25), .black.opacity(0.82)],
                        startPoint: .top,
                        endPoint: .bottom
                    )

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            if let year = item.productionYear {
                                MediaBadgePill(String(year), highlighted: true)
                            }
                            if let rating = item.communityRating, rating > 0 {
                                MediaBadgePill("★ \(String(format: "%.1f", rating))")
                            }
                            if let firstSource = item.mediaSources?.first {
                                ForEach(firstSource.specBadges.prefix(3), id: \.self) { badge in
                                    MediaBadgePill(badge)
                                }
                            }
                        }

                        Text(item.name)
                            .font(sizeClass == .regular ? .largeTitle.bold() : .title2.bold())
                            .foregroundStyle(.white)
                            .lineLimit(2)

                        if let overview = item.overview, !overview.isEmpty {
                            Text(overview)
                                .font(.footnote)
                                .foregroundStyle(.white.opacity(0.86))
                                .lineLimit(sizeClass == .regular ? 3 : 2)
                                .frame(maxWidth: 620, alignment: .leading)
                        }

                        HStack(spacing: 12) {
                            NavigationLink(value: item.id) {
                                Label("查看详情", systemImage: "info.circle.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 9)
                                    .background(.white, in: Capsule())
                                    .foregroundStyle(.black)
                            }
                            .buttonStyle(.plain)

                            if item.isPlayable {
                                Button {
                                    appState.activePlayback = PlaybackRequest(item: item)
                                } label: {
                                    Label("立即播放", systemImage: "play.fill")
                                        .font(.subheadline.weight(.semibold))
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 9)
                                        .background(.ultraThinMaterial, in: Capsule())
                                        .foregroundStyle(.white)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.top, 4)
                    }
                    .padding(horizontalPadding)
                    .padding(.bottom, 22)
                }
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .automatic))
        .frame(height: heroHeight)
    }

    private func loadWithSWR() async {
        guard let server = appState.activeServer else { return }
        let snapKey = "home_\(server.id.uuidString)"
        if let cached = await appState.snapshots.read(HomeSnapshotPayload.self, key: snapKey) {
            heroItems = cached.hero
            appState.views = cached.views
            resumeItems = cached.resume
            latestByLibrary = cached.latestByLibrary
        }
        await refreshHome(forceHero: heroItems.isEmpty)
    }

    private func refreshHome(forceHero: Bool) async {
        guard let server = appState.activeServer, let token = appState.activeToken else { return }
        isLoading = true
        errorText = nil
        defer { isLoading = false }

        do {
            async let viewsTask = appState.client.fetchViews(profile: server, token: token)
            async let resumeTask = appState.client.fetchResumeItems(profile: server, token: token)
            async let heroTask = fetchHeroIfNeeded(server: server, token: token, force: forceHero)

            let (views, resumePage, hero) = try await (viewsTask, resumeTask, heroTask)
            appState.views = views
            resumeItems = resumePage.items
            if forceHero || heroItems.isEmpty {
                heroItems = hero
            }

            var latestMap = latestByLibrary
            await withTaskGroup(of: (String, [MediaItem]?).self) { group in
                for view in views.prefix(6) {
                    group.addTask {
                        let items = try? await appState.client.fetchLatestItems(profile: server, token: token, parentId: view.id)
                        return (view.id, items)
                    }
                }
                for await (viewId, items) in group {
                    if let items { latestMap[viewId] = items }
                }
            }
            latestByLibrary = latestMap

            await appState.snapshots.write(
                HomeSnapshotPayload(hero: heroItems, views: views, resume: resumeItems, latestByLibrary: latestMap),
                key: "home_\(server.id.uuidString)"
            )
        } catch EmbyError.unauthorized {
            appState.handleUnauthorized()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func fetchHeroIfNeeded(server: ServerProfile, token: String, force: Bool) async throws -> [MediaItem] {
        if force || heroItems.isEmpty {
            return try await appState.client.fetchHeroItems(profile: server, token: token)
        }
        return heroItems
    }

    private func markPlayed(_ item: MediaItem) async {
        guard let server = appState.activeServer, let token = appState.activeToken else { return }
        do {
            try await appState.client.setPlayed(profile: server, token: token, itemId: item.id, played: true)
            resumeItems.removeAll { $0.id == item.id }
            appState.showToast("已标记为看过")
        } catch {
            appState.showToast(error.localizedDescription)
        }
    }
}
