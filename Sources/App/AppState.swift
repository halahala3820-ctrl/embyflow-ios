import Foundation
import Combine
import SwiftUI
import UIKit
import EmbyCore

public enum AppAppearanceMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case system = "跟随系统"
    case dark = "深色影院"
    case light = "清爽浅色"

    public var id: String { rawValue }

    public var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .dark: return .dark
        case .light: return .light
        }
    }
}

public struct PlaybackRequest: Identifiable, Hashable, Sendable {
    public let id = UUID()
    public let item: MediaItem
    public let preferredMediaSourceId: String?
    public let queue: [MediaItem]
    public let startIndex: Int

    public init(item: MediaItem, preferredMediaSourceId: String? = nil, queue: [MediaItem] = [], startIndex: Int = 0) {
        self.item = item
        self.preferredMediaSourceId = preferredMediaSourceId
        self.queue = queue.isEmpty ? [item] : queue
        self.startIndex = startIndex
    }
}

@MainActor
public final class AppState: ObservableObject {
    @Published public var servers: [ServerProfile] = []
    @Published public var activeServerId: UUID?
    @Published public var views: [MediaItem] = []

    @Published public var appearanceMode: AppAppearanceMode = .dark
    @Published public var preferredEngine: PlaybackEnginePreference = .auto
    @Published public var preferredRenderBackend: MPVRenderBackend = .metal
    @Published public var videoCacheLimitGB: Double = 2.0
    @Published public var preferLocalCacheProxy: Bool = true
    /// Multi-TCP concurrent sliding-window threads (0 = direct single stream, 4 / 10 / 14 = parallel 2MB TCP threads).
    @Published public var streamConcurrency: Int = 10
    @Published public var autoSkipIntro: Bool = false
    @Published public var autoLandscapeOnPlay: Bool = true
    @Published public var longPressSpeed: Float = 2.0
    @Published public var allowBackgroundAudio: Bool = false

    /// Resolves the build-time secret-injected danmaku API URL from `Info.plist`,
    /// falling back cleanly to the built-in zero-config source when none is injected.
    public static var defaultDanmakuAPIURL: String {
        if let injected = Bundle.main.object(forInfoDictionaryKey: "EmbyFlowDefaultDanmakuAPI") as? String {
            let trimmed = injected.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !trimmed.contains("$(") {
                return trimmed
            }
        }
        return DanmakuService.defaultPublicAPIBase
    }

    @Published public var danmakuAPIURL: String = AppState.defaultDanmakuAPIURL
    @Published public var danmakuStyle: DanmakuStyle = DanmakuStyle()
    @Published public var danmakuSeasonPicks: [String: DanmakuSeasonPick] = [:]
    private var danmakuMigrationVersion: Int = 3

    /// Subtitle styling preferences (MPVKit font scale & vertical bottom offset)
    @Published public var subtitleScale: Double = 1.0
    @Published public var subtitleBottomPos: Int = 96

    /// Per-series custom skip intro / skip outro durations (seconds), matching Chinese streaming apps.
    @Published public var seriesSkipConfigs: [String: SeriesSkipConfig] = [:]

    /// Preferred audio & subtitle languages carried over automatically across episodes.
    @Published public var preferredAudioLanguage: String?
    @Published public var preferredSubtitleLanguage: String?
    @Published public var subtitlesDisabled: Bool = false
    @Published public var searchHistory: [String] = []
    @Published public var watchHistory: [WatchHistoryEntry] = []
    @Published public var playbackRefreshNonce: Int = 0

    @Published public var activePlayback: PlaybackRequest?
    @Published public var showLoginSheet: Bool = false
    @Published public var toastMessage: String?

    /// Remote debugging server for Windows users without a MacBook.
    @Published public var lanDebugEnabled: Bool = false
    @Published public var lanDebugURL: String?

    public let client: EmbyClient
    public let snapshots: SnapshotStore
    public let danmakuService: DanmakuService
    public let streamProxy: LocalStreamProxy
    public let debugServer: LANDebugServer
    public let downloads: OfflineDownloadManager
    public let personIndex: LocalPersonIndex
    public let isDemoMode: Bool

    private let defaultsKey = "embyflow.config.v1"
    private var downloadsCancellable: AnyCancellable?

    public init() {
        let args = ProcessInfo.processInfo.arguments
        let demo = args.contains("--ui-testing-demo")
        self.isDemoMode = demo

        let deviceName = UIDevice.current.name
        self.client = EmbyClient(deviceName: deviceName, diagnostics: .shared)

        let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        self.snapshots = SnapshotStore(directory: cachesDir.appendingPathComponent("snapshots"))
        self.danmakuService = DanmakuService(cacheDirectory: cachesDir.appendingPathComponent("danmaku"))
        self.streamProxy = LocalStreamProxy(cacheDirectory: cachesDir.appendingPathComponent("video_chunks"))
        self.debugServer = LANDebugServer(diagnostics: .shared)
        self.downloads = OfflineDownloadManager()
        self.personIndex = LocalPersonIndex()
        self.downloadsCancellable = self.downloads.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }

        if demo {
            self.servers = [DemoFixtures.server]
            self.activeServerId = DemoFixtures.server.id
            self.views = DemoFixtures.views
            self.danmakuAPIURL = "https://danmu.example/api/v2"
            self.watchHistory = [
                WatchHistoryEntry(
                    itemId: "demo-movie-1",
                    seriesId: nil,
                    title: "星际穿越",
                    subtitle: "4K 杜比视界",
                    imageItemId: "demo-movie-1",
                    imageTag: nil,
                    positionSeconds: 3120,
                    durationSeconds: 10140
                ),
                WatchHistoryEntry(
                    itemId: "demo-ep-3",
                    seriesId: "demo-series-1",
                    title: "三体",
                    subtitle: "S01E03 · 红岸基地",
                    imageItemId: "demo-series-1",
                    imageTag: nil,
                    positionSeconds: 1240,
                    durationSeconds: 2700
                )
            ]
            if args.contains("--ui-testing-open-player"), let first = DemoFixtures.heroItems.first {
                self.activePlayback = PlaybackRequest(item: first)
            }
            return
        }

        loadPersistedState()
        Task {
            await streamProxy.start()
            await streamProxy.updateMaxCacheBytes(UInt64(videoCacheLimitGB * 1_073_741_824.0))
            await streamProxy.updatePrefetchAhead(streamConcurrency)
            if let server = activeServer, let token = activeToken {
                await client.warmUpPersonIndex(profile: server, token: token, personIndex: personIndex)
            }
        }
    }

    public var activeServer: ServerProfile? {
        if let activeServerId, let found = servers.first(where: { $0.id == activeServerId }) {
            return found
        }
        return servers.first
    }

    public var activeToken: String? {
        if isDemoMode { return "demo-token" }
        guard let id = activeServer?.id else { return nil }
        return KeychainTokenStore.shared.readToken(for: id)
    }

    public var isSignedIn: Bool {
        if isDemoMode { return true }
        guard let server = activeServer, server.isLoggedIn, let token = activeToken, !token.isEmpty else {
            return false
        }
        return true
    }

    public func saveLogin(profile: ServerProfile, token: String) {
        KeychainTokenStore.shared.saveToken(token, for: profile.id)
        if let idx = servers.firstIndex(where: { $0.id == profile.id }) {
            servers[idx] = profile
        } else {
            servers.append(profile)
        }
        activeServerId = profile.id
        showLoginSheet = false
        persistState()
        Task { await DiagnosticHub.shared.log(.info, category: "Auth", "已登录服务器 \(profile.name)（\(profile.activeBaseURL)）") }
    }

    public func switchServer(to id: UUID) {
        guard servers.contains(where: { $0.id == id }) else { return }
        activeServerId = id
        views = []
        persistState()
    }

    public func switchRoute(serverId: UUID, routeIndex: Int) {
        guard let idx = servers.firstIndex(where: { $0.id == serverId }),
              routeIndex >= 0, routeIndex < servers[idx].routes.count else { return }
        servers[idx].activeRouteIndex = routeIndex
        persistState()
        showToast("已切换线路：\(servers[idx].activeBaseURL)")
    }

    public func updateRoutes(serverId: UUID, routes: [String]) {
        guard let idx = servers.firstIndex(where: { $0.id == serverId }) else { return }
        let normalized = routes.map { URLNormalizer.normalizeBaseURL($0) }.filter { !$0.isEmpty }
        guard !normalized.isEmpty else { return }
        servers[idx].routes = normalized
        servers[idx].activeRouteIndex = min(servers[idx].activeRouteIndex, normalized.count - 1)
        persistState()
    }

    public func removeServer(id: UUID) {
        KeychainTokenStore.shared.deleteToken(for: id)
        servers.removeAll { $0.id == id }
        if activeServerId == id {
            activeServerId = servers.first?.id
        }
        persistState()
    }

    public func handleUnauthorized() {
        if let id = activeServer?.id {
            KeychainTokenStore.shared.deleteToken(for: id)
        }
        showToast("登录状态已过期，请重新登录")
        showLoginSheet = true
    }

    public func toggleLANDebug(_ enabled: Bool) {
        lanDebugEnabled = enabled
        Task {
            if enabled {
                let url = await debugServer.start()
                await MainActor.run {
                    self.lanDebugURL = url
                    if let url {
                        self.showToast("局域网调试台已开启：\(url)")
                    }
                }
            } else {
                await debugServer.stop()
                await MainActor.run {
                    self.lanDebugURL = nil
                }
            }
        }
    }

    public func showToast(_ text: String) {
        toastMessage = text
        Task {
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if self.toastMessage == text {
                self.toastMessage = nil
            }
        }
    }

    public func recordSearch(_ term: String) {
        searchHistory = SearchHistoryManager.record(term, into: searchHistory)
        persistState()
    }

    public func removeSearchHistory(_ term: String) {
        searchHistory = SearchHistoryManager.remove(term, from: searchHistory)
        persistState()
    }

    public func clearSearchHistory() {
        searchHistory = []
        persistState()
    }

    public func recordWatchHistory(item: MediaItem, positionSeconds: Double, durationSeconds: Double) {
        let entry = WatchHistoryEntry(
            itemId: item.id,
            seriesId: item.seriesId,
            title: item.displayTitle,
            subtitle: item.episodeSubtitle,
            imageItemId: item.seriesId ?? item.id,
            imageTag: item.seriesPrimaryImageTag ?? item.imageTags?["Primary"],
            positionSeconds: positionSeconds,
            durationSeconds: max(durationSeconds, item.runtimeSeconds),
            watchedAt: Date()
        )
        watchHistory = WatchHistoryManager.record(entry, into: watchHistory)
        persistState()
    }

    public func removeWatchHistory(id: String) {
        watchHistory = WatchHistoryManager.remove(id: id, from: watchHistory)
        persistState()
    }

    public func clearWatchHistory() {
        watchHistory = []
        persistState()
    }

    public func notifyPlaybackFinished() {
        playbackRefreshNonce += 1
    }

    public func saveDanmakuPick(_ pick: DanmakuSeasonPick, forSeasonKey key: String) {
        danmakuSeasonPicks[key] = pick
        persistState()
    }

    public func saveSeriesSkipConfig(_ config: SeriesSkipConfig, forSeriesKey key: String) {
        if config.isActive {
            seriesSkipConfigs[key] = config
        } else {
            seriesSkipConfigs.removeValue(forKey: key)
        }
        persistState()
    }

    public func persistState() {
        struct Persisted: Codable {
            let servers: [ServerProfile]
            let activeServerId: UUID?
            let preferredEngine: PlaybackEnginePreference
            let videoCacheLimitGB: Double
            let preferLocalCacheProxy: Bool
            let autoSkipIntro: Bool
            let danmakuAPIURL: String
            let danmakuStyle: DanmakuStyle
            let danmakuSeasonPicks: [String: DanmakuSeasonPick]
            let preferredAudioLanguage: String?
            let preferredSubtitleLanguage: String?
            let subtitlesDisabled: Bool?
            let searchHistory: [String]?
            let appearanceMode: AppAppearanceMode?
            let danmakuMigrationVersion: Int?
            let subtitleScale: Double?
            let subtitleBottomPos: Int?
            let seriesSkipConfigs: [String: SeriesSkipConfig]?
            let autoLandscapeOnPlay: Bool?
            let longPressSpeed: Float?
            let allowBackgroundAudio: Bool?
            let watchHistory: [WatchHistoryEntry]?
            let proxyMigrationVersion: Int?
            let streamConcurrency: Int?
            let preferredRenderBackend: MPVRenderBackend?
        }

        let model = Persisted(
            servers: servers,
            activeServerId: activeServerId,
            preferredEngine: preferredEngine,
            videoCacheLimitGB: videoCacheLimitGB,
            preferLocalCacheProxy: streamConcurrency > 0,
            autoSkipIntro: autoSkipIntro,
            danmakuAPIURL: danmakuAPIURL,
            danmakuStyle: danmakuStyle,
            danmakuSeasonPicks: danmakuSeasonPicks,
            preferredAudioLanguage: preferredAudioLanguage,
            preferredSubtitleLanguage: preferredSubtitleLanguage,
            subtitlesDisabled: subtitlesDisabled,
            searchHistory: searchHistory,
            appearanceMode: appearanceMode,
            danmakuMigrationVersion: 3,
            subtitleScale: subtitleScale,
            subtitleBottomPos: subtitleBottomPos,
            seriesSkipConfigs: seriesSkipConfigs,
            autoLandscapeOnPlay: autoLandscapeOnPlay,
            longPressSpeed: longPressSpeed,
            allowBackgroundAudio: allowBackgroundAudio,
            watchHistory: watchHistory,
            proxyMigrationVersion: 3,
            streamConcurrency: streamConcurrency,
            preferredRenderBackend: preferredRenderBackend
        )
        if let data = try? JSONEncoder().encode(model) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
        Task {
            await streamProxy.updateMaxCacheBytes(UInt64(videoCacheLimitGB * 1_073_741_824.0))
            await streamProxy.updatePrefetchAhead(streamConcurrency)
        }
    }

    private func loadPersistedState() {
        struct Persisted: Codable {
            let servers: [ServerProfile]
            let activeServerId: UUID?
            let preferredEngine: PlaybackEnginePreference
            let videoCacheLimitGB: Double
            let preferLocalCacheProxy: Bool
            let autoSkipIntro: Bool
            let danmakuAPIURL: String
            let danmakuStyle: DanmakuStyle
            let danmakuSeasonPicks: [String: DanmakuSeasonPick]
            let preferredAudioLanguage: String?
            let preferredSubtitleLanguage: String?
            let subtitlesDisabled: Bool?
            let searchHistory: [String]?
            let appearanceMode: AppAppearanceMode?
            let danmakuMigrationVersion: Int?
            let subtitleScale: Double?
            let subtitleBottomPos: Int?
            let seriesSkipConfigs: [String: SeriesSkipConfig]?
            let autoLandscapeOnPlay: Bool?
            let longPressSpeed: Float?
            let allowBackgroundAudio: Bool?
            let watchHistory: [WatchHistoryEntry]?
            let proxyMigrationVersion: Int?
            let streamConcurrency: Int?
            let preferredRenderBackend: MPVRenderBackend?
        }

        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let model = try? JSONDecoder().decode(Persisted.self, from: data) else {
            return
        }
        self.servers = model.servers
        self.activeServerId = model.activeServerId
        self.preferredEngine = model.preferredEngine
        self.preferredRenderBackend = model.preferredRenderBackend ?? .metal
        self.videoCacheLimitGB = model.videoCacheLimitGB
        let prevProxyMig = model.proxyMigrationVersion ?? 0
        if prevProxyMig < 3 {
            // Upgrade to 2MB Multi-TCP 10-thread sliding-window preload (6.85 MB/s benchmarked on v1-vod2.uhdnow.com!)
            self.streamConcurrency = 10
            self.preferLocalCacheProxy = true
        } else {
            self.streamConcurrency = model.streamConcurrency ?? (model.preferLocalCacheProxy ? 10 : 0)
            self.preferLocalCacheProxy = self.streamConcurrency > 0
        }
        self.autoSkipIntro = model.autoSkipIntro
        let prevMig = model.danmakuMigrationVersion ?? 0
        let savedDanmu = model.danmakuAPIURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if prevMig < 3 && (savedDanmu.isEmpty || savedDanmu == DanmakuService.builtinBilibiliSource || savedDanmu.contains("ddplay-api.7o7o.cc")) {
            self.danmakuAPIURL = AppState.defaultDanmakuAPIURL
        } else {
            self.danmakuAPIURL = model.danmakuAPIURL
        }
        self.danmakuMigrationVersion = 3
        self.danmakuStyle = model.danmakuStyle
        self.danmakuSeasonPicks = model.danmakuSeasonPicks
        self.preferredAudioLanguage = model.preferredAudioLanguage
        self.preferredSubtitleLanguage = model.preferredSubtitleLanguage
        self.subtitlesDisabled = model.subtitlesDisabled ?? false
        self.searchHistory = model.searchHistory ?? []
        self.appearanceMode = model.appearanceMode ?? .dark
        self.subtitleScale = model.subtitleScale ?? 1.0
        self.subtitleBottomPos = model.subtitleBottomPos ?? 96
        self.seriesSkipConfigs = model.seriesSkipConfigs ?? [:]
        self.autoLandscapeOnPlay = model.autoLandscapeOnPlay ?? true
        self.longPressSpeed = model.longPressSpeed ?? 2.0
        self.allowBackgroundAudio = model.allowBackgroundAudio ?? false
        self.watchHistory = model.watchHistory ?? []
    }
}
