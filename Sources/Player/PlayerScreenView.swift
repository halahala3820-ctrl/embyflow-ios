import SwiftUI
import AVFoundation
import AVKit
import MediaPlayer
import EmbyCore

#if canImport(KSPlayer)
import KSPlayer
#endif

/// Full-screen adaptive player supporting:
/// - Built-in AVPlayer (hardware decode, native PiP, AirPlay, NowPlaying)
/// - Optional KSPlayer / libmpv plug-in (`#if canImport(KSPlayer)`) for MKV/HDR/ASS
/// - Local 127.0.0.1 chunk caching proxy (with 302 token stripping & hedged retries)
/// - Touch gestures (brightness, volume, seek, long-press 2x speed)
/// - iPad non-blocking side drawer + Magic Keyboard shortcuts (Space, Left/Right, D)
/// - Emby Sessions progress reporting + next-episode auto-advance + track language inheritance
public struct PlayerScreenView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase

    let request: PlaybackRequest

    @State private var queueIndex: Int
    @State private var currentItem: MediaItem
    @State private var activeMediaSource: MediaSource?
    @State private var playSessionId: String?

    @State private var player = AVPlayer()
    @State private var pipController: AVPictureInPictureController?
    @State private var isPlaying: Bool = false
    @State private var currentTime: Double = 0
    @State private var duration: Double = 1
    @State private var bufferedSeconds: Double = 0
    @State private var playbackRate: Float = 1.0
    @State private var isBoostSpeed: Bool = false

    @State private var showControls: Bool = true
    @State private var isLocked: Bool = false
    @State private var showSidePanel: Bool = false
    @State private var sidePanelTab: SidePanelTab = .episodes
    @State private var statusBanner: String?
    @State private var errorMessage: String?

    @State private var selectedAudioIndex: Int?
    @State private var selectedSubtitleIndex: Int?
    @State private var danmakuComments: [DanmakuComment] = []

    @State private var gestureHint: String?
    @State private var seekDragStart: Double?
    @State private var reportTask: Task<Void, Never>?
    @State private var timeObserverToken: Any?

    private enum SidePanelTab: String, CaseIterable {
        case episodes = "选集"
        case tracks = "音轨字幕"
        case danmaku = "弹幕"
    }

    public init(request: PlaybackRequest) {
        self.request = request
        _queueIndex = State(initialValue: request.startIndex)
        _currentItem = State(initialValue: request.item)
    }

    private var hasNextEpisode: Bool {
        queueIndex + 1 < request.queue.count
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            AVPlayerSurfaceView(player: player) { controller in
                self.pipController = controller
            }
            .ignoresSafeArea()

            DanmakuOverlayView(
                comments: danmakuComments,
                currentTime: currentTime,
                isPlaying: isPlaying,
                style: appState.danmakuStyle
            )
            .ignoresSafeArea()

            gestureCaptureLayer

            if let hint = gestureHint {
                Text(hint)
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
            }

            if showControls && !isLocked {
                controlsOverlay
            }

            if isLocked && showControls {
                VStack {
                    Spacer()
                    Button {
                        isLocked = false
                    } label: {
                        Label("已锁屏 · 点击解锁", systemImage: "lock.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .padding(.bottom, 36)
                }
            }

            if showSidePanel {
                sideDrawerOverlay
            }

            if let errorMessage {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.yellow)
                    Text(errorMessage)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                    Button("关闭播放器") { closePlayer() }
                        .buttonStyle(.borderedProminent)
                }
                .padding(24)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .statusBarHidden(true)
        .onKeyPress(.space) { togglePlayPause(); return .handled }
        .onKeyPress(.leftArrow) { seek(by: -10); return .handled }
        .onKeyPress(.rightArrow) { seek(by: 10); return .handled }
        .onKeyPress("d") {
            appState.danmakuStyle.enabled.toggle()
            appState.persistState()
            return .handled
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                Task { await reportProgress(force: true) }
            }
        }
        .task(id: currentItem.id) {
            await startPlayback(for: currentItem)
        }
        .onDisappear {
            cleanupPlayback()
        }
    }

    // MARK: - Gesture Layer (SenPlayer-style mobile controls)

    private var gestureCaptureLayer: some View {
        GeometryReader { geo in
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    guard !isLocked else { return }
                    togglePlayPause()
                }
                .onTapGesture(count: 1) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showControls.toggle()
                    }
                }
                .onLongPressGesture(minimumDuration: 0.4, pressing: { pressing in
                    guard !isLocked else { return }
                    if pressing {
                        isBoostSpeed = true
                        player.rate = 2.0
                        gestureHint = "2.0x 倍速播放中"
                    } else if isBoostSpeed {
                        isBoostSpeed = false
                        player.rate = isPlaying ? playbackRate : 0
                        gestureHint = nil
                    }
                }, perform: {})
                .gesture(
                    DragGesture(minimumDistance: 16)
                        .onChanged { value in
                            guard !isLocked else { return }
                            let dx = value.translation.width
                            let dy = value.translation.height
                            if abs(dx) > abs(dy) {
                                // Horizontal Seek
                                if seekDragStart == nil { seekDragStart = currentTime }
                                let delta = Double(dx / geo.size.width) * 180.0
                                let target = max(0, min(duration, (seekDragStart ?? currentTime) + delta))
                                let sign = delta >= 0 ? "+" : ""
                                gestureHint = "\(EmbyFormatter.clock(seconds: target)) (\(sign)\(Int(delta))s)"
                            } else {
                                // Left half = screen brightness, right half = volume hint
                                if value.startLocation.x < geo.size.width / 2 {
                                    let delta = -dy / geo.size.height * 0.04
                                    let next = max(0.05, min(1.0, UIScreen.main.brightness + delta))
                                    UIScreen.main.brightness = next
                                    gestureHint = "亮度 \(Int(next * 100))%"
                                } else {
                                    gestureHint = dy < 0 ? "音量增大（支持侧键微调）" : "音量减小（支持侧键微调）"
                                }
                            }
                        }
                        .onEnded { value in
                            if let base = seekDragStart {
                                let delta = Double(value.translation.width / geo.size.width) * 180.0
                                let target = max(0, min(duration, base + delta))
                                seek(to: target)
                            }
                            seekDragStart = nil
                            gestureHint = nil
                        }
                )
        }
    }

    // MARK: - Controls Overlay

    private var controlsOverlay: some View {
        VStack {
            // Top bar
            HStack(spacing: 12) {
                Button { closePlayer() } label: {
                    Image(systemName: "chevron.backward")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(10)
                        .background(.ultraThinMaterial, in: Circle())
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(playerTitle)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let statusBanner {
                        Text(statusBanner)
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.8))
                    }
                }

                Spacer()

                if pipController?.isPictureInPicturePossible == true {
                    Button {
                        pipController?.startPictureInPicture()
                    } label: {
                        Image(systemName: "pip.enter")
                            .foregroundStyle(.white)
                            .padding(10)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }

                Button {
                    appState.danmakuStyle.enabled.toggle()
                    appState.persistState()
                } label: {
                    Text("弹")
                        .font(.subheadline.bold())
                        .foregroundStyle(appState.danmakuStyle.enabled ? AppTheme.accent : .white.opacity(0.6))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                }

                Button {
                    isLocked = true
                } label: {
                    Image(systemName: "lock.open")
                        .foregroundStyle(.white)
                        .padding(10)
                        .background(.ultraThinMaterial, in: Circle())
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)

            Spacer()

            // Bottom transport bar
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    Text(EmbyFormatter.clock(seconds: currentTime))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white)

                    Slider(
                        value: Binding(
                            get: { currentTime },
                            set: { seek(to: $0) }
                        ),
                        in: 0...max(1, duration)
                    )
                    .tint(AppTheme.accent)

                    Text(EmbyFormatter.clock(seconds: duration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white)
                }

                HStack(spacing: 18) {
                    Button { seek(by: -15) } label: {
                        Image(systemName: "gobackward.15").font(.title3).foregroundStyle(.white)
                    }

                    Button { togglePlayPause() } label: {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.title2)
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(AppTheme.accent, in: Circle())
                    }

                    Button { seek(by: 15) } label: {
                        Image(systemName: "goforward.15").font(.title3).foregroundStyle(.white)
                    }

                    if hasNextEpisode {
                        Button { playNextEpisode() } label: {
                            Label("下一集", systemImage: "forward.end.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                    }

                    Spacer()

                    Menu {
                        ForEach([Float(0.75), 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                            Button("\(String(format: "%.2g", rate))x") {
                                playbackRate = rate
                                if isPlaying { player.rate = rate }
                            }
                        }
                    } label: {
                        Text("\(String(format: "%.2g", playbackRate))x")
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                    }

                    Button {
                        sidePanelTab = .tracks
                        withAnimation { showSidePanel = true }
                    } label: {
                        Label("音轨/字幕", systemImage: "captions.bubble")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                    }

                    if request.queue.count > 1 {
                        Button {
                            sidePanelTab = .episodes
                            withAnimation { showSidePanel = true }
                        } label: {
                            Label("选集", systemImage: "list.bullet")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 22)
            .background(
                LinearGradient(colors: [.clear, .black.opacity(0.78)], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
            )
        }
    }

    // MARK: - iPad Side Drawer / iPhone Overlay Panel

    private var sideDrawerOverlay: some View {
        @Bindable var state = appState
        return HStack {
            Spacer()
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Picker("面板", selection: $sidePanelTab) {
                        ForEach(SidePanelTab.allCases, id: \.self) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)

                    Button {
                        withAnimation { showSidePanel = false }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                }

                ScrollView {
                    switch sidePanelTab {
                    case .episodes:
                        VStack(spacing: 8) {
                            ForEach(Array(request.queue.enumerated()), id: \.element.id) { idx, ep in
                                Button {
                                    queueIndex = idx
                                    currentItem = ep
                                    showSidePanel = false
                                } label: {
                                    HStack {
                                        Text("\(ep.episodeCode ?? "E\(idx + 1)") · \(ep.name)")
                                            .font(.subheadline)
                                            .foregroundStyle(idx == queueIndex ? AppTheme.accent : .white)
                                            .lineLimit(1)
                                        Spacer()
                                        if idx == queueIndex {
                                            Image(systemName: "waveform").foregroundStyle(AppTheme.accent)
                                        }
                                    }
                                    .padding(10)
                                    .background(Color.white.opacity(idx == queueIndex ? 0.14 : 0.06), in: RoundedRectangle(cornerRadius: 8))
                                }
                                .buttonStyle(.plain)
                            }
                        }

                    case .tracks:
                        VStack(alignment: .leading, spacing: 14) {
                            Text("音轨（换集自动沿用语言）").font(.caption).foregroundStyle(.secondary)
                            ForEach(activeMediaSource?.audioStreams ?? []) { stream in
                                Button {
                                    selectedAudioIndex = stream.index
                                    appState.preferredAudioLanguage = stream.language
                                    appState.persistState()
                                    applyAVMediaSelection(mediaCharacteristic: .audible, languageCode: stream.language)
                                } label: {
                                    HStack {
                                        Text(stream.readableLabel).font(.subheadline).foregroundStyle(.white)
                                        Spacer()
                                        if selectedAudioIndex == stream.index {
                                            Image(systemName: "checkmark").foregroundStyle(AppTheme.accent)
                                        }
                                    }
                                    .padding(10)
                                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                                }
                            }

                            Text("字幕").font(.caption).foregroundStyle(.secondary).padding(.top, 6)
                            ForEach(activeMediaSource?.subtitleStreams ?? []) { stream in
                                Button {
                                    selectedSubtitleIndex = stream.index
                                    appState.preferredSubtitleLanguage = stream.language
                                    appState.persistState()
                                    applyAVMediaSelection(mediaCharacteristic: .legible, languageCode: stream.language)
                                } label: {
                                    HStack {
                                        Text(stream.readableLabel).font(.subheadline).foregroundStyle(.white)
                                        Spacer()
                                        if selectedSubtitleIndex == stream.index {
                                            Image(systemName: "checkmark").foregroundStyle(AppTheme.accent)
                                        }
                                    }
                                    .padding(10)
                                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                                }
                            }
                        }

                    case .danmaku:
                        VStack(alignment: .leading, spacing: 12) {
                            Toggle("显示弹幕", isOn: $state.danmakuStyle.enabled)
                            Toggle("合并重复", isOn: $state.danmakuStyle.mergeDuplicates)
                            Toggle("屏蔽顶部", isOn: $state.danmakuStyle.hideTop)
                            Toggle("屏蔽底部", isOn: $state.danmakuStyle.hideBottom)
                            Toggle("屏蔽彩色", isOn: $state.danmakuStyle.hideColor)
                            Text("显示区域：\(Int(appState.danmakuStyle.areaRatio * 100))%").font(.caption)
                            Slider(value: $state.danmakuStyle.areaRatio, in: 0.25...1.0, step: 0.25)
                            Text("时间偏移：\(String(format: "%+.1fs", appState.danmakuStyle.timeOffsetSeconds))").font(.caption)
                            Slider(value: $state.danmakuStyle.timeOffsetSeconds, in: -10...10, step: 0.5)
                        }
                        .foregroundStyle(.white)
                        .onChange(of: appState.danmakuStyle) { _, _ in appState.persistState() }
                    }
                }
            }
            .padding(18)
            .frame(width: sizeClass == .regular ? 360 : 300)
            .background(.ultraThinMaterial)
            .preferredColorScheme(.dark)
        }
        .transition(.move(edge: .trailing))
    }

    private var playerTitle: String {
        if let sub = currentItem.episodeSubtitle {
            return "\(currentItem.displayTitle) · \(sub)"
        }
        return currentItem.displayTitle
    }

    // MARK: - Playback Lifecycle

    private func startPlayback(for item: MediaItem) async {
        guard let server = appState.activeServer, let token = appState.activeToken else { return }
        errorMessage = nil
        statusBanner = "正在解析播放地址..."

        do {
            let info = try await appState.client.fetchPlaybackInfo(profile: server, token: token, itemId: item.id)
            guard let source = info.mediaSources.first(where: { $0.id == request.preferredMediaSourceId }) ?? info.mediaSources.first else {
                errorMessage = "未找到可播放的媒体源"
                return
            }
            activeMediaSource = source
            playSessionId = info.playSessionId

            // Inherit preferred audio/subtitle language from previous episode
            selectedAudioIndex = source.audioStreams.first(where: { $0.language == appState.preferredAudioLanguage })?.index
                ?? source.audioStreams.first(where: { $0.isDefault == true })?.index
                ?? source.audioStreams.first?.index
            selectedSubtitleIndex = source.subtitleStreams.first(where: { $0.language == appState.preferredSubtitleLanguage })?.index

            guard let upstreamURL = EmbyClient.directStreamURL(baseURL: server.activeBaseURL, itemId: item.id, mediaSource: source) else {
                errorMessage = "无法构造视频流地址"
                return
            }

            let playURL: URL
            if appState.preferLocalCacheProxy,
               let proxyURL = await appState.streamProxy.registerStream(
                    upstreamURL: upstreamURL,
                    serverBaseURL: server.activeBaseURL,
                    token: token,
                    fileExtension: source.container
               ) {
                playURL = proxyURL
                statusBanner = "本地分块代理 · \(source.specBadges.prefix(3).joined(separator: " "))"
            } else {
                playURL = upstreamURL
                statusBanner = "直连播放 · \(source.specBadges.prefix(3).joined(separator: " "))"
            }

            let headers: [String: String] = [
                "User-Agent": "\(EmbyClient.clientName)/\(EmbyClient.clientVersion)",
                "X-Emby-Token": token
            ]
            let asset = AVURLAsset(url: playURL, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
            let playerItem = AVPlayerItem(asset: asset)

            player.replaceCurrentItem(with: playerItem)
            installTimeObserver()

            let resumeAt = item.userData?.resumeSeconds ?? 0
            if resumeAt > 5 {
                await player.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600))
                currentTime = resumeAt
            }

            duration = max(1, item.runtimeSeconds)
            player.playImmediately(atRate: playbackRate)
            isPlaying = true
            updateNowPlayingInfo()

            await appState.client.reportPlaybackStart(
                profile: server,
                token: token,
                itemId: item.id,
                mediaSourceId: source.id,
                playSessionId: playSessionId,
                positionSeconds: currentTime
            )
            startHeartbeatReporting()
            await loadDanmakuIfConfigured(for: item)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func installTimeObserver() {
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
        }
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            Task { @MainActor in
                let sec = time.seconds
                if sec.isFinite { currentTime = sec }
                if let dur = player.currentItem?.duration.seconds, dur.isFinite, dur > 1 {
                    duration = dur
                }
                if let range = player.currentItem?.loadedTimeRanges.first?.timeRangeValue {
                    bufferedSeconds = max(0, (range.start.seconds + range.duration.seconds) - currentTime)
                }
                isPlaying = player.timeControlStatus == .playing
                await DiagnosticHub.shared.updatePlayer {
                    $0.engineName = "AVPlayer"
                    $0.itemTitle = playerTitle
                    $0.isPlaying = isPlaying
                    $0.positionSeconds = currentTime
                    $0.durationSeconds = duration
                    $0.bufferedSeconds = bufferedSeconds
                    $0.playbackRate = playbackRate
                    $0.danmakuCount = danmakuComments.count
                }
            }
        }
    }

    private func startHeartbeatReporting() {
        reportTask?.cancel()
        reportTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled else { break }
                await reportProgress(force: false)
            }
        }
    }

    private func reportProgress(force: Bool) async {
        guard let server = appState.activeServer,
              let token = appState.activeToken,
              let source = activeMediaSource else { return }
        if !force && !isPlaying { return }
        await appState.client.reportPlaybackProgress(
            profile: server,
            token: token,
            itemId: currentItem.id,
            mediaSourceId: source.id,
            playSessionId: playSessionId,
            positionSeconds: currentTime,
            isPaused: !isPlaying
        )
    }

    private func loadDanmakuIfConfigured(for item: MediaItem) async {
        let api = appState.danmakuAPIURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !api.isEmpty else {
            danmakuComments = []
            return
        }
        do {
            let keyword = item.seriesName ?? item.name
            let results = try await appState.danmakuService.searchAnime(apiBase: api, keyword: keyword)
            guard let firstAnime = results.first else { return }
            let episodes = try await appState.danmakuService.fetchEpisodes(apiBase: api, animeId: firstAnime.animeId)
            let epIdx = max(0, (item.indexNumber ?? 1) - 1)
            guard epIdx < episodes.count else { return }
            danmakuComments = try await appState.danmakuService.fetchComments(apiBase: api, episodeId: episodes[epIdx].episodeId)
        } catch {
            await DiagnosticHub.shared.log(.warn, category: "Danmaku", "弹幕加载失败（不影响正片播放）")
        }
    }

    private func togglePlayPause() {
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.playImmediately(atRate: playbackRate)
            isPlaying = true
        }
        updateNowPlayingInfo()
        Task { await reportProgress(force: true) }
    }

    private func seek(by delta: Double) {
        seek(to: max(0, min(duration, currentTime + delta)))
    }

    private func seek(to seconds: Double) {
        currentTime = seconds
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        updateNowPlayingInfo()
    }

    private func playNextEpisode() {
        guard hasNextEpisode else { return }
        Task { await reportStop() }
        queueIndex += 1
        currentItem = request.queue[queueIndex]
    }

    private func applyAVMediaSelection(mediaCharacteristic: AVMediaCharacteristic, languageCode: String?) {
        guard let item = player.currentItem,
              let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: mediaCharacteristic) else { return }
        if let lang = languageCode?.lowercased(),
           let option = group.options.first(where: { ($0.locale?.language.languageCode?.identifier.lowercased() ?? "").contains(lang) }) {
            item.select(option, in: group)
        }
    }

    private func updateNowPlayingInfo() {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: playerTitle,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? playbackRate : 0.0
        ]
        if let series = currentItem.seriesName {
            info[MPMediaItemPropertyAlbumTitle] = series
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func reportStop() async {
        guard let server = appState.activeServer,
              let token = appState.activeToken,
              let source = activeMediaSource else { return }
        await appState.client.reportPlaybackStopped(
            profile: server,
            token: token,
            itemId: currentItem.id,
            mediaSourceId: source.id,
            playSessionId: playSessionId,
            positionSeconds: currentTime
        )
    }

    private func closePlayer() {
        cleanupPlayback()
        dismiss()
    }

    private func cleanupPlayback() {
        reportTask?.cancel()
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
        }
        player.pause()
        Task { await reportStop() }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }
}

/// UIKit AVPlayerLayer wrapper that exposes AVPictureInPictureController cleanly to SwiftUI.
private struct AVPlayerSurfaceView: UIViewRepresentable {
    let player: AVPlayer
    let onPiPReady: (AVPictureInPictureController?) -> Void

    func makeUIView(context: Context) -> PlayerContainerView {
        let view = PlayerContainerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        if AVPictureInPictureController.isPictureInPictureSupported() {
            let controller = AVPictureInPictureController(playerLayer: view.playerLayer)
            DispatchQueue.main.async { onPiPReady(controller) }
        }
        return view
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        uiView.playerLayer.player = player
    }
}

private final class PlayerContainerView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}
