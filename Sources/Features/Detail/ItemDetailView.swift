import SwiftUI
import EmbyCore

public struct ItemDetailView: View {
    @Environment(AppState.self) private var appState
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
    @State private var isLoading: Bool = true
    @State private var errorText: String?

    public init(itemId: String) {
        self.itemId = itemId
    }

    private var baseURL: String { appState.activeServer?.activeBaseURL ?? "" }

    public var body: some View {
        ScrollView {
            if let item {
                VStack(alignment: .leading, spacing: 22) {
                    backdropHeader(item)
                    contentBody(item)
                }
                .padding(.bottom, 40)
            } else if isLoading {
                ProgressView("加载详情...")
                    .frame(maxWidth: .infinity)
                    .padding(.top, 120)
            } else if let errorText {
                ContentUnavailableView("加载失败", systemImage: "exclamationmark.triangle", description: Text(errorText))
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

    private func backdropHeader(_ item: MediaItem) -> some View {
        let height: CGFloat = sizeClass == .regular ? 380 : 240
        let backdropId = item.backdropImageTags?.isEmpty == false ? item.id : (item.parentBackdropItemId ?? item.id)
        let backdropTag = item.backdropImageTags?.first ?? item.parentBackdropImageTags?.first

        return ZStack(alignment: .bottomLeading) {
            CachedEmbyImage(
                url: EmbyClient.imageURL(baseURL: baseURL, itemId: backdropId, type: "Backdrop", tag: backdropTag, maxWidth: 1400)
            )
            .frame(height: height)
            .clipped()

            LinearGradient(
                colors: [.clear, .black.opacity(0.35), Color(uiColor: .systemBackground)],
                startPoint: .top,
                endPoint: .bottom
            )

            VStack(alignment: .leading, spacing: 8) {
                Text(item.name)
                    .font(sizeClass == .regular ? .largeTitle.bold() : .title2.bold())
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
            .padding(.horizontal, sizeClass == .regular ? 28 : 16)
            .padding(.bottom, 12)
        }
    }

    @ViewBuilder
    private func contentBody(_ item: MediaItem) -> some View {
        let pad: CGFloat = sizeClass == .regular ? 28 : 16

        VStack(alignment: .leading, spacing: 20) {
            // Action bar
            HStack(spacing: 12) {
                Button {
                    triggerPrimaryPlay(item)
                } label: {
                    Label(playButtonTitle(for: item), systemImage: "play.fill")
                        .font(.headline)
                        .frame(maxWidth: sizeClass == .regular ? 240 : .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                Button {
                    Task { await toggleFavorite(item) }
                } label: {
                    Image(systemName: isFavorite ? "heart.fill" : "heart")
                        .foregroundStyle(isFavorite ? .red : .primary)
                        .padding(12)
                        .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)

                Button {
                    Task { await togglePlayed(item) }
                } label: {
                    Image(systemName: isPlayed ? "checkmark.circle.fill" : "checkmark.circle")
                        .foregroundStyle(isPlayed ? .green : .primary)
                        .padding(12)
                        .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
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

            // Overview
            if let overview = item.overview, !overview.isEmpty {
                Text(overview)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .lineSpacing(4)
            }

            // Seasons & Episodes (for Series)
            if !seasons.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("剧集列表").font(.title3.bold())
                        Spacer()
                        Picker("选择季", selection: Binding(
                            get: { selectedSeasonId ?? seasons.first?.id ?? "" },
                            set: { newId in
                                selectedSeasonId = newId
                                Task { await loadEpisodes(seriesId: item.id, seasonId: newId) }
                            }
                        )) {
                            ForEach(seasons) { season in
                                Text(season.name).tag(season.id)
                            }
                        }
                        .pickerStyle(.menu)
                    }

                    let gridCols = [GridItem(.adaptive(minimum: sizeClass == .regular ? 320 : 280), spacing: 14)]
                    LazyVGrid(columns: gridCols, spacing: 12) {
                        ForEach(Array(episodes.enumerated()), id: \.element.id) { idx, ep in
                            Button {
                                appState.activePlayback = PlaybackRequest(
                                    item: ep,
                                    queue: episodes,
                                    startIndex: idx
                                )
                            } label: {
                                HStack(spacing: 12) {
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
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("\(ep.episodeCode ?? "E\(idx + 1)") · \(ep.name)")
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
                                            if let pct = ep.userData?.playedPercentage, pct > 0, pct < 95 {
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

            // Cast & Crew
            if let people = item.people, !people.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("演职人员").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 14) {
                            ForEach(people.prefix(16)) { person in
                                VStack(spacing: 6) {
                                    CachedEmbyImage(
                                        url: EmbyClient.imageURL(
                                            baseURL: baseURL,
                                            itemId: person.id,
                                            type: "Primary",
                                            tag: person.primaryImageTag,
                                            maxWidth: 240
                                        )
                                    )
                                    .frame(width: 72, height: 72)
                                    .clipShape(Circle())

                                    Text(person.name)
                                        .font(.caption.weight(.medium))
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
                        }
                    }
                }
            }

            // Similar titles
            if !similarItems.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("类似推荐").font(.title3.bold())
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
        .padding(.horizontal, pad)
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
}
