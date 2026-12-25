import SwiftUI
import UIKit
import EmbyCore

/// Full-featured Chinese streaming-style 排行榜 (总榜 / 电影 / 电视剧 / 综艺 / 动漫 / 纪录片)
/// supporting 热播榜 (综合热度) / 高分榜 (口碑评分) / 飙升新片 (最新上线) on both iPhone & iPad.
public struct RankingsView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var selectedCategory: RankingCategory
    @State private var selectedBoard: RankingBoardType = .hot
    @State private var entries: [RankedMediaEntry] = []
    @State private var isLoading: Bool = false
    @State private var errorText: String?

    public init(initialCategory: RankingCategory = .all) {
        _selectedCategory = State(initialValue: initialCategory)
    }

    private var baseURL: String { appState.activeServer?.activeBaseURL ?? "" }
    private var horizontalPadding: CGFloat { sizeClass == .regular ? 24 : 16 }
    private var isPad: Bool { sizeClass == .regular }

    public var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                headerBanner
                categoryBar
                boardTypeBar

                if isLoading && entries.isEmpty {
                    loadingSkeleton
                } else if let errorText, entries.isEmpty {
                    EmbyEmptyStateView(
                        "榜单加载失败",
                        systemImage: "flame.slash",
                        description: errorText,
                        actionTitle: "重试"
                    ) {
                        Task { await loadBoard(forceRefresh: true) }
                    }
                    .padding(.vertical, 48)
                } else if entries.isEmpty {
                    EmbyEmptyStateView(
                        "当前分类暂无上榜内容",
                        systemImage: "sparkles.tv",
                        description: "该线路暂未匹配到「\(selectedCategory.title)」片库，可切换其他分类或刷新重试。",
                        actionTitle: "刷新榜单"
                    ) {
                        Task { await loadBoard(forceRefresh: true) }
                    }
                    .padding(.vertical, 48)
                } else {
                    // Top 3 Spotlight Podium
                    let top3 = Array(entries.prefix(3))
                    if !top3.isEmpty {
                        topThreeSection(top3)
                    }

                    // #4 - #30 Ranked List
                    let rest = Array(entries.dropFirst(3))
                    if !rest.isEmpty {
                        HStack {
                            Text("人气排行 · TOP 4 - \(entries.count)")
                                .font(.headline.bold())
                            Spacer()
                            Text("按\(selectedBoard.shortDescription)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, horizontalPadding)
                        .padding(.top, 4)

                        if isPad {
                            let columns = [
                                GridItem(.flexible(), spacing: 14),
                                GridItem(.flexible(), spacing: 14)
                            ]
                            LazyVGrid(columns: columns, spacing: 12) {
                                ForEach(rest) { entry in
                                    rankedRowLink(entry)
                                }
                            }
                            .padding(.horizontal, horizontalPadding)
                        } else {
                            LazyVStack(spacing: 11) {
                                ForEach(rest) { entry in
                                    rankedRowLink(entry)
                                }
                            }
                            .padding(.horizontal, horizontalPadding)
                        }
                    }
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 36)
        }
        .navigationTitle("热播排行榜")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await loadBoard(forceRefresh: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("刷新榜单")
            }
        }
        .refreshable {
            await loadBoard(forceRefresh: true)
        }
        .task(id: "\(selectedCategory.rawValue)-\(selectedBoard.rawValue)-\(appState.activeServer?.id.uuidString ?? "")-\(appState.activeServer?.activeRouteIndex ?? 0)") {
            await loadBoard(forceRefresh: false)
        }
    }

    // MARK: - Header Banner

    private var headerBanner: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(
                colors: [
                    Color(red: 0.78, green: 0.18, blue: 0.10),
                    Color(red: 0.42, green: 0.12, blue: 0.24),
                    Color(red: 0.10, green: 0.12, blue: 0.20)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // Decorative soft ember glow
            Circle()
                .fill(Color.orange.opacity(0.24))
                .frame(width: 180, height: 180)
                .blur(radius: 36)
                .offset(x: isPad ? 320 : 190, y: -30)

            HStack(alignment: .center, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "flame.fill")
                            .font(.subheadline.bold())
                            .foregroundStyle(Color(red: 1.0, green: 0.78, blue: 0.28))
                        Text("极影实时热度榜")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white.opacity(0.88))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(.white.opacity(0.14), in: Capsule())
                    }

                    Text("\(selectedCategory.title) · \(selectedBoard.title)")
                        .font(isPad ? .title.bold() : .title2.bold())
                        .foregroundStyle(.white)

                    Text(selectedCategory.subtitle)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.80))
                        .lineLimit(2)
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 4) {
                    Text("TOP \(max(entries.count, 30))")
                        .font(.system(size: 13, weight: .heavy).monospacedDigit())
                        .foregroundStyle(Color(red: 1.0, green: 0.84, blue: 0.36))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.black.opacity(0.32), in: Capsule())
                    if let first = entries.first {
                        Text("榜首热度 \(first.heatLabel)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
            }
            .padding(isPad ? 22 : 16)
        }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 0.6)
        )
        .padding(.horizontal, horizontalPadding)
    }

    // MARK: - Category & Board Switchers

    private var categoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 9) {
                ForEach(RankingCategory.allCases) { cat in
                    let active = selectedCategory == cat
                    Button {
                        guard selectedCategory != cat else { return }
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.easeInOut(duration: 0.2)) {
                            selectedCategory = cat
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: cat.systemImage)
                                .font(.caption.weight(.semibold))
                            Text(cat.title)
                                .font(.subheadline.weight(active ? .bold : .medium))
                        }
                        .foregroundStyle(active ? .white : .primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(
                            active
                                ? AnyShapeStyle(LinearGradient(
                                    colors: [Color(red: 1.0, green: 0.34, blue: 0.16), Color(red: 0.98, green: 0.56, blue: 0.14)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                ))
                                : AnyShapeStyle(Color.secondary.opacity(0.12)),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("ranking_cat_\(cat.rawValue)")
                }
            }
            .padding(.horizontal, horizontalPadding)
        }
    }

    private var boardTypeBar: some View {
        HStack(spacing: 8) {
            ForEach(RankingBoardType.allCases) { board in
                let active = selectedBoard == board
                Button {
                    guard selectedBoard != board else { return }
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.easeInOut(duration: 0.18)) {
                        selectedBoard = board
                    }
                } label: {
                    VStack(spacing: 2) {
                        Text(board.title)
                            .font(.subheadline.weight(active ? .bold : .medium))
                            .foregroundStyle(active ? Color(red: 1.0, green: 0.45, blue: 0.16) : .secondary)
                        Capsule()
                            .fill(active ? Color(red: 1.0, green: 0.45, blue: 0.16) : .clear)
                            .frame(width: 24, height: 3)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(
                        active ? Color(red: 1.0, green: 0.45, blue: 0.16).opacity(0.10) : Color.secondary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("ranking_board_\(board.rawValue)")
            }
        }
        .padding(.horizontal, horizontalPadding)
    }

    // MARK: - Top 3 Spotlight Cards

    @ViewBuilder
    private func topThreeSection(_ top3: [RankedMediaEntry]) -> some View {
        if isPad {
            let cols = [
                GridItem(.flexible(), spacing: 14),
                GridItem(.flexible(), spacing: 14),
                GridItem(.flexible(), spacing: 14)
            ]
            LazyVGrid(columns: cols, spacing: 14) {
                ForEach(top3) { entry in
                    NavigationLink(value: AppRoute.item(entry.item.id)) {
                        iPadPodiumCard(entry)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("ranking_item_\(entry.item.id)")
                }
            }
            .padding(.horizontal, horizontalPadding)
        } else {
            LazyVStack(spacing: 12) {
                ForEach(top3) { entry in
                    NavigationLink(value: AppRoute.item(entry.item.id)) {
                        iPhoneTopSpotlightCard(entry)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("ranking_item_\(entry.item.id)")
                }
            }
            .padding(.horizontal, horizontalPadding)
        }
    }

    private func iPhoneTopSpotlightCard(_ entry: RankedMediaEntry) -> some View {
        HStack(alignment: .top, spacing: 13) {
            ZStack(alignment: .topLeading) {
                CachedEmbyImage(
                    url: EmbyClient.imageURL(
                        baseURL: baseURL,
                        itemId: entry.item.id,
                        type: "Primary",
                        tag: entry.item.imageTags?["Primary"],
                        maxWidth: 360
                    )
                )
                .frame(width: 96, height: 142)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                RankMedalBadge(rank: entry.rank, size: .large)
                    .offset(x: -4, y: -4)

                if let quality = entry.item.posterQualityBadge {
                    Text(quality)
                        .font(.system(size: 9, weight: .heavy))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(quality == "杜比" ? Color.orange : AppTheme.accent, in: Capsule())
                        .padding(6)
                        .frame(maxWidth: 96, maxHeight: 142, alignment: .bottomLeading)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 6) {
                    Text(entry.item.name)
                        .font(.headline.bold())
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if let badge = entry.trendBadge {
                        TrendBadgePill(badge)
                    }
                }

                HStack(spacing: 8) {
                    if let rating = entry.item.communityRating, rating > 0, rating < 9.95 {
                        HStack(spacing: 2) {
                            Image(systemName: "star.fill")
                                .font(.caption2)
                                .foregroundStyle(AppTheme.ratingGold)
                            Text(String(format: "%.1f", rating))
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(AppTheme.ratingGold)
                        }
                    }
                    if let year = entry.item.productionYear {
                        Text(String(year))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let genres = entry.item.genres, !genres.isEmpty {
                        Text(genres.prefix(2).joined(separator: " / "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                if let overview = entry.item.overview, !overview.isEmpty {
                    Text(overview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 2)

                HStack(alignment: .center) {
                    Text(entry.reasonTag)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 6)

                    HeatScorePill(score: entry.heatScore, prominent: true)
                }
            }
            .frame(minHeight: 142)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.secondary.opacity(0.09))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(rankAccentColor(entry.rank).opacity(0.35), lineWidth: 1)
                )
        )
    }

    private func iPadPodiumCard(_ entry: RankedMediaEntry) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .topLeading) {
                CachedEmbyImage(
                    url: EmbyClient.imageURL(
                        baseURL: baseURL,
                        itemId: entry.item.id,
                        type: "Backdrop",
                        tag: entry.item.backdropImageTags?.first ?? entry.item.imageTags?["Primary"],
                        maxWidth: 720
                    )
                )
                .frame(height: 158)
                .frame(maxWidth: .infinity)
                .clipped()

                LinearGradient(
                    colors: [.clear, .black.opacity(0.20), .black.opacity(0.84)],
                    startPoint: .top,
                    endPoint: .bottom
                )

                VStack {
                    HStack {
                        RankMedalBadge(rank: entry.rank, size: .large)
                        Spacer()
                        HeatScorePill(score: entry.heatScore, prominent: true)
                    }
                    Spacer()
                    HStack(alignment: .bottom) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(entry.item.name)
                                    .font(.headline.bold())
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                if let badge = entry.trendBadge {
                                    TrendBadgePill(badge)
                                }
                            }
                            Text(entry.reasonTag)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.82))
                                .lineLimit(1)
                        }
                        Spacer()
                        if let rating = entry.item.communityRating, rating > 0, rating < 9.95 {
                            Text("★ \(String(format: "%.1f", rating))")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(AppTheme.ratingGold)
                        }
                    }
                }
                .padding(11)
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(rankAccentColor(entry.rank).opacity(0.45), lineWidth: 1.1)
            )
        }
    }

    // MARK: - #4 - #30 Ranked Row

    private func rankedRowLink(_ entry: RankedMediaEntry) -> some View {
        NavigationLink(value: AppRoute.item(entry.item.id)) {
            HStack(spacing: 12) {
                Text("\(entry.rank)")
                    .font(.system(size: 17, weight: .heavy, design: .rounded).monospacedDigit())
                    .foregroundStyle(entry.rank <= 10 ? Color(red: 1.0, green: 0.56, blue: 0.22) : .secondary)
                    .frame(width: 28, alignment: .center)

                ZStack(alignment: .topLeading) {
                    CachedEmbyImage(
                        url: EmbyClient.imageURL(
                            baseURL: baseURL,
                            itemId: entry.item.id,
                            type: "Primary",
                            tag: entry.item.imageTags?["Primary"],
                            maxWidth: 260
                        )
                    )
                    .frame(width: 60, height: 88)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

                    if let quality = entry.item.posterQualityBadge {
                        Text(quality)
                            .font(.system(size: 8.5, weight: .heavy))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1.5)
                            .background(quality == "杜比" ? Color.orange : AppTheme.accent, in: Capsule())
                            .padding(4)
                    }
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 5) {
                        Text(entry.item.name)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let badge = entry.trendBadge {
                            TrendBadgePill(badge)
                        }
                    }

                    HStack(spacing: 6) {
                        if let rating = entry.item.communityRating, rating > 0, rating < 9.95 {
                            Text("★ \(String(format: "%.1f", rating))")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(AppTheme.ratingGold)
                        }
                        if let year = entry.item.productionYear {
                            Text(String(year))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let genres = entry.item.genres, !genres.isEmpty {
                            Text(genres.prefix(2).joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    Text(entry.reasonTag)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                VStack(alignment: .trailing, spacing: 4) {
                    HeatScorePill(score: entry.heatScore, prominent: false)
                    Text("热度")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("ranking_item_\(entry.item.id)")
    }

    private var loadingSkeleton: some View {
        VStack(spacing: 12) {
            ForEach(0..<6, id: \.self) { idx in
                ShimmerPlaceholder(cornerRadius: 14)
                    .frame(height: idx < 3 ? 148 : 96)
            }
        }
        .padding(.horizontal, horizontalPadding)
    }

    private func rankAccentColor(_ rank: Int) -> Color {
        switch rank {
        case 1: return Color(red: 1.0, green: 0.78, blue: 0.22)
        case 2: return Color(red: 0.78, green: 0.84, blue: 0.92)
        case 3: return Color(red: 0.88, green: 0.56, blue: 0.32)
        default: return Color.secondary
        }
    }

    // MARK: - Data Loading (SWR + Live EmbyClient + Demo Fixtures)

    private func loadBoard(forceRefresh: Bool) async {
        if appState.isDemoMode {
            entries = DemoFixtures.rankingEntries(for: selectedCategory, board: selectedBoard)
            errorText = nil
            isLoading = false
            return
        }

        guard let server = appState.activeServer, let token = appState.activeToken else { return }
        let snapKey = "ranking_\(server.id.uuidString)_r\(server.activeRouteIndex)_\(selectedCategory.rawValue)_\(selectedBoard.rawValue)"

        if !forceRefresh, let cached = await appState.snapshots.read([RankedMediaEntry].self, key: snapKey), !cached.isEmpty {
            entries = cached
        }

        isLoading = true
        errorText = nil
        defer { isLoading = false }

        do {
            let fresh = try await appState.client.fetchRankingBoard(
                profile: server,
                token: token,
                views: appState.views,
                category: selectedCategory,
                board: selectedBoard,
                limit: 30,
                forceRefresh: forceRefresh
            )
            entries = fresh
            if !fresh.isEmpty {
                await appState.snapshots.write(fresh, key: snapKey)
            }
        } catch EmbyError.unauthorized {
            appState.handleUnauthorized()
        } catch {
            if entries.isEmpty {
                errorText = error.localizedDescription
            }
        }
    }
}

// MARK: - Compact Home Preview Shelf (Embedded on HomeView)

/// Sleek horizontal "热门排行榜" preview shelf displayed right on `HomeView`,
/// allowing instant switching among 总榜 / 电影 / 电视剧 / 综艺 / 动漫 and 1-tap jump to the full RankingsView.
public struct HomeRankingsPreviewShelf: View {
    @EnvironmentObject private var appState: AppState
    let horizontalPadding: CGFloat
    let cardWidth: CGFloat
    let refreshNonce: Int

    @State private var selectedCategory: RankingCategory = .all
    @State private var entries: [RankedMediaEntry] = []
    @State private var isLoading: Bool = false

    public init(horizontalPadding: CGFloat, cardWidth: CGFloat, refreshNonce: Int) {
        self.horizontalPadding = horizontalPadding
        self.cardWidth = cardWidth
        self.refreshNonce = refreshNonce
    }

    private var baseURL: String { appState.activeServer?.activeBaseURL ?? "" }
    private let previewCategories: [RankingCategory] = [.all, .movies, .series, .variety, .anime]

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "flame.fill")
                        .foregroundStyle(Color(red: 1.0, green: 0.42, blue: 0.16))
                    Text("热门排行榜")
                        .font(.title3.bold())
                }

                Spacer()

                NavigationLink(value: AppRoute.rankings(selectedCategory)) {
                    HStack(spacing: 3) {
                        Text("完整榜单")
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                    }
                    .font(.subheadline)
                    .foregroundStyle(Color(red: 1.0, green: 0.48, blue: 0.20))
                }
                .accessibilityIdentifier("home_rankings_see_all")
            }
            .padding(.horizontal, horizontalPadding)

            // Quick Category Chips
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(previewCategories) { cat in
                        let active = selectedCategory == cat
                        Button {
                            guard selectedCategory != cat else { return }
                            withAnimation(.easeInOut(duration: 0.18)) {
                                selectedCategory = cat
                            }
                        } label: {
                            Text(cat.title)
                                .font(.caption.weight(active ? .bold : .medium))
                                .foregroundStyle(active ? .white : .secondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5.5)
                                .background(
                                    active ? Color(red: 1.0, green: 0.40, blue: 0.16) : Color.secondary.opacity(0.12),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, horizontalPadding)
            }

            // Horizontal Ranked Poster Cards
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 13) {
                    if entries.isEmpty && isLoading {
                        ForEach(0..<6, id: \.self) { _ in
                            VStack(alignment: .leading, spacing: 6) {
                                ShimmerPlaceholder(cornerRadius: AppTheme.cardRadius)
                                    .frame(width: cardWidth, height: cardWidth / AppTheme.posterAspect)
                                ShimmerPlaceholder(cornerRadius: 4)
                                    .frame(width: cardWidth * 0.72, height: 12)
                            }
                        }
                    } else {
                        ForEach(entries.prefix(10)) { entry in
                            NavigationLink(value: AppRoute.item(entry.item.id)) {
                                RankedPosterCard(entry: entry, baseURL: baseURL, width: cardWidth)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, horizontalPadding)
            }
        }
        .task(id: "\(selectedCategory.rawValue)-\(refreshNonce)-\(appState.activeServer?.id.uuidString ?? "")-\(appState.activeServer?.activeRouteIndex ?? 0)-\(appState.views.count)") {
            await loadPreview()
        }
    }

    private func loadPreview() async {
        if appState.isDemoMode {
            entries = DemoFixtures.rankingEntries(for: selectedCategory, board: .hot)
            return
        }
        guard let server = appState.activeServer, let token = appState.activeToken else { return }
        let snapKey = "ranking_preview_\(server.id.uuidString)_r\(server.activeRouteIndex)_\(selectedCategory.rawValue)"
        if entries.isEmpty, let cached = await appState.snapshots.read([RankedMediaEntry].self, key: snapKey) {
            entries = cached
        }
        isLoading = entries.isEmpty
        defer { isLoading = false }
        if let fresh = try? await appState.client.fetchRankingBoard(
            profile: server,
            token: token,
            views: appState.views,
            category: selectedCategory,
            board: .hot,
            limit: 12
        ), !fresh.isEmpty {
            entries = fresh
            await appState.snapshots.write(fresh, key: snapKey)
        }
    }
}

// MARK: - Reusable Ranking Badges & Poster Card

private struct RankedPosterCard: View {
    let entry: RankedMediaEntry
    let baseURL: String
    let width: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack {
                CachedEmbyImage(
                    url: EmbyClient.imageURL(
                        baseURL: baseURL,
                        itemId: entry.item.id,
                        type: "Primary",
                        tag: entry.item.imageTags?["Primary"],
                        maxWidth: 420
                    )
                )
                .aspectRatio(AppTheme.posterAspect, contentMode: .fit)

                LinearGradient(
                    colors: [.clear, .clear, .black.opacity(0.68)],
                    startPoint: .top,
                    endPoint: .bottom
                )

                VStack {
                    HStack {
                        RankMedalBadge(rank: entry.rank, size: .compact)
                        Spacer()
                        if let badge = entry.trendBadge {
                            TrendBadgePill(badge)
                        }
                    }
                    .padding(7)

                    Spacer()

                    HStack(spacing: 3) {
                        Image(systemName: "flame.fill")
                            .font(.system(size: 9.5))
                            .foregroundStyle(Color(red: 1.0, green: 0.52, blue: 0.20))
                        Text(entry.heatLabel)
                            .font(.system(size: 11, weight: .bold).monospacedDigit())
                            .foregroundStyle(.white)
                        Spacer()
                        if let rating = entry.item.communityRating, rating > 0, rating < 9.95 {
                            Text(String(format: "%.1f", rating))
                                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                .foregroundStyle(AppTheme.ratingGold)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 7)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.18), radius: 7, x: 0, y: 4)

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.item.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .foregroundStyle(.primary)

                Text(entry.reasonTag)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(width: width)
    }
}

private struct RankMedalBadge: View {
    enum Size { case compact, large }
    let rank: Int
    let size: Size

    private var gradientColors: [Color] {
        switch rank {
        case 1: return [Color(red: 1.0, green: 0.84, blue: 0.24), Color(red: 0.88, green: 0.56, blue: 0.08)]
        case 2: return [Color(red: 0.86, green: 0.90, blue: 0.96), Color(red: 0.56, green: 0.62, blue: 0.72)]
        case 3: return [Color(red: 0.92, green: 0.62, blue: 0.36), Color(red: 0.66, green: 0.36, blue: 0.16)]
        default: return [Color.black.opacity(0.75), Color.black.opacity(0.55)]
        }
    }

    var body: some View {
        HStack(spacing: 2) {
            if rank <= 3 && size == .large {
                Image(systemName: "crown.fill")
                    .font(.system(size: 9))
            }
            Text("TOP \(rank)")
                .font(.system(size: size == .large ? 11 : 10, weight: .heavy, design: .rounded).monospacedDigit())
        }
        .foregroundStyle(rank <= 3 ? Color.black.opacity(0.88) : .white)
        .padding(.horizontal, size == .large ? 8 : 6.5)
        .padding(.vertical, size == .large ? 4 : 3)
        .background(
            LinearGradient(colors: gradientColors, startPoint: .topLeading, endPoint: .bottomTrailing),
            in: Capsule()
        )
        .shadow(color: .black.opacity(0.28), radius: 3, y: 1.5)
    }
}

private struct TrendBadgePill: View {
    let text: String
    init(_ text: String) { self.text = text }

    private var fillColor: Color {
        switch text {
        case "爆": return Color(red: 0.94, green: 0.18, blue: 0.18)
        case "热", "飙升": return Color(red: 1.0, green: 0.44, blue: 0.12)
        case "高分": return Color(red: 0.92, green: 0.68, blue: 0.12)
        case "新": return Color(red: 0.14, green: 0.72, blue: 0.46)
        default: return AppTheme.accent
        }
    }

    var body: some View {
        Text(text)
            .font(.system(size: 9.5, weight: .heavy))
            .foregroundStyle(.white)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 2)
            .background(fillColor, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

private struct HeatScorePill: View {
    let score: Int
    let prominent: Bool

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "flame.fill")
                .font(.system(size: prominent ? 11 : 10))
                .foregroundStyle(Color(red: 1.0, green: 0.42, blue: 0.14))
            Text("\(score)")
                .font(.system(size: prominent ? 13 : 12, weight: .bold).monospacedDigit())
                .foregroundStyle(prominent ? Color(red: 1.0, green: 0.48, blue: 0.18) : .primary)
        }
        .padding(.horizontal, prominent ? 9 : 7)
        .padding(.vertical, prominent ? 4 : 3)
        .background(
            Color(red: 1.0, green: 0.42, blue: 0.14).opacity(prominent ? 0.16 : 0.10),
            in: Capsule()
        )
    }
}
