import SwiftUI
import UIKit
import EmbyCore

public struct ItemDetailView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.horizontalSizeClass) private var sizeClass

    let itemId: String

    @State private var item: MediaItem?
    @State private var seasons: [MediaItem] = []
    @State private var selectedSeasonId: String?
    @State private var episodes: [MediaItem] = []
    @State private var similarItems: [MediaItem] = []
    @State private var selectedSourceId: String?
    @State private var isFavorite: Bool = false
    @State private var isPlayed: Bool = false
    @State private var expandOverview: Bool = false
    @State private var episodeGridMode: Bool = true
    @State private var isLoading: Bool = true
    @State private var errorText: String?

    public init(itemId: String) {
        self.itemId = itemId
    }

    private var baseURL: String { appState.activeServer?.activeBaseURL ?? "" }
    private var horizontalPad: CGFloat { sizeClass == .regular ? 28 : 16 }

    public var body: some View {
        ScrollView {
            if let item {
                VStack(alignment: .leading, spacing: 22) {
                    if sizeClass == .regular {
                        iPadTheaterHeader(item)
                    } else {
                        iPhoneCompactHeader(item)
                    }
                    contentBody(item)
                }
                .padding(.bottom, 44)
            } else if isLoading {
                ProgressView("加载详情...")
                    .frame(maxWidth: .infinity)
                    .padding(.top, 120)
            } else if let errorText {
                EmbyEmptyStateView("加载失败", systemImage: "exclamationmark.triangle", description: errorText)
                    .padding(.top, 80)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: String.self) { id in
            ItemDetailView(itemId: id)
        }
        .task(id: itemId) {
            await loadDetail()
        }
    }

    // MARK: - iPad Wide Theater Two-Column Header

    private func iPadTheaterHeader(_ item: MediaItem) -> some View {
        let backdropId = item.backdropImageTags?.isEmpty == false ? item.id : (item.parentBackdropItemId ?? item.id)
        let backdropTag = item.backdropImageTags?.first ?? item.parentBackdropImageTags?.first

        return ZStack(alignment: .bottomLeading) {
            CachedEmbyImage(
                url: EmbyClient.imageURL(baseURL: baseURL, itemId: backdropId, type: "Backdrop", tag: backdropTag, maxWidth: 1400)
            )
            .frame(height: 410)
            .clipped()

            LinearGradient(
                colors: [.black.opacity(0.20), .black.opacity(0.62), Color(uiColor: .systemBackground)],
                startPoint: .top,
                endPoint: .bottom
            )

            HStack(alignment: .bottom, spacing: 24) {
                CachedEmbyImage(
                    url: EmbyClient.imageURL(
                        baseURL: baseURL,
                        itemId: item.id,
                        type: "Primary",
                        tag: item.imageTags?["Primary"],
                        maxWidth: 420
                    )
                )
                .frame(width: 176, height: 264)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .shadow(color: .black.opacity(0.45), radius: 14, y: 6)

                VStack(alignment: .leading, spacing: 12) {
                    Text(item.name)
                        .font(.largeTitle.bold())
                        .lineLimit(2)

                    if let orig = item.originalTitle, !orig.isEmpty, orig != item.name {
                        Text(orig)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    metadataBadgesRow(item)

                    if let overview = item.overview, !overview.isEmpty {
                        Text(overview)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(4)
                            .frame(maxWidth: 680, alignment: .leading)
                    }

                    actionButtonsRow(item, fullWidthPlay: false)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, horizontalPad)
            .padding(.bottom, 16)
        }
    }

    // MARK: - iPhone Compact Header

    private func iPhoneCompactHeader(_ item: MediaItem) -> some View {
        let backdropId = item.backdropImageTags?.isEmpty == false ? item.id : (item.parentBackdropItemId ?? item.id)
        let backdropTag = item.backdropImageTags?.first ?? item.parentBackdropImageTags?.first

        return ZStack(alignment: .bottomLeading) {
            CachedEmbyImage(
                url: EmbyClient.imageURL(baseURL: baseURL, itemId: backdropId, type: "Backdrop", tag: backdropTag, maxWidth: 1400)
            )
            .frame(height: 250)
            .clipped()

            LinearGradient(
                colors: [.clear, .black.opacity(0.35), Color(uiColor: .systemBackground)],
                startPoint: .top,
                endPoint: .bottom
            )

            VStack(alignment: .leading, spacing: 8) {
                Text(item.name)
                    .font(.title2.bold())
                metadataBadgesRow(item)
            }
            .padding(.horizontal, horizontalPad)
            .padding(.bottom, 12)
        }
    }

    private func metadataBadgesRow(_ item: MediaItem) -> some View {
        HStack(spacing: 8) {
            if let year = item.productionYear {
                MediaBadgePill(String(year), highlighted: true)
            }
            if let rating = item.communityRating, rating > 0 {
                MediaBadgePill("★ \(String(format: "%.1f", rating))")
            }
            if item.runtimeSeconds > 0 {
                MediaBadgePill(EmbyFormatter.clock(seconds: item.runtimeSeconds))
            }
            if let rating = item.officialRating, !rating.isEmpty {
                MediaBadgePill(rating)
            }
        }
    }

    private func actionButtonsRow(_ item: MediaItem, fullWidthPlay: Bool) -> some View {
        HStack(spacing: 12) {
            Button {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                triggerPrimaryPlay(item)
            } label: {
                Label(playButtonTitle(for: item), systemImage: "play.fill")
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: fullWidthPlay ? .infinity : 220)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .accessibilityIdentifier("detail_play_button")

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                Task { await toggleFavorite(item) }
            } label: {
                Image(systemName: isFavorite ? "heart.fill" : "heart")
                    .foregroundStyle(isFavorite ? .red : .primary)
                    .padding(12)
                    .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                Task { await togglePlayed(item) }
            } label: {
                Image(systemName: isPlayed ? "checkmark.circle.fill" : "checkmark.circle")
                    .foregroundStyle(isPlayed ? .green : .primary)
                    .padding(12)
                    .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)

            if item.isPlayable {
                offlineDownloadButton(for: item)
            }
        }
    }

    @ViewBuilder
    private func offlineDownloadButton(for item: MediaItem) -> some View {
        let dl = appState.downloads.record(for: item.id)
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            if let dl, dl.status == .downloading {
                appState.downloads.pauseDownload(itemId: item.id)
                appState.showToast("已暂停离线下载")
            } else if let dl, dl.status == .paused {
                appState.downloads.resumeDownload(itemId: item.id, token: appState.activeToken ?? "")
            } else if dl?.status.isTerminalSuccess == true {
                appState.showToast("已缓存到本地，点击播放即可离线观看")
            } else {
                Task { await enqueueOfflineDownload(for: item) }
            }
        } label: {
            Group {
                if let dl, dl.status.isTerminalSuccess {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(.green)
                } else if let dl, dl.status == .downloading {
                    Text("\(Int(dl.progressFraction * 100))%").font(.caption2.bold().monospacedDigit()).foregroundStyle(AppTheme.accent)
                } else {
                    Image(systemName: "arrow.down.circle").foregroundStyle(.primary)
                }
            }
            .padding(12)
            .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func contentBody(_ item: MediaItem) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            if sizeClass != .regular {
                actionButtonsRow(item, fullWidthPlay: true)
            }

            // Multi-version selector & media specs (4K / DV / HDR10 / Atmos / Bitrate)
            if let sources = item.mediaSources, !sources.isEmpty {
                let activeSource = sources.first(where: { $0.id == selectedSourceId }) ?? sources[0]
                VStack(alignment: .leading, spacing: 10) {
                    if sources.count > 1 {
                        Picker("视频版本", selection: Binding(
                            get: { activeSource.id },
                            set: { selectedSourceId = $0 }
                        )) {
                            ForEach(sources) { src in
                                Text(src.shortVersionLabel).tag(src.id)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(activeSource.specBadges, id: \.self) { badge in
                                MediaBadgePill(badge, highlighted: badge == "4K" || badge == "Dolby Vision")
                            }
                            if let container = activeSource.container?.uppercased() {
                                MediaBadgePill(container)
                            }
                            if let size = activeSource.size, size > 0 {
                                MediaBadgePill(EmbyFormatter.bytes(UInt64(size)))
                            }
                        }
                    }
                }
            }

            // Genres chips
            if let genres = item.genres, !genres.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(genres, id: \.self) { genre in
                            Text(genre)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color.secondary.opacity(0.10), in: Capsule())
                        }
                    }
                }
            }

            // Expandable overview on iPhone
            if sizeClass != .regular, let overview = item.overview, !overview.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(overview)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .lineLimit(expandOverview ? nil : 4)
                        .lineSpacing(4)

                    if overview.count > 110 {
                        Button(expandOverview ? "收起简介" : "展开全文") {
                            withAnimation(.easeInOut(duration: 0.2)) { expandOverview.toggle() }
                        }
                        .font(.caption.weight(.medium))
                    }
                }
            }

            // Seasons & Episodes (for Series: Chinese-friendly Number Grid + Detailed Card Switcher)
            if !seasons.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text(episodes.isEmpty ? "选集" : "选集（共 \(episodes.count) 集）")
                            .font(.title3.bold())
                        Spacer()
                        Picker("展示方式", selection: $episodeGridMode) {
                            Image(systemName: "square.grid.3x3").tag(true)
                            Image(systemName: "list.bullet.rectangle").tag(false)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 96)
                    }

                    if seasons.count > 1 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(seasons) { season in
                                    let isSelected = (selectedSeasonId ?? seasons.first?.id) == season.id
                                    Button {
                                        selectedSeasonId = season.id
                                        Task { await loadEpisodes(seriesId: item.id, seasonId: season.id) }
                                    } label: {
                                        Text(season.name)
                                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                            .foregroundStyle(isSelected ? .white : .primary)
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 7)
                                            .background(isSelected ? AppTheme.accent : Color.secondary.opacity(0.12), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }

                    if episodeGridMode {
                        let numCols = [GridItem(.adaptive(minimum: sizeClass == .regular ? 72 : 58), spacing: 10)]
                        LazyVGrid(columns: numCols, spacing: 10) {
                            ForEach(Array(episodes.enumerated()), id: \.element.id) { idx, ep in
                                let isWatched = ep.userData?.played == true
                                let pct = ep.userData?.playedPercentage ?? 0
                                Button {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    appState.activePlayback = PlaybackRequest(
                                        item: ep,
                                        queue: episodes,
                                        startIndex: idx
                                    )
                                } label: {
                                    ZStack(alignment: .bottom) {
                                        VStack(spacing: 2) {
                                            Text("\(ep.indexNumber ?? (idx + 1))")
                                                .font(.headline.monospacedDigit())
                                                .foregroundStyle(pct > 0 && !isWatched ? AppTheme.accent : .primary)
                                            if isWatched {
                                                Text("已看")
                                                    .font(.system(size: 9, weight: .medium))
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 48)

                                        if pct > 0 && !isWatched {
                                            GeometryReader { g in
                                                ZStack(alignment: .leading) {
                                                    Rectangle().fill(Color.primary.opacity(0.08))
                                                    Rectangle()
                                                        .fill(AppTheme.accent)
                                                        .frame(width: g.size.width * min(1, max(0, pct / 100.0)))
                                                }
                                            }
                                            .frame(height: 3)
                                        }
                                    }
                                    .background(
                                        (pct > 0 && !isWatched ? AppTheme.accent.opacity(0.14) : Color.secondary.opacity(0.11)),
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    )
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } else {
                        let gridCols = [GridItem(.adaptive(minimum: sizeClass == .regular ? 320 : 280), spacing: 14)]
                        LazyVGrid(columns: gridCols, spacing: 12) {
                            ForEach(Array(episodes.enumerated()), id: \.element.id) { idx, ep in
                                Button {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    appState.activePlayback = PlaybackRequest(
                                        item: ep,
                                        queue: episodes,
                                        startIndex: idx
                                    )
                                } label: {
                                    HStack(spacing: 12) {
                                        ZStack(alignment: .bottom) {
                                            CachedEmbyImage(
                                                url: EmbyClient.imageURL(
                                                    baseURL: baseURL,
                                                    itemId: ep.id,
                                                    type: "Primary",
                                                    tag: ep.imageTags?["Primary"],
                                                    maxWidth: 420
                                                )
                                            )
                                            .frame(width: 128, height: 72)

                                            if let pct = ep.userData?.playedPercentage, pct > 0 {
                                                GeometryReader { g in
                                                    ZStack(alignment: .leading) {
                                                        Rectangle().fill(.black.opacity(0.35))
                                                        Rectangle()
                                                            .fill(AppTheme.accent)
                                                            .frame(width: g.size.width * min(1, max(0, pct / 100.0)))
                                                    }
                                                }
                                                .frame(height: 3)
                                            }
                                        }
                                        .frame(width: 128, height: 72)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                                        VStack(alignment: .leading, spacing: 4) {
                                            Text("第 \(ep.indexNumber ?? (idx + 1)) 集 · \(ep.name)")
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)

                                            if let overview = ep.overview, !overview.isEmpty {
                                                Text(overview)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(2)
                                            }

                                            HStack(spacing: 6) {
                                                if ep.runtimeSeconds > 0 {
                                                    Text(EmbyFormatter.clock(seconds: ep.runtimeSeconds))
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                }
                                                if ep.userData?.played == true {
                                                    Text("已看完")
                                                        .font(.caption2)
                                                        .foregroundStyle(.green)
                                                } else if let pct = ep.userData?.playedPercentage, pct > 0 {
                                                    Text("已看 \(Int(pct))%")
                                                        .font(.caption2)
                                                        .foregroundStyle(AppTheme.accent)
                                                }
                                            }
                                        }
                                        Spacer()
                                    }
                                    .padding(8)
                                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

            // Cast & Crew (tappable -> PersonWorksView)
            if let people = item.people, !people.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("主演与主创").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 14) {
                            ForEach(people.prefix(18)) { person in
                                NavigationLink(destination: PersonWorksView(person: person)) {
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
                                        .frame(width: 74, height: 74)
                                        .clipShape(Circle())

                                        Text(person.name)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        if let role = person.role, !role.isEmpty {
                                            Text(role)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    .frame(width: 82)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

            // Similar titles
            if !similarItems.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("猜你喜欢").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 14) {
                            ForEach(similarItems) { sim in
                                NavigationLink(value: sim.id) {
                                    PosterCard(item: sim, baseURL: baseURL, width: sizeClass == .regular ? 148 : 120)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, horizontalPad)
    }

    private func playButtonTitle(for item: MediaItem) -> String {
        if item.type == "Series" {
            if let resumeEp = episodes.first(where: { ($0.userData?.playbackPositionTicks ?? 0) > 0 }) {
                return "继续播放 \(resumeEp.episodeCode ?? "")"
            }
            if let firstUnplayed = episodes.first(where: { $0.userData?.played != true }) {
                return "播放 \(firstUnplayed.episodeCode ?? "第 1 集")"
            }
            return "开始播放"
        }
        if let ticks = item.userData?.playbackPositionTicks, ticks > 10_000_000 * 15 {
            return "继续播放（\(EmbyFormatter.clock(ticks: ticks))）"
        }
        return "立即播放"
    }

    private func triggerPrimaryPlay(_ item: MediaItem) {
        if item.type == "Series" {
            guard !episodes.isEmpty else { return }
            let targetIdx = episodes.firstIndex(where: { ($0.userData?.playbackPositionTicks ?? 0) > 0 })
                ?? episodes.firstIndex(where: { $0.userData?.played != true })
                ?? 0
            appState.activePlayback = PlaybackRequest(item: episodes[targetIdx], queue: episodes, startIndex: targetIdx)
        } else {
            appState.activePlayback = PlaybackRequest(item: item, preferredMediaSourceId: selectedSourceId)
        }
    }

    private func loadDetail() async {
        if appState.isDemoMode {
            item = DemoFixtures.heroItems.first
            selectedSourceId = item?.mediaSources?.first?.id
            isFavorite = true
            similarItems = DemoFixtures.latestItems
            isLoading = false
            return
        }
        guard let server = appState.activeServer, let token = appState.activeToken else { return }
        isLoading = true
        errorText = nil
        defer { isLoading = false }

        do {
            let detail = try await appState.client.fetchItemDetail(profile: server, token: token, itemId: itemId)
            item = detail
            selectedSourceId = detail.mediaSources?.first?.id
            isFavorite = detail.userData?.isFavorite ?? false
            isPlayed = detail.userData?.played ?? false
            if let people = detail.people, !people.isEmpty {
                await appState.personIndex.ingest(people: people)
            }

            if detail.type == "Series" {
                seasons = try await appState.client.fetchSeasons(profile: server, token: token, seriesId: detail.id)
                if let firstSeason = seasons.first {
                    selectedSeasonId = firstSeason.id
                    await loadEpisodes(seriesId: detail.id, seasonId: firstSeason.id)
                }
            }
            similarItems = (try? await appState.client.fetchSimilar(profile: server, token: token, itemId: detail.id)) ?? []
        } catch EmbyError.unauthorized {
            appState.handleUnauthorized()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func loadEpisodes(seriesId: String, seasonId: String) async {
        guard let server = appState.activeServer, let token = appState.activeToken else { return }
        if let eps = try? await appState.client.fetchEpisodes(profile: server, token: token, seriesId: seriesId, seasonId: seasonId) {
            episodes = eps
        }
    }

    private func toggleFavorite(_ item: MediaItem) async {
        guard let server = appState.activeServer, let token = appState.activeToken else { return }
        let next = !isFavorite
        do {
            try await appState.client.setFavorite(profile: server, token: token, itemId: item.id, favorite: next)
            isFavorite = next
            appState.showToast(next ? "已加入收藏" : "已取消收藏")
        } catch {
            appState.showToast(error.localizedDescription)
        }
    }

    private func togglePlayed(_ item: MediaItem) async {
        guard let server = appState.activeServer, let token = appState.activeToken else { return }
        let next = !isPlayed
        do {
            try await appState.client.setPlayed(profile: server, token: token, itemId: item.id, played: next)
            isPlayed = next
            appState.showToast(next ? "已标记为已看" : "已标记为未看")
        } catch {
            appState.showToast(error.localizedDescription)
        }
    }

    private func enqueueOfflineDownload(for item: MediaItem) async {
        guard let server = appState.activeServer, let token = appState.activeToken else { return }
        do {
            let info = try await appState.client.fetchPlaybackInfo(profile: server, token: token, itemId: item.id)
            guard let source = info.mediaSources.first(where: { $0.id == selectedSourceId }) ?? info.mediaSources.first,
                  let url = EmbyClient.directStreamURL(baseURL: server.activeBaseURL, itemId: item.id, mediaSource: source) else {
                appState.showToast("未找到可下载的媒体流")
                return
            }
            appState.downloads.startDownload(
                item: item,
                source: source,
                streamURL: url,
                serverBaseURL: server.activeBaseURL,
                token: token
            )
            appState.showToast("已开始离线缓存（可在「离线缓存」管理）")
        } catch {
            appState.showToast("获取下载链接失败：\(error.localizedDescription)")
        }
    }
}
