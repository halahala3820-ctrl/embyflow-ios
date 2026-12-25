import SwiftUI
import UIKit
import EmbyCore

private struct HomeBaseSnapshot: Codable {
    let hero: [MediaItem]
    let views: [MediaItem]
    let resume: [MediaItem]
}

public struct HomeView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var heroItems: [MediaItem] = []
    @State private var heroIndex: Int = 0
    @State private var resumeItems: [MediaItem] = []
    @State private var isLoading: Bool = false
    @State private var errorText: String?
    @State private var refreshNonce: Int = 0

    public init() {}

    private var baseURL: String { appState.activeServer?.activeBaseURL ?? "" }
    private var heroHeight: CGFloat { sizeClass == .regular ? 430 : 320 }
    private var horizontalPadding: CGFloat { sizeClass == .regular ? 24 : 16 }

    public var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                // Chinese streaming-style top channel pill bar (精选 / 国产电影 / 国产剧 / 欧美电影 / 欧美剧...)
                if !appState.views.isEmpty {
                    channelBar
                }

                // Apple TV+ Minimal Cinema Hero Stage
                if !heroItems.isEmpty {
                    heroCarousel
                } else if isLoading {
                    ShimmerPlaceholder(cornerRadius: sizeClass == .regular ? AppTheme.heroRadius : 16)
                        .frame(height: heroHeight)
                        .padding(.horizontal, horizontalPadding)
                }

                if let errorText, heroItems.isEmpty && appState.views.isEmpty {
                    EmbyEmptyStateView(
                        "加载失败",
                        systemImage: "wifi.exclamationmark",
                        description: errorText,
                        actionTitle: "重试"
                    ) {
                        Task { await refreshHome(forceHero: true) }
                    }
                    .padding(.vertical, 48)
                }

                // Continue Watching
                if !resumeItems.isEmpty {
                    sectionHeader("继续观看", count: resumeItems.count)
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 14) {
                            ForEach(resumeItems) { item in
                                NavigationLink(value: AppRoute.item(item.seriesId ?? item.id)) {
                                    WideContinueCard(
                                        item: item,
                                        baseURL: baseURL,
                                        width: sizeClass == .regular ? 290 : 248
                                    ) {
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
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

                // Curated Hot Rankings preview shelf (总榜 / 电影 / 电视剧 / 综艺 / 动漫)
                if !appState.views.isEmpty || appState.isDemoMode {
                    HomeRankingsPreviewShelf(
                        horizontalPadding: horizontalPadding,
                        cardWidth: sizeClass == .regular ? 156 : 126,
                        refreshNonce: refreshNonce
                    )
                }

                // Curated per-category latest rows with natural Chinese channel names (国产电影 / 国产剧 / 欧美剧...)
                ForEach(appState.views) { view in
                    LazyLibraryRow(
                        view: view,
                        refreshNonce: refreshNonce,
                        horizontalPadding: horizontalPadding,
                        posterWidth: sizeClass == .regular ? 156 : 124
                    )
                }
            }
            .padding(.top, 6)
            .padding(.bottom, 36)
        }
        .navigationTitle(AppTheme.brandName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if sizeClass != .regular {
                ToolbarItem(placement: .topBarLeading) {
                    RouteQuickMenu()
                }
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
        .onChange(of: appState.playbackRefreshNonce) { _ in
            Task { await refreshHome(forceHero: false) }
        }
        .task(id: heroItems.count) {
            guard heroItems.count > 1 else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 7_000_000_000)
                guard !Task.isCancelled, !heroItems.isEmpty else { break }
                withAnimation(.easeInOut(duration: 0.45)) {
                    heroIndex = (heroIndex + 1) % heroItems.count
                }
            }
        }
    }

    // MARK: - Chinese Channel Filter Bar

    private var channelBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                Text("精选")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(AppTheme.accent, in: Capsule())

                NavigationLink(value: AppRoute.rankings(.all)) {
                    HStack(spacing: 4) {
                        Image(systemName: "flame.fill")
                            .font(.caption.weight(.bold))
                        Text("排行榜")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 7)
                    .background(
                        LinearGradient(
                            colors: [Color(red: 1.0, green: 0.34, blue: 0.16), Color(red: 0.98, green: 0.56, blue: 0.14)],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("home_rankings_pill")

                ForEach(appState.views) { view in
                    NavigationLink(value: AppRoute.library(view)) {
                        Text(view.localizedLibraryName)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, 2)
        }
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).font(.title3.bold())
            Text("\(count)").font(.subheadline).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, horizontalPadding)
    }

    // MARK: - Apple TV+ Cinema Hero Stage

    private var heroCarousel: some View {
        TabView(selection: $heroIndex) {
            ForEach(Array(heroItems.enumerated()), id: \.element.id) { idx, item in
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
                        colors: [.clear, .black.opacity(0.22), .black.opacity(0.86)],
                        startPoint: .top,
                        endPoint: .bottom
                    )

                    VStack(alignment: .leading, spacing: 9) {
                        HStack(spacing: 7) {
                            if let year = item.productionYear {
                                MediaBadgePill(String(year), style: .glassOnMedia)
                            }
                            if let rating = item.communityRating, rating > 0 {
                                MediaBadgePill("★ \(String(format: "%.1f", rating))", style: .glassOnMedia)
                            }
                            if let firstSource = item.mediaSources?.first {
                                ForEach(firstSource.specBadges.prefix(3), id: \.self) { badge in
                                    MediaBadgePill(badge, style: .glassOnMedia)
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
                                .lineLimit(sizeClass == .regular ? 2 : 2)
                                .frame(maxWidth: 620, alignment: .leading)
                        }

                        HStack(spacing: 12) {
                            if item.isPlayable {
                                Button {
                                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                    appState.activePlayback = PlaybackRequest(item: item)
                                } label: {
                                    Label("立即播放", systemImage: "play.fill")
                                        .font(.subheadline.weight(.semibold))
                                        .padding(.horizontal, 18)
                                        .padding(.vertical, 10)
                                        .background(.white, in: Capsule())
                                        .foregroundStyle(.black)
                                }
                                .buttonStyle(.plain)
                            }

                            NavigationLink(value: AppRoute.item(item.id)) {
                                Label("查看详情", systemImage: "info.circle")
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 10)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .overlay(Capsule().strokeBorder(.white.opacity(0.25), lineWidth: 0.6))
                                    .foregroundStyle(.white)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("hero_detail_button")
                        }
                        .padding(.top, 4)
                    }
                    .padding(sizeClass == .regular ? 26 : 18)
                    .padding(.bottom, 22)
                }
                .clipShape(RoundedRectangle(cornerRadius: sizeClass == .regular ? AppTheme.heroRadius : 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: sizeClass == .regular ? AppTheme.heroRadius : 16, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(0.20), radius: 12, x: 0, y: 6)
                .padding(.horizontal, horizontalPadding)
                .tag(idx)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .automatic))
        .frame(height: heroHeight + 12)
    }

    private func loadWithSWR() async {
        if appState.isDemoMode {
            heroItems = DemoFixtures.heroItems
            appState.views = DemoFixtures.views
            resumeItems = DemoFixtures.resumeItems
            return
        }
        guard let server = appState.activeServer else { return }
        let snapKey = "home_base_\(server.id.uuidString)_r\(server.activeRouteIndex)"
        if let cached = await appState.snapshots.read(HomeBaseSnapshot.self, key: snapKey) {
            heroItems = ContentFilterPolicy.filter(cached.hero, for: server)
            appState.views = ContentFilterPolicy.filter(cached.views, for: server)
            resumeItems = ContentFilterPolicy.filter(cached.resume, for: server)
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
                heroIndex = 0
            }
            refreshNonce += 1

            await appState.snapshots.write(
                HomeBaseSnapshot(hero: heroItems, views: views, resume: resumeItems),
                key: "home_base_\(server.id.uuidString)_r\(server.activeRouteIndex)"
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

/// On-demand lazy row for each localized library (prevents firing 17 simultaneous requests at launch).
private struct LazyLibraryRow: View {
    @EnvironmentObject private var appState: AppState

    let view: MediaItem
    let refreshNonce: Int
    let horizontalPadding: CGFloat
    let posterWidth: CGFloat

    @State private var items: [MediaItem] = []
    @State private var isLoading: Bool = false

    private var baseURL: String { appState.activeServer?.activeBaseURL ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("\(view.localizedLibraryName) · 最近更新")
                    .font(.title3.bold())
                Spacer()
                NavigationLink(value: AppRoute.library(view)) {
                    HStack(spacing: 3) {
                        Text("全部")
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, horizontalPadding)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    if items.isEmpty && isLoading {
                        ForEach(0..<6, id: \.self) { _ in
                            VStack(alignment: .leading, spacing: 6) {
                                RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                                    .fill(Color.secondary.opacity(0.14))
                                    .frame(width: posterWidth, height: posterWidth / AppTheme.posterAspect)
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(Color.secondary.opacity(0.14))
                                    .frame(width: posterWidth * 0.72, height: 12)
                            }
                        }
                    } else {
                        ForEach(items) { item in
                            NavigationLink(value: AppRoute.item(item.id)) {
                                PosterCard(item: item, baseURL: baseURL, width: posterWidth)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, horizontalPadding)
            }
        }
        .task(id: "\(view.id)-\(refreshNonce)-\(appState.activeServer?.activeRouteIndex ?? 0)") {
            await loadRow()
        }
    }

    private func loadRow() async {
        if appState.isDemoMode {
            items = DemoFixtures.latestItems
            return
        }
        guard let server = appState.activeServer, let token = appState.activeToken else { return }
        let snapKey = "row_\(server.id.uuidString)_r\(server.activeRouteIndex)_\(view.id)"
        if items.isEmpty, let cached = await appState.snapshots.read([MediaItem].self, key: snapKey) {
            items = ContentFilterPolicy.filter(cached, for: server)
        }
        isLoading = items.isEmpty
        defer { isLoading = false }
        if let fresh = try? await appState.client.fetchLatestItems(profile: server, token: token, parentId: view.id, limit: 16),
           !fresh.isEmpty {
            items = fresh
            await appState.snapshots.write(fresh, key: snapKey)
        }
    }
}
