import SwiftUI
import EmbyCore

/// Manual `/api/v2` danmaku search & episode picker inside the player.
/// Selecting an episode persists the season-level match + episode offset so all subsequent
/// episodes of the same season auto-load danmaku accurately without re-searching.
public struct DanmakuMatchSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let item: MediaItem
    let onMatched: (_ anime: DanmakuAnimeSearchResult, _ episodeIndex: Int, _ episode: DanmakuEpisodeOption) -> Void

    @State private var keyword: String
    @State private var animes: [DanmakuAnimeSearchResult] = []
    @State private var selectedAnime: DanmakuAnimeSearchResult?
    @State private var episodes: [DanmakuEpisodeOption] = []
    @State private var isLoading: Bool = false
    @State private var errorText: String?

    public init(
        item: MediaItem,
        onMatched: @escaping (_ anime: DanmakuAnimeSearchResult, _ episodeIndex: Int, _ episode: DanmakuEpisodeOption) -> Void
    ) {
        self.item = item
        self.onMatched = onMatched
        _keyword = State(initialValue: item.seriesName ?? item.name)
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                HStack {
                    TextField("输入番剧或电影名搜索弹幕库", text: $keyword)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await search() } }
                    Button("搜索") { Task { await search() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(isLoading || keyword.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(.horizontal)

                if let errorText {
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.horizontal)
                }

                if isLoading {
                    ProgressView("正在查询弹幕库...")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let anime = selectedAnime {
                    List {
                        Section {
                            Button {
                                selectedAnime = nil
                                episodes = []
                            } label: {
                                Label("返回重选作品（当前：\(anime.animeTitle)）", systemImage: "chevron.backward")
                            }
                        }

                        Section("选择对应集数（将自动记住本季集号偏移）") {
                            ForEach(Array(episodes.enumerated()), id: \.element.id) { idx, ep in
                                Button {
                                    onMatched(anime, idx, ep)
                                    dismiss()
                                } label: {
                                    HStack {
                                        Text("#\(idx + 1)")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                        Text(ep.episodeTitle)
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        Image(systemName: "checkmark.circle")
                                            .foregroundStyle(AppTheme.accent)
                                    }
                                }
                            }
                        }
                    }
                } else {
                    List(animes) { anime in
                        Button {
                            Task { await loadEpisodes(for: anime) }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(anime.animeTitle).foregroundStyle(.primary)
                                if let desc = anime.typeDescription, !desc.isEmpty {
                                    Text(desc).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .overlay {
                        if animes.isEmpty {
                            ContentUnavailableView("输入关键词搜索弹幕", systemImage: "text.bubble")
                        }
                    }
                }
            }
            .navigationTitle("手动匹配弹幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .task {
                if !keyword.isEmpty {
                    await search()
                }
            }
        }
    }

    private func search() async {
        let api = appState.danmakuAPIURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !api.isEmpty else {
            errorText = "请先在「设置 → 弹幕设置」填写 /api/v2 弹幕接口地址"
            return
        }
        isLoading = true
        errorText = nil
        selectedAnime = nil
        defer { isLoading = false }
        do {
            animes = try await appState.danmakuService.searchAnime(apiBase: api, keyword: keyword.trimmingCharacters(in: .whitespaces))
            if animes.isEmpty { errorText = "未搜到相关作品，请尝试更短的关键词" }
        } catch {
            errorText = "搜索失败：\(error.localizedDescription)"
        }
    }

    private func loadEpisodes(for anime: DanmakuAnimeSearchResult) async {
        let api = appState.danmakuAPIURL.trimmingCharacters(in: .whitespacesAndNewlines)
        isLoading = true
        errorText = nil
        defer { isLoading = false }
        do {
            episodes = try await appState.danmakuService.fetchEpisodes(apiBase: api, animeId: anime.animeId)
            selectedAnime = anime
        } catch {
            errorText = "获取集列表失败：\(error.localizedDescription)"
        }
    }
}
