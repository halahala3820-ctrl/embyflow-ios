import SwiftUI
import UIKit
import AVFoundation
import AVKit
import MediaPlayer
import EmbyCore

/// Full-screen adaptive dual-engine player:
/// - Automatically routes 4K HDR MKV / EAC3 / ASS / subrip (`v1.uhdnow.com`) to `MPVKit` (libmpv + Metal/VideoToolbox HDR)
/// - Routes native MP4 / MOV / HLS to Apple `AVPlayer` (PiP / AirPlay / lowest battery)
/// - Integrates `LocalStreamProxy` (127.0.0.1 chunk cache + hedging + 302 Token isolation)
/// - Supports touch gestures, iPad non-blocking side drawer, Magic Keyboard shortcuts,
///   cross-episode audio/subtitle language inheritance, intro skipping, and standard Emby Sessions sync.
public struct PlayerScreenView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase

    let request: PlaybackRequest

    @State private var queueIndex: Int
    @State private var currentItem: MediaItem
    @State private var activeMediaSource: MediaSource?
    @State private var availableMediaSources: [MediaSource] = []
    @State private var overrideMediaSourceId: String?
    @State private var overrideResumeSeconds: Double?
    @State private var playSessionId: String?
    @State private var introWindow: IntroWindow?
    @State private var hasAutoSkippedIntro: Bool = false
    @State private var hasAutoSkippedOutro: Bool = false
    @State private var subtitleDelay: Double = 0.0

    @StateObject private var controller = DualEngineController()
    @State private var isBoostSpeed: Bool = false

    @State private var showControls: Bool = true
    @State private var isLocked: Bool = false
    @State private var showSidePanel: Bool = false
    @State private var sidePanelTab: SidePanelTab = .episodes
    @State private var statusBanner: String?
    @State private var errorMessage: String?

    @State private var selectedAudioEmbyIndex: Int?
    @State private var selectedSubtitleEmbyIndex: Int?
    @State private var danmakuComments: [DanmakuComment] = []
    @State private var danmakuStatusText: String = "未配置弹幕接口"
    @State private var danmakuQuickSources: [DanmakuAnimeSearchResult] = []
    @State private var activeDanmakuAnimeId: Int?
    @State private var newBlockedWordInput: String = ""
    @State private var showDanmakuMatchSheet: Bool = false

    @State private var scrubberPreviewTime: Double?
    @State private var liveNetworkSpeedText: String = ""
    @State private var proxyBufferedSeconds: Double = 0
    @State private var bufferingElapsedSeconds: Int = 0
    @State private var nextEpisodeCountdown: Int?
    @State private var nextEpisodeCountdownTask: Task<Void, Never>?
    @State private var dismissedNextCountdown: Bool = false
    @State private var didAutoRotateLandscape: Bool = false
    @State private var bypassProxyForCurrentItem: Bool = false
    @State private var hasAutoRetriedDirect: Bool = false
    @State private var startupWatchdogTask: Task<Void, Never>?

    @State private var gestureHint: String?
    @State private var meterHUD: PlayerMeterHUD?
    @State private var seekPreviewHUD: SeekPreviewHUD?
    @State private var brightnessValue: Double = Double(UIScreen.main.brightness)
    @State private var volumeValue: Double = Double(AVAudioSession.sharedInstance().outputVolume)
    @State private var seekDragStart: Double?
    @State private var volumeAdjuster = SystemVolumeAdjuster()
    @State private var autoHideTask: Task<Void, Never>?
    @State private var reportTask: Task<Void, Never>?
    @State private var telemetryTask: Task<Void, Never>?
    @State private var sleepTimerTask: Task<Void, Never>?
    @State private var sleepTimerRemainingMinutes: Int?
    @State private var sleepAfterCurrentEpisode: Bool = false
    @State private var currentClockText: String = ""
    @State private var batteryPercent: Int = 100
    @State private var clockTask: Task<Void, Never>?
    @State private var interruptionObserver: NSObjectProtocol?
    @State private var wasPlayingBeforeInterruption: Bool = false

    private enum SidePanelTab: String, CaseIterable {
        case episodes = "选集"
        case tracks = "音轨"
        case display = "画面"
        case danmaku = "弹幕"
    }

    private struct PlayerMeterHUD: Equatable {
        let icon: String
        let title: String
        let value: Double // 0...1
    }

    private struct SeekPreviewHUD: Equatable {
        let target: Double
        let delta: Double
    }

    private var currentSeriesSkipKey: String {
        currentItem.seriesId ?? currentItem.id
    }

    private var currentSeriesSkipConfig: SeriesSkipConfig {
        appState.seriesSkipConfigs[currentSeriesSkipKey] ?? SeriesSkipConfig()
    }

    public init(request: PlaybackRequest) {
        self.request = request
        _queueIndex = State(initialValue: request.startIndex)
        _currentItem = State(initialValue: request.item)
    }

    private var hasNextEpisode: Bool {
        queueIndex + 1 < request.queue.count
    }

    private var showIntroSkipPill: Bool {
        guard let introWindow else { return false }
        return introWindow.contains(controller.currentTime)
    }

    /// Combines MPVKit demuxer cache duration with our local 96 MB Multi-TCP RAM preload buffer
    /// so the scrubber's translucent preload bar honestly shows total preloaded video seconds!
    private var combinedBufferedSeconds: Double {
        max(controller.bufferedSeconds, proxyBufferedSeconds)
    }

    private var bufferingStatusLabel: String {
        var parts: [String] = ["缓冲中"]
        if !liveNetworkSpeedText.isEmpty {
            parts.append(liveNetworkSpeedText)
        }
        if combinedBufferedSeconds >= 1 {
            parts.append("已预载 \(Int(combinedBufferedSeconds.rounded()))s")
        }
        return parts.joined(separator: " · ")
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Off-screen non-zero MPVolumeView bridge so iOS 16-18 initializes real hardware volume control
            HiddenSystemVolumeBridge(adjuster: volumeAdjuster)
                .frame(width: 120, height: 32)
                .offset(x: -5000, y: -5000)

            DualEngineSurfaceView(controller: controller)
                .ignoresSafeArea()

            DanmakuOverlayView(
                comments: danmakuComments,
                currentTime: controller.currentTime,
                isPlaying: controller.isPlaying,
                playbackRate: controller.playbackRate,
                style: appState.danmakuStyle
            )
            .ignoresSafeArea()

            gestureCaptureLayer

            if controller.isBuffering && errorMessage == nil {
                VStack(spacing: 10) {
                    ProgressView()
                        .scaleEffect(1.25)
                        .tint(.white)
                    Text(bufferingStatusLabel)
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.92))
                    if bufferingElapsedSeconds >= 6 {
                        HStack(spacing: 8) {
                            if let server = appState.activeServer, server.routes.count > 1 {
                                Button("切备用线路") {
                                    let nextIdx = (server.activeRouteIndex + 1) % server.routes.count
                                    appState.switchRoute(serverId: server.id, routeIndex: nextIdx)
                                    overrideResumeSeconds = controller.currentTime
                                    bufferingElapsedSeconds = 0
                                    Task { await startPlayback(for: currentItem) }
                                }
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(AppTheme.accent, in: Capsule())
                                .foregroundStyle(.white)
                            }
                            if availableMediaSources.count > 1,
                               let lower = availableMediaSources.last(where: { $0.id != activeMediaSource?.id }) {
                                Button("切换清晰度") {
                                    overrideMediaSourceId = lower.id
                                    overrideResumeSeconds = controller.currentTime
                                    bufferingElapsedSeconds = 0
                                    Task { await startPlayback(for: currentItem) }
                                }
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.white.opacity(0.22), in: Capsule())
                                .foregroundStyle(.white)
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }

            // Top dynamic long-press speed pill (matching 腾讯视频 / B站 / 爱奇艺)
            if isBoostSpeed {
                VStack {
                    HStack(spacing: 6) {
                        Image(systemName: "forward.fill")
                            .font(.caption.bold())
                            .foregroundStyle(AppTheme.accent)
                        Text("\(String(format: "%.1f", appState.longPressSpeed))x 倍速播放中")
                            .font(.subheadline.weight(.bold).monospacedDigit())
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(AppTheme.accent.opacity(0.6), lineWidth: 1))
                    .padding(.top, 22)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            if let seekHUD = seekPreviewHUD {
                VStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: seekHUD.delta >= 0 ? "forward.fill" : "backward.fill")
                            .foregroundStyle(AppTheme.accent)
                        Text("\(EmbyFormatter.clock(seconds: seekHUD.target)) / \(EmbyFormatter.clock(seconds: controller.duration))")
                            .font(.headline.monospacedDigit())
                            .foregroundStyle(.white)
                    }
                    Text("\(seekHUD.delta >= 0 ? "+" : "")\(Int(seekHUD.delta)) 秒")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.85))
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.25))
                            Capsule()
                                .fill(AppTheme.accent)
                                .frame(width: max(4, g.size.width * min(1, max(0, seekHUD.target / max(1, controller.duration)))))
                        }
                    }
                    .frame(width: 180, height: 5)
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 16)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .allowsHitTesting(false)
            } else if let meter = meterHUD {
                VStack(spacing: 10) {
                    Image(systemName: meter.icon)
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.white)
                    Text("\(meter.title) \(Int(round(meter.value * 100)))%")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.25))
                            Capsule()
                                .fill(AppTheme.accent)
                                .frame(width: max(4, g.size.width * min(1, max(0, meter.value))))
                        }
                    }
                    .frame(width: 120, height: 6)
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 16)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .allowsHitTesting(false)
            } else if let hint = gestureHint {
                Text(hint)
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .allowsHitTesting(false)
            }

            // Intro skip floating capsule
            if showIntroSkipPill, let intro = introWindow, !isLocked {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Button {
                            controller.seek(to: intro.endSeconds)
                            appState.showToast("已跳过片头")
                        } label: {
                            Label(intro.label, systemImage: "forward.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .background(AppTheme.accent, in: Capsule())
                                .shadow(radius: 6)
                        }
                        .padding(.trailing, 24)
                        .padding(.bottom, showControls ? 116 : 36)
                    }
                }
            }

            // Next-episode floating countdown card (bottom-right, matching 爱奇艺 / 腾讯视频)
            if let remain = nextEpisodeCountdown, hasNextEpisode, !isLocked {
                let nextEp = request.queue[queueIndex + 1]
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(remain) 秒后自动播放下一集")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(AppTheme.accent)
                                Text("\(nextEp.episodeCode ?? "第 \(queueIndex + 2) 集") · \(nextEp.name)")
                                    .font(.caption2)
                                    .foregroundStyle(.white.opacity(0.9))
                                    .lineLimit(1)
                            }
                            Button("立即播放") {
                                cancelNextEpisodeCountdown(markDismissed: true)
                                playNextEpisode()
                            }
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(AppTheme.accent, in: Capsule())

                            Button {
                                cancelNextEpisodeCountdown(markDismissed: true)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption.bold())
                                    .foregroundStyle(.white.opacity(0.8))
                                    .padding(6)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 0.7))
                        .padding(.trailing, 20)
                        .padding(.bottom, showControls ? 116 : 30)
                    }
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }

            if showControls && !isLocked && !showSidePanel {
                controlsOverlay
            }

            // Left-middle ergonomic screen lock / unlock button (matching 爱奇艺 / 腾讯 / B站)
            if showControls && !showSidePanel {
                HStack {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        isLocked.toggle()
                        showTransientHint(isLocked ? "已锁定屏幕，防止误触" : "已解锁屏幕")
                    } label: {
                        Image(systemName: isLocked ? "lock.fill" : "lock.open")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(isLocked ? AppTheme.accent : .white)
                            .padding(12)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .padding(.leading, 20)
                    Spacer()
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
                    HStack(spacing: 12) {
                        Button("重新加载") {
                            self.errorMessage = nil
                            self.bypassProxyForCurrentItem = true
                            self.overrideResumeSeconds = controller.currentTime
                            Task { await startPlayback(for: currentItem) }
                        }
                        .buttonStyle(.borderedProminent)
                        Button("关闭播放器") { closePlayer() }
                            .buttonStyle(.bordered)
                    }
                }
                .padding(24)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .modifier(PlayerKeyboardShortcutsModifier(
            onTogglePlayPause: { togglePlayPause() },
            onSeekBackward: { seek(by: -10) },
            onSeekForward: { seek(by: 10) },
            onToggleDanmaku: {
                appState.danmakuStyle.enabled.toggle()
                appState.persistState()
            }
        ))
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                UIApplication.shared.isIdleTimerDisabled = false
                Task { await reportProgress(force: true) }
            } else if phase == .active {
                UIApplication.shared.isIdleTimerDisabled = controller.isPlaying
            }
        }
        .onChange(of: controller.isPlaying) { playing in
            UIApplication.shared.isIdleTimerDisabled = playing
        }
        .onChange(of: controller.currentTime) { newTime in
            guard controller.isPlaying && !controller.isBuffering && controller.duration > 30 else { return }
            // 1. Custom per-series Skip Intro (works even without Emby chapter markers)
            let customSkip = currentSeriesSkipConfig
            if !hasAutoSkippedIntro && customSkip.introSeconds > 5 && newTime > 1 && newTime < customSkip.introSeconds - 1 {
                hasAutoSkippedIntro = true
                controller.seek(to: customSkip.introSeconds)
                showTransientHint("已自动跳过片头（\(Int(customSkip.introSeconds))秒）")
                return
            }
            // 2. Chapter-based Auto Skip Intro
            if appState.autoSkipIntro, !hasAutoSkippedIntro,
               let intro = introWindow, intro.contains(newTime) {
                hasAutoSkippedIntro = true
                controller.seek(to: intro.endSeconds)
                appState.showToast("已自动跳过片头")
                return
            }
            // 3. Custom per-series Skip Outro -> triggers graceful 5s next-episode countdown!
            if hasNextEpisode && !hasAutoSkippedOutro && !dismissedNextCountdown && customSkip.outroSeconds > 10 && controller.duration > (customSkip.outroSeconds + 60) {
                let triggerPoint = controller.duration - customSkip.outroSeconds
                if newTime >= triggerPoint {
                    hasAutoSkippedOutro = true
                    startNextEpisodeCountdown(seconds: 5)
                }
            } else if hasNextEpisode && !dismissedNextCountdown && nextEpisodeCountdown == nil && controller.duration > 120 {
                let remaining = controller.duration - newTime
                if remaining > 1 && remaining <= 12 {
                    startNextEpisodeCountdown(seconds: min(5, max(3, Int(remaining.rounded()))))
                }
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            try? AVAudioSession.sharedInstance().setActive(true)
            controller.allowBackgroundAudio = appState.allowBackgroundAudio
            controller.setPreferredRenderBackend(appState.preferredRenderBackend)
            brightnessValue = Double(UIScreen.main.brightness)
            volumeValue = Double(volumeAdjuster.currentVolume())
            controller.setSubtitleAppearance(
                scale: appState.subtitleScale,
                delay: subtitleDelay,
                bottomPos: appState.subtitleBottomPos
            )
            setupRemoteCommandCenter()
            setupAudioInterruptionObserver()
            if UIDevice.current.userInterfaceIdiom == .phone && appState.autoLandscapeOnPlay && !appState.isDemoMode {
                requestPhoneOrientation(.landscapeRight)
                didAutoRotateLandscape = true
            }
        }
        .task(id: currentItem.id) {
            await startPlayback(for: currentItem)
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            cleanupPlayback()
        }
        .sheet(isPresented: $showDanmakuMatchSheet) {
            DanmakuMatchSheet(item: currentItem) { anime, chosenIdx, episode in
                let key = DanmakuSeasonMatcher.seasonKey(
                    seriesId: currentItem.seriesId,
                    seasonId: currentItem.seasonId,
                    itemId: currentItem.id
                )
                let offset = DanmakuSeasonMatcher.computeOffset(
                    embyEpisodeNumber: currentItem.indexNumber,
                    chosenDanmakuIndex: chosenIdx
                )
                appState.saveDanmakuPick(
                    DanmakuSeasonPick(animeId: anime.animeId, animeTitle: anime.animeTitle, episodeOffset: offset),
                    forSeasonKey: key
                )
                Task { await fetchManualDanmaku(episodeId: episode.episodeId, title: anime.animeTitle) }
            }
            .environmentObject(appState)
        }
    }

    // MARK: - Native UIKit Gesture Layer
    // Guarantees: single tap NEVER triggers 2x speed, long-press requires 0.5s still hold,
    // double-tap handles 3-zone seek/pause cleanly, vertical drags smoothly adjust brightness & volume.

    private var gestureCaptureLayer: some View {
        PlayerGestureOverlay(
            isLocked: isLocked,
            onSingleTap: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showControls.toggle()
                }
                if showControls { scheduleAutoHideControls() }
            },
            onDoubleTap: { normalizedX in
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                if normalizedX < 0.30 {
                    seek(by: -10)
                    showTransientHint("快退 10 秒")
                } else if normalizedX > 0.70 {
                    seek(by: 10)
                    showTransientHint("快进 10 秒")
                } else {
                    togglePlayPause()
                }
            },
            onLongPressChanged: { active in
                if active {
                    guard !isBoostSpeed else { return }
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                        isBoostSpeed = true
                    }
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    controller.setRate(appState.longPressSpeed, temporary: true)
                } else if isBoostSpeed {
                    withAnimation(.easeOut(duration: 0.18)) {
                        isBoostSpeed = false
                    }
                    controller.setRate(controller.playbackRate, temporary: true)
                }
            },
            onHorizontalPanChanged: { ratioDelta in
                if seekDragStart == nil { seekDragStart = controller.currentTime }
                let delta = Double(ratioDelta) * 180.0
                let target = max(0, min(controller.duration, (seekDragStart ?? controller.currentTime) + delta))
                meterHUD = nil
                gestureHint = nil
                seekPreviewHUD = SeekPreviewHUD(target: target, delta: delta)
            },
            onHorizontalPanEnded: { ratioDelta in
                if let base = seekDragStart {
                    let delta = Double(ratioDelta) * 180.0
                    controller.seek(to: base + delta)
                }
                seekDragStart = nil
                seekPreviewHUD = nil
            },
            onVerticalPanChanged: { isLeftSide, deltaRatio in
                if isLeftSide {
                    let next = max(0.05, min(1.0, Double(UIScreen.main.brightness) + Double(deltaRatio)))
                    UIScreen.main.brightness = CGFloat(next)
                    brightnessValue = next
                    meterHUD = PlayerMeterHUD(
                        icon: next < 0.35 ? "sun.min.fill" : "sun.max.fill",
                        title: "亮度",
                        value: next
                    )
                } else {
                    let next = volumeAdjuster.adjust(by: Float(deltaRatio))
                    volumeValue = Double(next)
                    meterHUD = PlayerMeterHUD(
                        icon: next <= 0.01 ? "speaker.slash.fill" : (next < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.2.fill"),
                        title: "音量",
                        value: Double(next)
                    )
                }
            },
            onVerticalPanEnded: {
                let currentMeter = meterHUD
                Task {
                    try? await Task.sleep(nanoseconds: 550_000_000)
                    if meterHUD == currentMeter { meterHUD = nil }
                }
            },
            onPinchEnded: { scale in
                if scale > 1.12 && controller.aspectMode != .stretch {
                    controller.setAspectMode(.stretch)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    showTransientHint("画面：铺满屏幕")
                } else if scale < 0.88 && controller.aspectMode != .fit {
                    controller.setAspectMode(.fit)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    showTransientHint("画面：原始比例")
                }
            }
        )
        .ignoresSafeArea()
    }

    private func showTransientHint(_ text: String) {
        gestureHint = text
        Task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            if gestureHint == text { gestureHint = nil }
        }
    }

    private func scheduleAutoHideControls() {
        autoHideTask?.cancel()
        autoHideTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            if controller.isPlaying && !showSidePanel {
                withAnimation(.easeOut(duration: 0.25)) {
                    showControls = false
                }
            }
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

                VStack(alignment: .leading, spacing: 4) {
                    Text(playerTitle)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        if let decoded = controller.decodedVideoSummary {
                            Text(decoded)
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.95))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(AppTheme.accent.opacity(0.45), in: Capsule())
                        }
                        if let source = activeMediaSource {
                            ForEach(source.specBadges.prefix(3), id: \.self) { badge in
                                Button {
                                    if let statusBanner { showTransientHint(statusBanner) }
                                } label: {
                                    Text(badge == "Dolby Vision" ? "杜比视界" : badge)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.92))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(.white.opacity(0.16), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        if !currentClockText.isEmpty {
                            Text("· \(currentClockText)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.white.opacity(0.75))
                        }
                        if batteryPercent > 0 {
                            Label("\(batteryPercent)%", systemImage: batteryIconName)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(batteryPercent <= 20 ? .yellow : .white.opacity(0.75))
                        }
                    }
                }

                Spacer()

                if UIDevice.current.userInterfaceIdiom == .phone {
                    Button { togglePhoneOrientation() } label: {
                        Image(systemName: "rotate.right")
                            .foregroundStyle(.white)
                            .padding(10)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }

                Menu {
                    ForEach(VideoAspectMode.allCases) { mode in
                        Button {
                            controller.setAspectMode(mode)
                            showTransientHint("画面：\(mode.rawValue)")
                        } label: {
                            if controller.aspectMode == mode {
                                Label(mode.rawValue, systemImage: "checkmark")
                            } else {
                                Label(mode.rawValue, systemImage: mode.systemImage)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: controller.aspectMode.systemImage)
                        Text(controller.aspectMode.rawValue)
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                }
                .accessibilityIdentifier("player_aspect_menu")

                AirPlayRoutePickerButton()
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())

                if controller.isPiPAvailable {
                    Button { controller.startPiPIfAvailable() } label: {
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
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)

            Spacer()

            // Bottom transport bar
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    Text(EmbyFormatter.clock(seconds: scrubberPreviewTime ?? controller.currentTime))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white)
                        .frame(minWidth: 44, alignment: .leading)

                    PlayerScrubberBar(
                        currentTime: scrubberPreviewTime ?? controller.currentTime,
                        bufferedEndTime: min(controller.duration, controller.currentTime + combinedBufferedSeconds),
                        duration: max(1, controller.duration),
                        markerTimes: scrubberMarkerTimes,
                        onScrubChanged: { previewTime in
                            scrubberPreviewTime = previewTime
                            seekPreviewHUD = SeekPreviewHUD(
                                target: previewTime,
                                delta: previewTime - controller.currentTime
                            )
                            autoHideTask?.cancel()
                        },
                        onScrubEnded: { finalTime in
                            scrubberPreviewTime = nil
                            seekPreviewHUD = nil
                            controller.seek(to: finalTime)
                            updateNowPlayingInfo()
                            scheduleAutoHideControls()
                        }
                    )

                    Text(EmbyFormatter.clock(seconds: controller.duration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white)
                        .frame(minWidth: 44, alignment: .trailing)
                }

                HStack(spacing: 12) {
                    HStack(spacing: 14) {
                        Button { seek(by: -10) } label: {
                            Image(systemName: "gobackward.10").font(.title3).foregroundStyle(.white)
                        }

                        Button { togglePlayPause() } label: {
                            Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                                .font(.title2)
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .background(AppTheme.accent, in: Circle())
                        }

                        Button { seek(by: 10) } label: {
                            Image(systemName: "goforward.10").font(.title3).foregroundStyle(.white)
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
                    }

                    // Uses right-aligned layout on iPad / Landscape, and automatically scrolls horizontally on narrow iPhone Portrait!
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            Spacer(minLength: 8)
                            bottomUtilityPills
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                bottomUtilityPills
                            }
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

    @ViewBuilder
    private var bottomUtilityPills: some View {
        // Bedtime sleep timer
        Menu {
            Button("关闭定时") { setSleepTimer(minutes: nil, afterEpisode: false) }
            Button("15 分钟后暂停") { setSleepTimer(minutes: 15, afterEpisode: false) }
            Button("30 分钟后暂停") { setSleepTimer(minutes: 30, afterEpisode: false) }
            Button("60 分钟后暂停") { setSleepTimer(minutes: 60, afterEpisode: false) }
            Button("播完本集后暂停") { setSleepTimer(minutes: nil, afterEpisode: true) }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "moon.zzz")
                if let mins = sleepTimerRemainingMinutes {
                    Text("\(mins)分")
                } else if sleepAfterCurrentEpisode {
                    Text("本集")
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle((sleepTimerRemainingMinutes != nil || sleepAfterCurrentEpisode) ? AppTheme.accent : .white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
        }

        if availableMediaSources.count > 1, let activeSrc = activeMediaSource {
            Menu {
                ForEach(availableMediaSources) { src in
                    Button {
                        guard src.id != activeSrc.id else { return }
                        overrideMediaSourceId = src.id
                        overrideResumeSeconds = controller.currentTime
                        showTransientHint("正在切换清晰度：\(src.shortVersionLabel)")
                        Task { await startPlayback(for: currentItem) }
                    } label: {
                        if src.id == activeSrc.id {
                            Label(src.shortVersionLabel, systemImage: "checkmark")
                        } else {
                            Text(src.shortVersionLabel)
                        }
                    }
                }
            } label: {
                Text(activeSrc.specBadges.first ?? "切换版本")
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            .accessibilityIdentifier("player_clarity_menu")
        }

        Menu {
            ForEach([Float(0.5), 0.75, 1.0, 1.25, 1.5, 2.0, 3.0], id: \.self) { rate in
                Button("\(String(format: "%.2g", rate))x") {
                    controller.setRate(rate)
                }
            }
        } label: {
            Text("\(String(format: "%.2g", controller.playbackRate))x")
                .font(.caption.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
        }

        Button {
            brightnessValue = Double(UIScreen.main.brightness)
            volumeValue = Double(volumeAdjuster.currentVolume())
            sidePanelTab = .display
            withAnimation { showSidePanel = true }
        } label: {
            Label("画面/音量", systemImage: "slider.horizontal.3")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
        }
        .accessibilityIdentifier("player_display_button")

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
        .accessibilityIdentifier("player_tracks_button")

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

    // MARK: - iPad Side Drawer / iPhone Overlay Panel

    private var sideDrawerOverlay: some View {
        HStack(spacing: 0) {
            Color.black.opacity(0.28)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showSidePanel = false
                    }
                }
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
                                    showSidePanel = false
                                    switchToEpisode(at: idx)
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
                                    selectAudio(stream)
                                } label: {
                                    HStack {
                                        Text(stream.readableLabel).font(.subheadline).foregroundStyle(.white)
                                        Spacer()
                                        if selectedAudioEmbyIndex == stream.index {
                                            Image(systemName: "checkmark").foregroundStyle(AppTheme.accent)
                                        }
                                    }
                                    .padding(10)
                                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                                }
                            }

                            Text("字幕（换集自动沿用语言）").font(.caption).foregroundStyle(.secondary).padding(.top, 6)
                            Button {
                                disableSubtitles()
                            } label: {
                                HStack {
                                    Text("关闭字幕").font(.subheadline).foregroundStyle(.white)
                                    Spacer()
                                    if selectedSubtitleEmbyIndex == nil {
                                        Image(systemName: "checkmark").foregroundStyle(AppTheme.accent)
                                    }
                                }
                                .padding(10)
                                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                            }

                            ForEach(activeMediaSource?.subtitleStreams ?? []) { stream in
                                Button {
                                    selectSubtitle(stream)
                                } label: {
                                    HStack {
                                        Text(stream.readableLabel).font(.subheadline).foregroundStyle(.white)
                                        if stream.isExternal == true {
                                            Text("外挂")
                                                .font(.system(size: 10, weight: .bold))
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 2)
                                                .background(AppTheme.accent.opacity(0.65), in: Capsule())
                                        }
                                        Spacer()
                                        if selectedSubtitleEmbyIndex == stream.index {
                                            Image(systemName: "checkmark").foregroundStyle(AppTheme.accent)
                                        }
                                    }
                                    .padding(10)
                                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                                }
                            }

                            if (activeMediaSource?.subtitleStreams ?? []).isEmpty {
                                Text("当前片源未包含独立字幕轨（国产影片通常已在画面中内嵌硬字幕）")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .padding(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                            }

                            VStack(alignment: .leading, spacing: 10) {
                                Text("字幕样式与时间微调").font(.caption).foregroundStyle(.secondary).padding(.top, 6)
                                HStack {
                                    Text("字号：\(String(format: "%.1fx", appState.subtitleScale))").font(.caption)
                                    Spacer()
                                    Slider(value: $appState.subtitleScale, in: 0.6...1.8, step: 0.1) { _ in
                                        appState.persistState()
                                    }
                                    .frame(width: 150)
                                    .tint(AppTheme.accent)
                                    .onChange(of: appState.subtitleScale) { val in
                                        controller.setSubtitleAppearance(scale: val, delay: subtitleDelay, bottomPos: appState.subtitleBottomPos)
                                    }
                                }
                                HStack {
                                    Text("位置：\(appState.subtitleBottomPos)%").font(.caption)
                                    Spacer()
                                    Slider(
                                        value: Binding(
                                            get: { Double(appState.subtitleBottomPos) },
                                            set: { val in
                                                appState.subtitleBottomPos = Int(val.rounded())
                                                controller.setSubtitleAppearance(scale: appState.subtitleScale, delay: subtitleDelay, bottomPos: appState.subtitleBottomPos)
                                            }
                                        ),
                                        in: 75...100,
                                        step: 1
                                    ) { _ in appState.persistState() }
                                    .frame(width: 150)
                                    .tint(AppTheme.accent)
                                }
                                HStack {
                                    Text("延迟：\(String(format: "%+.1fs", subtitleDelay))").font(.caption)
                                    Spacer()
                                    Slider(value: $subtitleDelay, in: -5.0...5.0, step: 0.5)
                                        .frame(width: 150)
                                        .tint(AppTheme.accent)
                                        .onChange(of: subtitleDelay) { val in
                                            controller.setSubtitleAppearance(scale: appState.subtitleScale, delay: val, bottomPos: appState.subtitleBottomPos)
                                        }
                                }
                            }
                            .foregroundStyle(.white)
                            .padding(12)
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                        }

                    case .display:
                        VStack(alignment: .leading, spacing: 16) {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Label("屏幕亮度", systemImage: "sun.max.fill")
                                        .font(.subheadline.weight(.semibold))
                                    Spacer()
                                    Text("\(Int(round(brightnessValue * 100)))%")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Slider(
                                    value: Binding(
                                        get: { brightnessValue },
                                        set: { val in
                                            brightnessValue = val
                                            UIScreen.main.brightness = CGFloat(val)
                                        }
                                    ),
                                    in: 0.05...1.0
                                )
                                .tint(AppTheme.accent)
                            }
                            .padding(12)
                            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))

                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Label("媒体音量", systemImage: "speaker.wave.2.fill")
                                        .font(.subheadline.weight(.semibold))
                                    Spacer()
                                    Text("\(Int(round(volumeValue * 100)))%")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Slider(
                                    value: Binding(
                                        get: { volumeValue },
                                        set: { val in
                                            volumeValue = val
                                            volumeAdjuster.setVolume(Float(val))
                                        }
                                    ),
                                    in: 0.0...1.0
                                )
                                .tint(AppTheme.accent)
                            }
                            .padding(12)
                            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))

                            VStack(alignment: .leading, spacing: 10) {
                                Text("画面填充比例").font(.subheadline.weight(.semibold))
                                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                                    ForEach(VideoAspectMode.allCases) { mode in
                                        let active = controller.aspectMode == mode
                                        Button {
                                            controller.setAspectMode(mode)
                                        } label: {
                                            Label(mode.rawValue, systemImage: mode.systemImage)
                                                .font(.caption.weight(.semibold))
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 10)
                                                .foregroundStyle(active ? .white : .white.opacity(0.85))
                                                .background(active ? AppTheme.accent : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                Text("提示：铺满屏幕可消除黑边且不裁切画面；等比裁满会按原比例放大填满。")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }

                            VStack(alignment: .leading, spacing: 10) {
                                Text("自定义跳过片头 / 片尾（本剧记忆）").font(.subheadline.weight(.semibold))
                                HStack(spacing: 6) {
                                    Text("片头").font(.caption).foregroundStyle(.secondary).frame(width: 30, alignment: .leading)
                                    ForEach([0, 60, 90, 120], id: \.self) { sec in
                                        let active = Int(currentSeriesSkipConfig.introSeconds) == sec
                                        Button(sec == 0 ? "关闭" : "\(sec)秒") {
                                            var cfg = currentSeriesSkipConfig
                                            cfg.introSeconds = Double(sec)
                                            appState.saveSeriesSkipConfig(cfg, forSeriesKey: currentSeriesSkipKey)
                                        }
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 6)
                                        .background(active ? AppTheme.accent : Color.white.opacity(0.10), in: Capsule())
                                        .buttonStyle(.plain)
                                    }
                                    Button("当前") {
                                        var cfg = currentSeriesSkipConfig
                                        cfg.introSeconds = max(10, controller.currentTime.rounded())
                                        appState.saveSeriesSkipConfig(cfg, forSeriesKey: currentSeriesSkipKey)
                                        showTransientHint("已设片头为 \(Int(cfg.introSeconds)) 秒")
                                    }
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 6)
                                    .background(Color.white.opacity(0.14), in: Capsule())
                                    .buttonStyle(.plain)
                                }

                                HStack(spacing: 6) {
                                    Text("片尾").font(.caption).foregroundStyle(.secondary).frame(width: 30, alignment: .leading)
                                    ForEach([0, 90, 120, 180], id: \.self) { sec in
                                        let active = Int(currentSeriesSkipConfig.outroSeconds) == sec
                                        Button(sec == 0 ? "关闭" : "\(sec)秒") {
                                            var cfg = currentSeriesSkipConfig
                                            cfg.outroSeconds = Double(sec)
                                            appState.saveSeriesSkipConfig(cfg, forSeriesKey: currentSeriesSkipKey)
                                        }
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 6)
                                        .background(active ? AppTheme.accent : Color.white.opacity(0.10), in: Capsule())
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .padding(12)
                            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))

                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text("当前解码信息").font(.caption).foregroundStyle(.secondary)
                                    Spacer()
                                    if controller.activeEngine == .mpvKit {
                                        Button(controller.isHardwareDecodeEnabled ? "切软解" : "切硬解") {
                                            controller.toggleHardwareDecoding()
                                            showTransientHint(controller.isHardwareDecodeEnabled ? "已切回 VideoToolbox 硬解" : "已切换为 FFmpeg 软解")
                                        }
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 4)
                                        .background(Color.white.opacity(0.14), in: Capsule())
                                        .buttonStyle(.plain)
                                    }
                                }
                                Text(controller.decodedVideoSummary ?? (statusBanner ?? "等待起播"))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.9))

                                if controller.activeEngine == .mpvKit {
                                    HStack(spacing: 6) {
                                        Text("渲染模式").font(.caption2).foregroundStyle(.secondary)
                                        Spacer()
                                        ForEach(MPVRenderBackend.allCases) { backend in
                                            let active = controller.activeRenderBackend == backend
                                            Button(backend == .metal ? "Metal 高清" : "OpenGL 防黑屏") {
                                                appState.preferredRenderBackend = backend
                                                appState.persistState()
                                                controller.setPreferredRenderBackend(backend)
                                                showTransientHint("已切至 \(backend.shortLabel) 渲染，正在恢复画面...")
                                            }
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 9)
                                            .padding(.vertical, 4)
                                            .background(active ? AppTheme.accent : Color.white.opacity(0.12), in: Capsule())
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }

                                HStack(spacing: 6) {
                                    Text("传输加速").font(.caption2).foregroundStyle(.secondary)
                                    Spacer()
                                    ForEach([(0, "直连"), (4, "4线"), (10, "10线"), (14, "14线")], id: \.0) { threads, label in
                                        let active = appState.streamConcurrency == threads
                                        Button(label) {
                                            appState.streamConcurrency = threads
                                            appState.preferLocalCacheProxy = threads > 0
                                            appState.persistState()
                                            bypassProxyForCurrentItem = (threads == 0)
                                            showTransientHint(threads == 0 ? "已切单线直连（下集/重播生效）" : "已切 \(threads) 并发 2MB 预加载")
                                        }
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(active ? AppTheme.accent : Color.white.opacity(0.12), in: Capsule())
                                        .buttonStyle(.plain)
                                    }
                                }

                                Text("预加载缓冲：已预载 \(Int(combinedBufferedSeconds.rounded())) 秒\(liveNetworkSpeedText.isEmpty ? "" : " · \(liveNetworkSpeedText)")")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.78))

                                if !controller.recentMPVWarnings.isEmpty {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("底层渲染诊断").font(.caption2).foregroundStyle(.yellow)
                                        ForEach(Array(controller.recentMPVWarnings.suffix(3).enumerated()), id: \.offset) { _, line in
                                            Text(line)
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.white.opacity(0.72))
                                                .lineLimit(2)
                                        }
                                    }
                                    .padding(8)
                                    .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                                }

                                Text("手势提示：左半屏上下滑调亮度 · 右半屏上下滑调音量 · 长按 0.5 秒倍速")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(12)
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .foregroundStyle(.white)

                    case .danmaku:
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text(danmakuStatusText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                Spacer()
                                Button("手动匹配") {
                                    showDanmakuMatchSheet = true
                                }
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }

                            if danmakuQuickSources.count > 1 {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("快速切换弹幕平台源").font(.caption2).foregroundStyle(.secondary)
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 6) {
                                            ForEach(danmakuQuickSources.prefix(5)) { cand in
                                                let badge = DanmakuPlatformHelper.platformBadge(for: cand.animeTitle, typeDescription: cand.typeDescription) ?? cand.animeTitle
                                                let active = cand.animeId == activeDanmakuAnimeId
                                                Button(badge) {
                                                    Task { await switchDanmakuCandidate(cand) }
                                                }
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 5)
                                                .background(active ? AppTheme.accent : Color.white.opacity(0.12), in: Capsule())
                                                .foregroundStyle(.white)
                                                .buttonStyle(.plain)
                                            }
                                        }
                                    }
                                }
                            }

                            Toggle("显示弹幕", isOn: $appState.danmakuStyle.enabled)
                            Toggle("合并重复", isOn: $appState.danmakuStyle.mergeDuplicates)
                            Toggle("屏蔽顶部", isOn: $appState.danmakuStyle.hideTop)
                            Toggle("屏蔽底部", isOn: $appState.danmakuStyle.hideBottom)
                            Toggle("屏蔽彩色", isOn: $appState.danmakuStyle.hideColor)

                            VStack(alignment: .leading, spacing: 6) {
                                Text("显示区域：\(DanmakuPlatformHelper.areaPresetTitle(for: appState.danmakuStyle.areaRatio))")
                                    .font(.caption)
                                HStack(spacing: 6) {
                                    ForEach([(0.25, "1/4"), (0.50, "半屏"), (0.75, "3/4"), (1.0, "全屏")], id: \.0) { ratio, label in
                                        let active = abs(appState.danmakuStyle.areaRatio - ratio) < 0.08
                                        Button(label) {
                                            appState.danmakuStyle.areaRatio = ratio
                                            appState.persistState()
                                        }
                                        .font(.caption2.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 6)
                                        .background(active ? AppTheme.accent : Color.white.opacity(0.10), in: Capsule())
                                        .foregroundStyle(.white)
                                        .buttonStyle(.plain)
                                    }
                                }
                            }

                            Text("不透明度：\(Int(appState.danmakuStyle.opacity * 100))%").font(.caption)
                            Slider(value: $appState.danmakuStyle.opacity, in: 0.1...1.0, step: 0.05)
                            Text("字号缩放：\(String(format: "%.1fx", appState.danmakuStyle.fontScale))").font(.caption)
                            Slider(value: $appState.danmakuStyle.fontScale, in: 0.5...2.0, step: 0.1)
                            Text("滚动速度：\(appState.danmakuStyle.speedStep) / 5").font(.caption)
                            Slider(
                                value: Binding(
                                    get: { Double(appState.danmakuStyle.speedStep) },
                                    set: { appState.danmakuStyle.speedStep = Int($0.rounded()) }
                                ),
                                in: 1...5,
                                step: 1
                            )
                            Text("时间偏移：\(String(format: "%+.1fs", appState.danmakuStyle.timeOffsetSeconds))").font(.caption)
                            Slider(value: $appState.danmakuStyle.timeOffsetSeconds, in: -10...10, step: 0.5)

                            // Inline blocked words right inside the player drawer
                            VStack(alignment: .leading, spacing: 6) {
                                Text("快捷屏蔽词（防剧透/刷屏）").font(.caption).foregroundStyle(.secondary)
                                HStack(spacing: 6) {
                                    TextField("输入屏蔽词...", text: $newBlockedWordInput)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.caption)
                                        .submitLabel(.done)
                                        .onSubmit { addInlineBlockedWord() }
                                    Button("屏蔽") { addInlineBlockedWord() }
                                        .font(.caption.weight(.semibold))
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                        .disabled(newBlockedWordInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                }
                                if !appState.danmakuStyle.blockedWords.isEmpty {
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 6) {
                                            ForEach(appState.danmakuStyle.blockedWords, id: \.self) { word in
                                                HStack(spacing: 4) {
                                                    Text(word).font(.caption2)
                                                    Button {
                                                        appState.danmakuStyle.blockedWords.removeAll { $0 == word }
                                                        appState.persistState()
                                                    } label: {
                                                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                                                    }
                                                }
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 4)
                                                .background(Color.white.opacity(0.14), in: Capsule())
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .foregroundStyle(.white)
                        .onChange(of: appState.danmakuStyle) { _ in appState.persistState() }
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
        errorMessage = nil
        hasAutoSkippedIntro = false
        hasAutoSkippedOutro = false
        subtitleDelay = 0.0
        statusBanner = "正在解析播放地址与音轨..."
        startClockAndBatteryLoop()

        if appState.isDemoMode {
            availableMediaSources = item.mediaSources ?? []
            activeMediaSource = availableMediaSources.first(where: { $0.id == overrideMediaSourceId })
                ?? MediaSource.bestQuality(in: availableMediaSources)
                ?? availableMediaSources.first
            selectedAudioEmbyIndex = activeMediaSource?.audioStreams.first?.index
            selectedSubtitleEmbyIndex = activeMediaSource?.subtitleStreams.first?.index
            statusBanner = "高清硬解 · 极速预加载 · 4K 杜比视界 HEVC"
            danmakuComments = DemoFixtures.danmakuSamples
            danmakuStatusText = "星际穿越 · \(danmakuComments.count) 条"
            currentClockText = "20:30"
            batteryPercent = 88
            controller.setDemoPreviewState(
                currentTime: overrideResumeSeconds ?? item.userData?.resumeSeconds ?? 3120,
                duration: max(item.runtimeSeconds, 10140)
            )
            overrideResumeSeconds = nil
            showControls = true
            return
        }

        // 1. Offline local playback fast-path (works even in Airplane Mode!)
        if let localFileURL = await appState.downloads.completedFileURL(for: item.id) {
            let ext = localFileURL.pathExtension.lowercased()
            let chosenEngine: ActivePlaybackEngine = (DualEngineController.isMPVAvailable && ext != "mp4" && ext != "mov")
                ? .mpvKit
                : .avPlayer
            statusBanner = "\(chosenEngine == .mpvKit ? "MPVKit 硬解" : "AVPlayer") · 本地离线"
            let offlineStart = PlaybackResumePolicy.effectiveStartSeconds(
                resumeSeconds: overrideResumeSeconds ?? item.userData?.resumeSeconds,
                duration: item.runtimeSeconds
            )
            overrideResumeSeconds = nil
            controller.load(
                url: localFileURL,
                engine: chosenEngine,
                headers: [:],
                startSeconds: offlineStart,
                initialAudioMpvId: nil,
                initialSubtitleMpvId: nil,
                externalSubtitleURL: nil,
                fallbackDuration: item.runtimeSeconds
            )
            updateNowPlayingInfo()
            startBackgroundLoops()
            scheduleAutoHideControls()
            await loadDanmakuIfConfigured(for: item)
            return
        }

        guard let server = appState.activeServer, let token = appState.activeToken else { return }

        do {
            let info = try await appState.client.fetchPlaybackInfo(profile: server, token: token, itemId: item.id)
            availableMediaSources = info.mediaSources
            let preferredId = overrideMediaSourceId ?? request.preferredMediaSourceId
            guard let source = info.mediaSources.first(where: { $0.id == preferredId })
                ?? MediaSource.bestQuality(in: info.mediaSources)
                ?? info.mediaSources.first else {
                errorMessage = "未找到可播放的媒体源"
                return
            }
            activeMediaSource = source
            playSessionId = info.playSessionId
            introWindow = ChapterNavigator.detectIntroWindow(chapters: item.chapters, duration: item.runtimeSeconds)

            // Resolve dual engine (MKV/HDR/EAC3 -> MPVKit, native MP4 -> AVPlayer)
            let chosenEngine = PlaybackRouter.resolveEngine(
                preference: appState.preferredEngine,
                source: source,
                mpvAvailable: DualEngineController.isMPVAvailable
            )

            // Inherit cross-episode audio & subtitle language preference.
            // If the film's audio is non-Chinese (English / Japanese / Spanish / etc.), ALWAYS auto-enable Chinese subtitles
            // so turning off subtitles once on a domestic hardsub movie never silences foreign films!
            let previewAudio = TrackPreferenceMatcher.selectInitialTracks(
                from: source,
                preferredAudioLanguage: appState.preferredAudioLanguage,
                preferredSubtitleLanguage: nil,
                subtitlesDisabled: true
            )
            let chosenAudioStream = source.audioStreams.first(where: { $0.index == previewAudio.audioEmbyIndex })
            let effectiveSubtitlesDisabled = appState.subtitlesDisabled && TrackPreferenceMatcher.isChineseAudio(chosenAudioStream)

            let tracks = TrackPreferenceMatcher.selectInitialTracks(
                from: source,
                preferredAudioLanguage: appState.preferredAudioLanguage,
                preferredSubtitleLanguage: appState.preferredSubtitleLanguage,
                subtitlesDisabled: effectiveSubtitlesDisabled
            )
            selectedAudioEmbyIndex = tracks.audioEmbyIndex
            selectedSubtitleEmbyIndex = tracks.subtitleEmbyIndex

            guard let upstreamURL = EmbyClient.directStreamURL(baseURL: server.activeBaseURL, itemId: item.id, mediaSource: source) else {
                errorMessage = "无法构造视频流地址"
                return
            }

            // Pre-download external subtitle locally in parallel with proxy stream registration
            // so libmpv mounts a reliable local POSIX file path (zero Cloudflare/TLS/token failures!)
            let shouldUseProxy = appState.preferLocalCacheProxy && appState.streamConcurrency > 0 && !bypassProxyForCurrentItem
            async let externalSubLocalTask: URL? = {
                guard let extStream = tracks.externalSubtitle else { return nil }
                return await downloadExternalSubtitleLocally(stream: extStream, server: server, token: token, source: source)
            }()
            async let proxyRegistrationTask: URL? = {
                guard shouldUseProxy else { return nil }
                return await appState.streamProxy.registerStream(
                    upstreamURL: upstreamURL,
                    serverBaseURL: server.activeBaseURL,
                    token: token,
                    fileExtension: source.container
                )
            }()

            let (externalSubURL, registeredProxyURL) = await (externalSubLocalTask, proxyRegistrationTask)

            let playURL: URL
            let modeLabel: String
            if let proxyURL = registeredProxyURL {
                playURL = proxyURL
                modeLabel = "\(appState.streamConcurrency)并发预加载"
            } else {
                playURL = upstreamURL
                modeLabel = "单线直连"
            }

            let specs = source.specBadges.prefix(3).joined(separator: " ")
            statusBanner = "\(chosenEngine == .mpvKit ? "MPVKit 硬解" : "AVPlayer") · \(modeLabel) · \(specs)"

            var headers: [String: String] = ["User-Agent": "\(EmbyClient.clientName)/\(EmbyClient.clientVersion)"]
            if let policy = OriginTokenPolicy(serverBaseURL: server.activeBaseURL, token: token),
               policy.shouldAttachToken(for: playURL) {
                headers["X-Emby-Token"] = token
            }

            let stateRef = appState
            let boundItemId = item.id
            controller.onPlaybackEnded = { [weak stateRef] in
                guard currentItem.id == boundItemId else { return }
                if hasNextEpisode {
                    playNextEpisode()
                } else {
                    stateRef?.showToast("本片已播放完毕")
                }
            }
            controller.onLoadFailed = { reason in
                guard currentItem.id == boundItemId else { return }
                if !bypassProxyForCurrentItem && !hasAutoRetriedDirect && appState.preferLocalCacheProxy {
                    hasAutoRetriedDirect = true
                    bypassProxyForCurrentItem = true
                    overrideResumeSeconds = controller.currentTime
                    showTransientHint("代理通道受阻，已自动切换直连")
                    Task { await startPlayback(for: currentItem) }
                } else {
                    errorMessage = reason
                }
            }

            let expectedDuration = max(item.runtimeSeconds, Double(source.runTimeTicks ?? 0) / 10_000_000.0)
            let resumeStart: Double
            if let explicitResume = overrideResumeSeconds {
                resumeStart = max(0, explicitResume)
            } else {
                resumeStart = PlaybackResumePolicy.effectiveStartSeconds(
                    resumeSeconds: item.userData?.resumeSeconds,
                    duration: expectedDuration
                )
            }
            overrideResumeSeconds = nil
            controller.setSubtitleAppearance(
                scale: appState.subtitleScale,
                delay: subtitleDelay,
                bottomPos: appState.subtitleBottomPos
            )
            proxyBufferedSeconds = 0
            controller.load(
                url: playURL,
                engine: chosenEngine,
                headers: headers,
                startSeconds: resumeStart,
                initialAudioMpvId: tracks.audioMpvId,
                initialSubtitleMpvId: tracks.subtitleMpvId,
                externalSubtitleURL: externalSubURL,
                allowAutoSubtitle: source.subtitleStreams.isEmpty && !effectiveSubtitlesDisabled,
                fallbackDuration: expectedDuration
            )
            startStartupWatchdog(initialPos: resumeStart, usedProxy: shouldUseProxy)

            updateNowPlayingInfo()

            await appState.client.reportPlaybackStart(
                profile: server,
                token: token,
                itemId: item.id,
                mediaSourceId: source.id,
                playSessionId: playSessionId,
                positionSeconds: resumeStart
            )
            startBackgroundLoops()
            scheduleAutoHideControls()
            await loadDanmakuIfConfigured(for: item)
        } catch is CancellationError {
            return
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            return
        } catch {
            if !Task.isCancelled {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func selectAudio(_ stream: MediaStream) {
        selectedAudioEmbyIndex = stream.index
        appState.preferredAudioLanguage = stream.language
        appState.persistState()
        let mpvId = activeMediaSource.flatMap { TrackPreferenceMatcher.mpvAudioId(forEmbyIndex: stream.index, in: $0) }
        controller.selectAudioTrack(mpvId: mpvId, languageCode: stream.language)
    }

    private func selectSubtitle(_ stream: MediaStream) {
        selectedSubtitleEmbyIndex = stream.index
        appState.subtitlesDisabled = false
        appState.preferredSubtitleLanguage = TrackPreferenceMatcher.canonicalLanguage(stream.language) ?? stream.language
        appState.persistState()

        if stream.isExternal == true,
           let server = appState.activeServer,
           let token = appState.activeToken,
           let source = activeMediaSource {
            showTransientHint("正在加载外挂字幕...")
            Task {
                if let localURL = await downloadExternalSubtitleLocally(stream: stream, server: server, token: token, source: source) {
                    controller.selectSubtitleTrack(mpvId: nil, externalURL: localURL, languageCode: stream.language)
                    showTransientHint("已切换字幕：\(stream.readableLabel)")
                } else if let remoteURL = EmbyClient.subtitleURL(baseURL: server.activeBaseURL, itemId: currentItem.id, mediaSourceId: source.id, stream: stream) {
                    controller.selectSubtitleTrack(mpvId: nil, externalURL: remoteURL, languageCode: stream.language)
                } else {
                    showTransientHint("外挂字幕加载失败")
                }
            }
        } else {
            let mpvId = activeMediaSource.flatMap { TrackPreferenceMatcher.mpvInternalSubtitleId(forEmbyIndex: stream.index, in: $0) }
            controller.selectSubtitleTrack(mpvId: mpvId, externalURL: nil, languageCode: stream.language)
        }
    }

    /// Downloads an external Emby subtitle (`.ass`/`.srt`/`.vtt`) via iOS `URLSession` into a local temp file
    /// so `libmpv` mounts it via clean POSIX path with zero Cloudflare TLS / auth header / encoding failures.
    private func downloadExternalSubtitleLocally(
        stream: MediaStream,
        server: ServerProfile,
        token: String,
        source: MediaSource
    ) async -> URL? {
        guard let remoteURL = EmbyClient.subtitleURL(
            baseURL: server.activeBaseURL,
            itemId: currentItem.id,
            mediaSourceId: source.id,
            stream: stream
        ) else { return nil }

        let rawCodec = (stream.codec ?? "").lowercased()
        let ext: String
        switch rawCodec {
        case "ass", "ssa": ext = rawCodec
        case "vtt", "webvtt": ext = "vtt"
        default: ext = "srt"
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("embyflow_subs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safeItemId = currentItem.id.replacingOccurrences(of: "/", with: "_")
        let localFile = dir.appendingPathComponent("\(safeItemId)_\(stream.index).\(ext)")

        if let attrs = try? FileManager.default.attributesOfItem(atPath: localFile.path),
           let size = attrs[.size] as? NSNumber, size.intValue > 32 {
            return localFile
        }

        var req = URLRequest(url: remoteURL)
        req.timeoutInterval = 15
        req.setValue("\(EmbyClient.clientName)/\(EmbyClient.clientVersion)", forHTTPHeaderField: "User-Agent")
        if let policy = OriginTokenPolicy(serverBaseURL: server.activeBaseURL, token: token),
           policy.shouldAttachToken(for: remoteURL) {
            req.setValue(token, forHTTPHeaderField: "X-Emby-Token")
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  !data.isEmpty else {
                return remoteURL
            }
            try data.write(to: localFile, options: .atomic)
            return localFile
        } catch {
            await DiagnosticHub.shared.log(.warn, category: "Subtitle", "外挂字幕下载回退直链：\(error.localizedDescription)")
            return remoteURL
        }
    }

    private func disableSubtitles() {
        selectedSubtitleEmbyIndex = nil
        appState.subtitlesDisabled = true
        appState.persistState()
        controller.selectSubtitleTrack(mpvId: nil, externalURL: nil, languageCode: nil)
    }

    private func startBackgroundLoops() {
        reportTask?.cancel()
        reportTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled else { break }
                await reportProgress(force: false)
            }
        }

        telemetryTask?.cancel()
        telemetryTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { break }
                updateNowPlayingInfo()

                // Compute real preloaded seconds from our local 96 MB Multi-TCP RAM cache!
                let aheadBytes = await appState.streamProxy.bufferedAheadBytes()
                if aheadBytes > 0 {
                    let estBytesPerSec: Double
                    if let sz = activeMediaSource?.size, sz > 0, controller.duration > 60 {
                        estBytesPerSec = max(250_000, Double(sz) / controller.duration)
                    } else if let br = activeMediaSource?.bitrate, br > 0 {
                        estBytesPerSec = max(250_000, Double(br) / 8.0)
                    } else {
                        estBytesPerSec = 2_000_000 // ~16 Mbps default estimate
                    }
                    proxyBufferedSeconds = Double(aheadBytes) / estBytesPerSec
                } else {
                    proxyBufferedSeconds = 0
                }

                let mpvSpeed = controller.cacheSpeedBytesPerSec
                let proxySpeed = await appState.streamProxy.currentBytesPerSecond()
                let bps = max(mpvSpeed, proxySpeed)
                liveNetworkSpeedText = bps > 512 ? EmbyFormatter.speed(bytesPerSecond: bps) : ""

                if controller.isBuffering {
                    bufferingElapsedSeconds += 1
                } else {
                    bufferingElapsedSeconds = 0
                }
                let audioLabel = activeMediaSource?.audioStreams.first(where: { $0.index == selectedAudioEmbyIndex })?.readableLabel ?? "-"
                let subLabel = activeMediaSource?.subtitleStreams.first(where: { $0.index == selectedSubtitleEmbyIndex })?.readableLabel ?? "关"
                let engineName = controller.activeEngine.rawValue
                let title = playerTitle
                let playing = controller.isPlaying
                let pos = controller.currentTime
                let dur = controller.duration
                let buf = controller.bufferedSeconds
                let rate = controller.playbackRate
                let dmCount = danmakuComments.count
                await DiagnosticHub.shared.updatePlayer {
                    $0.engineName = engineName
                    $0.itemTitle = title
                    $0.isPlaying = playing
                    $0.positionSeconds = pos
                    $0.durationSeconds = dur
                    $0.bufferedSeconds = buf
                    $0.playbackRate = rate
                    $0.audioTrack = audioLabel
                    $0.subtitleTrack = subLabel
                    $0.danmakuCount = dmCount
                }
            }
        }
    }

    private func reportProgress(force: Bool) async {
        guard let server = appState.activeServer,
              let token = appState.activeToken,
              let source = activeMediaSource else { return }
        if !force && !controller.isPlaying { return }
        await appState.client.reportPlaybackProgress(
            profile: server,
            token: token,
            itemId: currentItem.id,
            mediaSourceId: source.id,
            playSessionId: playSessionId,
            positionSeconds: controller.currentTime,
            isPaused: !controller.isPlaying
        )
    }

    private func loadDanmakuIfConfigured(for item: MediaItem) async {
        let api = appState.danmakuAPIURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !api.isEmpty else {
            danmakuComments = []
            danmakuStatusText = "未配置弹幕接口"
            return
        }
        danmakuStatusText = "正在匹配弹幕..."
        let seasonKey = DanmakuSeasonMatcher.seasonKey(
            seriesId: item.seriesId,
            seasonId: item.seasonId,
            itemId: item.id
        )

        do {
            // 1. Prefer persisted season-level manual match & episode offset!
            if let pick = appState.danmakuSeasonPicks[seasonKey] {
                let episodes = try await appState.danmakuService.fetchEpisodes(apiBase: api, animeId: pick.animeId)
                if let idx = DanmakuSeasonMatcher.resolveEpisodeIndex(
                    embyEpisodeNumber: item.indexNumber,
                    offset: pick.episodeOffset,
                    totalEpisodes: episodes.count
                ) {
                    let loaded = try await appState.danmakuService.fetchComments(apiBase: api, episodeId: episodes[idx].episodeId)
                    danmakuComments = loaded
                    danmakuStatusText = "\(pick.animeTitle) · \(loaded.count) 条"
                    return
                }
            }

            // 2. Primary automatic match via POST /api/v2/match (one-shot across iQIYI / Tencent / Youku / Migu / Bilibili)
            let rawKeyword = item.seriesName ?? item.name
            let matchFileName = DanmakuSeasonMatcher.buildMatchFileName(
                title: rawKeyword,
                year: item.productionYear,
                seasonNumber: item.parentIndexNumber,
                episodeNumber: item.indexNumber,
                isEpisode: item.type == "Episode" || item.seriesId != nil
            )
            var fallbackComments: [DanmakuComment] = []
            var fallbackTitle: String?
            if let matches = try? await appState.danmakuService.autoMatch(
                apiBase: api,
                fileName: matchFileName,
                durationSeconds: item.runtimeSeconds
            ), let best = matches.first {
                let loaded = try await appState.danmakuService.fetchComments(apiBase: api, episodeId: best.episodeId)
                if loaded.count >= 80 {
                    danmakuComments = loaded
                    activeDanmakuAnimeId = best.animeId
                    let plat = DanmakuPlatformHelper.platformBadge(for: best.animeTitle, typeDescription: best.typeDescription)
                    danmakuStatusText = plat != nil
                        ? "已自动匹配（\(plat!)）：\(best.animeTitle) · \(loaded.count) 条"
                        : "已自动匹配：\(best.animeTitle) · \(loaded.count) 条"
                    // Populate alternative platform sources asynchronously in the background
                    Task {
                        let clean = DanmakuSeasonMatcher.cleanTitleForSearch(rawKeyword)
                        if let alts = try? await appState.danmakuService.searchAnime(apiBase: api, keyword: clean) {
                            danmakuQuickSources = alts
                        }
                    }
                    return
                }
                fallbackComments = loaded
                fallbackTitle = best.animeTitle
            }

            // 3. Fallback to platform-ranked title search (prefers Bilibili / iQIYI / Tencent / Youku high-density danmaku)
            let cleanKeyword = DanmakuSeasonMatcher.cleanTitleForSearch(rawKeyword)
            var results = try await appState.danmakuService.searchAnime(apiBase: api, keyword: cleanKeyword)
            if results.isEmpty, cleanKeyword != rawKeyword {
                results = try await appState.danmakuService.searchAnime(apiBase: api, keyword: rawKeyword)
            }
            if results.isEmpty, let orig = item.originalTitle, !orig.isEmpty {
                results = try await appState.danmakuService.searchAnime(apiBase: api, keyword: DanmakuSeasonMatcher.cleanTitleForSearch(orig))
            }
            danmakuQuickSources = results
            guard !results.isEmpty else {
                if !fallbackComments.isEmpty, let fallbackTitle {
                    danmakuComments = fallbackComments
                    danmakuStatusText = "已自动匹配：\(fallbackTitle) · \(fallbackComments.count) 条"
                } else {
                    danmakuComments = []
                    danmakuStatusText = "未自动匹配，可点手动匹配"
                }
                return
            }
            // Try top 3 candidates in case the first is an unreleased trailer with 0 episodes
            var matchedAnime: DanmakuAnimeSearchResult?
            var matchedEpisodes: [DanmakuEpisodeOption] = []
            for candidate in results.prefix(3) {
                let eps = (try? await appState.danmakuService.fetchEpisodes(apiBase: api, animeId: candidate.animeId)) ?? []
                if !eps.isEmpty {
                    matchedAnime = candidate
                    matchedEpisodes = eps
                    break
                }
            }
            guard let firstAnime = matchedAnime, !matchedEpisodes.isEmpty else {
                if !fallbackComments.isEmpty, let fallbackTitle {
                    danmakuComments = fallbackComments
                    danmakuStatusText = "已自动匹配：\(fallbackTitle) · \(fallbackComments.count) 条"
                } else {
                    danmakuComments = []
                    danmakuStatusText = "未找到正片弹幕，可点手动匹配"
                }
                return
            }
            let epIdx = max(0, (item.indexNumber ?? 1) - 1)
            guard epIdx < matchedEpisodes.count else {
                if !fallbackComments.isEmpty, let fallbackTitle {
                    danmakuComments = fallbackComments
                    danmakuStatusText = "已自动匹配：\(fallbackTitle) · \(fallbackComments.count) 条"
                } else {
                    danmakuComments = []
                    danmakuStatusText = "集号超出，请手动匹配"
                }
                return
            }
            let loaded = try await appState.danmakuService.fetchComments(apiBase: api, episodeId: matchedEpisodes[epIdx].episodeId)
            guard !Task.isCancelled else { return }
            if loaded.count >= fallbackComments.count {
                danmakuComments = loaded
                activeDanmakuAnimeId = firstAnime.animeId
                let plat = DanmakuPlatformHelper.platformBadge(for: firstAnime.animeTitle, typeDescription: firstAnime.typeDescription)
                danmakuStatusText = plat != nil
                    ? "已自动匹配（\(plat!)）：\(firstAnime.animeTitle) · \(loaded.count) 条"
                    : "已自动匹配：\(firstAnime.animeTitle) · \(loaded.count) 条"
            } else if let fallbackTitle {
                danmakuComments = fallbackComments
                danmakuStatusText = "已自动匹配：\(fallbackTitle) · \(fallbackComments.count) 条"
            }
        } catch {
            danmakuStatusText = "弹幕加载失败（可手动匹配）"
            await DiagnosticHub.shared.log(.warn, category: "Danmaku", "弹幕加载失败（不影响正片播放）")
        }
    }

    private func fetchManualDanmaku(episodeId: Int, title: String) async {
        let api = appState.danmakuAPIURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !api.isEmpty else { return }
        danmakuStatusText = "正在拉取弹幕..."
        do {
            let loaded = try await appState.danmakuService.fetchComments(apiBase: api, episodeId: episodeId)
            danmakuComments = loaded
            danmakuStatusText = "\(title) · \(loaded.count) 条（已记住本季）"
            appState.showToast("弹幕已匹配（\(loaded.count) 条），同季后续集自动沿用")
        } catch {
            danmakuStatusText = "拉取失败"
            appState.showToast("弹幕拉取失败")
        }
    }

    private func togglePlayPause() {
        controller.togglePlayPause()
        updateNowPlayingInfo()
        Task { await reportProgress(force: true) }
    }

    private var scrubberMarkerTimes: [Double] {
        var markers: [Double] = []
        if let intro = introWindow, intro.endSeconds > 5 {
            markers.append(intro.endSeconds)
        }
        let customSkip = currentSeriesSkipConfig
        if customSkip.introSeconds > 5 {
            markers.append(customSkip.introSeconds)
        }
        if customSkip.outroSeconds > 10 && controller.duration > customSkip.outroSeconds + 30 {
            markers.append(controller.duration - customSkip.outroSeconds)
        }
        if let chapters = currentItem.chapters {
            for ch in chapters.prefix(12) where ch.startSeconds > 10 && ch.startSeconds < controller.duration - 10 {
                markers.append(ch.startSeconds)
            }
        }
        return markers
    }

    private func addInlineBlockedWord() {
        let word = newBlockedWordInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty else { return }
        if !appState.danmakuStyle.blockedWords.contains(word) {
            appState.danmakuStyle.blockedWords.append(word)
            appState.persistState()
        }
        newBlockedWordInput = ""
    }

    private func switchDanmakuCandidate(_ candidate: DanmakuAnimeSearchResult) async {
        let api = appState.danmakuAPIURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !api.isEmpty else { return }
        danmakuStatusText = "正在切换：\(candidate.animeTitle)..."
        do {
            let eps = try await appState.danmakuService.fetchEpisodes(apiBase: api, animeId: candidate.animeId)
            let epIdx = max(0, min(max(0, eps.count - 1), (currentItem.indexNumber ?? 1) - 1))
            guard epIdx < eps.count else {
                danmakuStatusText = "该源暂无对应集数"
                return
            }
            let loaded = try await appState.danmakuService.fetchComments(apiBase: api, episodeId: eps[epIdx].episodeId)
            danmakuComments = loaded
            activeDanmakuAnimeId = candidate.animeId
            let plat = DanmakuPlatformHelper.platformBadge(for: candidate.animeTitle, typeDescription: candidate.typeDescription)
            danmakuStatusText = plat != nil
                ? "已切换（\(plat!)）：\(candidate.animeTitle) · \(loaded.count) 条"
                : "已切换：\(candidate.animeTitle) · \(loaded.count) 条"
            showTransientHint("已切弹幕源（\(loaded.count) 条）")
        } catch {
            danmakuStatusText = "切换失败，请重试"
        }
    }

    private func startNextEpisodeCountdown(seconds: Int) {
        nextEpisodeCountdownTask?.cancel()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
            nextEpisodeCountdown = seconds
        }
        nextEpisodeCountdownTask = Task {
            var remaining = seconds
            while remaining > 0 && !Task.isCancelled {
                nextEpisodeCountdown = remaining
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                remaining -= 1
            }
            guard !Task.isCancelled else { return }
            nextEpisodeCountdown = nil
            playNextEpisode()
        }
    }

    private func cancelNextEpisodeCountdown(markDismissed: Bool) {
        nextEpisodeCountdownTask?.cancel()
        nextEpisodeCountdownTask = nil
        withAnimation(.easeOut(duration: 0.2)) {
            nextEpisodeCountdown = nil
        }
        if markDismissed {
            dismissedNextCountdown = true
        }
    }

    private func requestPhoneOrientation(_ mask: UIInterfaceOrientationMask) {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
    }

    private func togglePhoneOrientation() {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        let isCurrentlyLandscape = scene.interfaceOrientation.isLandscape
        requestPhoneOrientation(isCurrentlyLandscape ? .portrait : .landscapeRight)
    }

    private func seek(by delta: Double) {
        controller.seek(to: controller.currentTime + delta)
        updateNowPlayingInfo()
    }

    private var batteryIconName: String {
        switch batteryPercent {
        case 80...100: return "battery.100"
        case 55..<80: return "battery.75"
        case 30..<55: return "battery.50"
        case 15..<30: return "battery.25"
        default: return "battery.0"
        }
    }

    private func startClockAndBatteryLoop() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        clockTask?.cancel()
        clockTask = Task {
            let fmt = DateFormatter()
            fmt.dateFormat = "HH:mm"
            while !Task.isCancelled {
                currentClockText = fmt.string(from: Date())
                let level = UIDevice.current.batteryLevel
                batteryPercent = level >= 0 ? Int(round(level * 100)) : 100
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
    }

    private func setSleepTimer(minutes: Int?, afterEpisode: Bool) {
        sleepTimerTask?.cancel()
        sleepAfterCurrentEpisode = afterEpisode
        sleepTimerRemainingMinutes = minutes

        if afterEpisode {
            showTransientHint("已设定：播完本集后自动暂停")
            return
        }
        guard let minutes, minutes > 0 else {
            showTransientHint("已关闭定时暂停")
            return
        }
        showTransientHint("已设定：\(minutes) 分钟后自动暂停")
        sleepTimerTask = Task {
            var remaining = minutes
            while remaining > 0 && !Task.isCancelled {
                sleepTimerRemainingMinutes = remaining
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                remaining -= 1
            }
            guard !Task.isCancelled else { return }
            sleepTimerRemainingMinutes = nil
            if controller.isPlaying {
                controller.togglePlayPause()
                showControls = true
                showTransientHint("定时已到，已自动暂停")
            }
        }
    }

    private func playNextEpisode() {
        if sleepAfterCurrentEpisode {
            sleepAfterCurrentEpisode = false
            if controller.isPlaying { controller.togglePlayPause() }
            showControls = true
            showTransientHint("本集已播完，已按定时暂停")
            return
        }
        guard hasNextEpisode else { return }
        switchToEpisode(at: queueIndex + 1)
    }

    /// Unified episode transition used by BOTH "下一集" and the "选集" drawer:
    /// snapshots previous episode for stop-reporting and clears per-episode source overrides.
    private func switchToEpisode(at targetIndex: Int) {
        guard targetIndex >= 0, targetIndex < request.queue.count, targetIndex != queueIndex else { return }
        let prevItemId = currentItem.id
        let prevSourceId = activeMediaSource?.id
        let prevSessionId = playSessionId
        let prevPos = controller.currentTime
        if let server = appState.activeServer, let token = appState.activeToken, let prevSourceId {
            Task {
                await appState.client.reportPlaybackStopped(
                    profile: server,
                    token: token,
                    itemId: prevItemId,
                    mediaSourceId: prevSourceId,
                    playSessionId: prevSessionId,
                    positionSeconds: prevPos
                )
            }
        }
        appState.recordWatchHistory(item: currentItem, positionSeconds: prevPos, durationSeconds: controller.duration)
        let nextItem = request.queue[targetIndex]
        cancelNextEpisodeCountdown(markDismissed: false)
        startupWatchdogTask?.cancel()
        // Immediately stop the outgoing 100%-finished episode & zero the scrubber before async PlaybackInfo fetch!
        controller.prepareForEpisodeSwitch(nextDuration: nextItem.runtimeSeconds)
        proxyBufferedSeconds = 0
        scrubberPreviewTime = nil
        seekPreviewHUD = nil
        hasAutoSkippedIntro = false
        hasAutoSkippedOutro = false
        dismissedNextCountdown = false
        bypassProxyForCurrentItem = false
        hasAutoRetriedDirect = false
        overrideMediaSourceId = nil
        overrideResumeSeconds = nil
        danmakuComments = []
        danmakuQuickSources = []
        activeDanmakuAnimeId = nil
        queueIndex = targetIndex
        currentItem = nextItem
    }

    private func setupRemoteCommandCenter() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.removeTarget(nil)
        center.pauseCommand.removeTarget(nil)
        center.togglePlayPauseCommand.removeTarget(nil)
        center.skipForwardCommand.removeTarget(nil)
        center.skipBackwardCommand.removeTarget(nil)
        center.changePlaybackPositionCommand.removeTarget(nil)

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { _ in
            Task { @MainActor in
                controller.play()
                updateNowPlayingInfo()
            }
            return .success
        }
        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { _ in
            Task { @MainActor in
                controller.pause()
                updateNowPlayingInfo()
            }
            return .success
        }
        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { _ in
            Task { @MainActor in
                togglePlayPause()
            }
            return .success
        }
        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipForwardCommand.addTarget { _ in
            Task { @MainActor in seek(by: 10) }
            return .success
        }
        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.addTarget { _ in
            Task { @MainActor in seek(by: -10) }
            return .success
        }
        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let target = posEvent.positionTime
            Task { @MainActor in
                controller.seek(to: target)
                updateNowPlayingInfo()
            }
            return .success
        }
    }

    private func tearDownRemoteCommandCenter() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.removeTarget(nil)
        center.pauseCommand.removeTarget(nil)
        center.togglePlayPauseCommand.removeTarget(nil)
        center.skipForwardCommand.removeTarget(nil)
        center.skipBackwardCommand.removeTarget(nil)
        center.changePlaybackPositionCommand.removeTarget(nil)
    }

    private func setupAudioInterruptionObserver() {
        if let existing = interruptionObserver {
            NotificationCenter.default.removeObserver(existing)
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let info = notification.userInfo,
                  let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
            switch type {
            case .began:
                if controller.isPlaying {
                    wasPlayingBeforeInterruption = true
                    controller.pause()
                    updateNowPlayingInfo()
                }
            case .ended:
                let optRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let options = AVAudioSession.InterruptionOptions(rawValue: optRaw)
                if wasPlayingBeforeInterruption && options.contains(.shouldResume) {
                    wasPlayingBeforeInterruption = false
                    controller.play()
                    updateNowPlayingInfo()
                } else {
                    wasPlayingBeforeInterruption = false
                }
            @unknown default:
                break
            }
        }
    }

    private func updateNowPlayingInfo() {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: playerTitle,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: controller.currentTime,
            MPMediaItemPropertyPlaybackDuration: controller.duration,
            MPNowPlayingInfoPropertyPlaybackRate: controller.isPlaying ? controller.playbackRate : 0.0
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
            positionSeconds: controller.currentTime
        )
    }

    private func closePlayer() {
        cleanupPlayback()
        dismiss()
    }

    private func startStartupWatchdog(initialPos: Double, usedProxy: Bool) {
        startupWatchdogTask?.cancel()
        guard usedProxy, !hasAutoRetriedDirect else { return }
        startupWatchdogTask = Task {
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            guard !Task.isCancelled else { return }
            let aheadBytes = await appState.streamProxy.bufferedAheadBytes()
            let stillStuck = controller.isBuffering && abs(controller.currentTime - initialPos) < 0.5 && errorMessage == nil && aheadBytes == 0
            if stillStuck {
                hasAutoRetriedDirect = true
                bypassProxyForCurrentItem = true
                overrideResumeSeconds = initialPos
                showTransientHint("代理通道无响应，已自动切换直连")
                await startPlayback(for: currentItem)
            }
        }
    }

    private func cleanupPlayback() {
        UIApplication.shared.isIdleTimerDisabled = false
        if didAutoRotateLandscape && UIDevice.current.userInterfaceIdiom == .phone {
            didAutoRotateLandscape = false
            requestPhoneOrientation(.portrait)
        }
        cancelNextEpisodeCountdown(markDismissed: false)
        startupWatchdogTask?.cancel()
        tearDownRemoteCommandCenter()
        if let obs = interruptionObserver {
            NotificationCenter.default.removeObserver(obs)
            interruptionObserver = nil
        }
        autoHideTask?.cancel()
        reportTask?.cancel()
        telemetryTask?.cancel()
        clockTask?.cancel()
        sleepTimerTask?.cancel()
        if !appState.isDemoMode && controller.currentTime > 3 {
            appState.recordWatchHistory(item: currentItem, positionSeconds: controller.currentTime, durationSeconds: controller.duration)
        }
        controller.shutdown()
        Task { await reportStop() }
        appState.notifyPlaybackFinished()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }
}

/// Native UIKit multi-gesture layer for the video player.
/// Strictly separates single-tap (controls), double-tap (seek/pause), 0.5s long-press (2.0x speed),
/// axis-locked pan (seek / left brightness / right volume), and pinch (aspect mode) with zero conflicts.
private struct PlayerGestureOverlay: UIViewRepresentable {
    let isLocked: Bool
    let onSingleTap: () -> Void
    let onDoubleTap: (CGFloat) -> Void
    let onLongPressChanged: (Bool) -> Void
    let onHorizontalPanChanged: (CGFloat) -> Void
    let onHorizontalPanEnded: (CGFloat) -> Void
    let onVerticalPanChanged: (Bool, CGFloat) -> Void
    let onVerticalPanEnded: () -> Void
    let onPinchEnded: (CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isMultipleTouchEnabled = true

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2

        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)

        let longPress = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        longPress.minimumPressDuration = 0.5
        longPress.allowableMovement = 18

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.maximumNumberOfTouches = 1

        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePinch(_:)))

        view.addGestureRecognizer(doubleTap)
        view.addGestureRecognizer(singleTap)
        view.addGestureRecognizer(longPress)
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(pinch)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject {
        enum PanAxis { case undecided, horizontal, verticalLeft, verticalRight }
        var parent: PlayerGestureOverlay
        private var panAxis: PanAxis = .undecided
        private var lastPanY: CGFloat = 0

        init(parent: PlayerGestureOverlay) {
            self.parent = parent
        }

        @objc func handleSingleTap(_ gr: UITapGestureRecognizer) {
            parent.onSingleTap()
        }

        @objc func handleDoubleTap(_ gr: UITapGestureRecognizer) {
            guard !parent.isLocked, let view = gr.view else { return }
            let x = gr.location(in: view).x
            parent.onDoubleTap(x / max(1, view.bounds.width))
        }

        @objc func handleLongPress(_ gr: UILongPressGestureRecognizer) {
            guard !parent.isLocked else { return }
            switch gr.state {
            case .began:
                parent.onLongPressChanged(true)
            case .ended, .cancelled, .failed:
                parent.onLongPressChanged(false)
            default:
                break
            }
        }

        @objc func handlePan(_ gr: UIPanGestureRecognizer) {
            guard !parent.isLocked, let view = gr.view else { return }
            let translation = gr.translation(in: view)
            let width = max(1, view.bounds.width)
            let height = max(1, view.bounds.height)

            switch gr.state {
            case .began:
                panAxis = .undecided
                lastPanY = 0
            case .changed:
                if panAxis == .undecided {
                    if hypot(translation.x, translation.y) < 12 { return }
                    if abs(translation.x) > abs(translation.y) {
                        panAxis = .horizontal
                    } else {
                        let startX = gr.location(in: view).x - translation.x
                        panAxis = startX < width / 2 ? .verticalLeft : .verticalRight
                        lastPanY = translation.y
                    }
                }
                switch panAxis {
                case .horizontal:
                    parent.onHorizontalPanChanged(translation.x / width)
                case .verticalLeft:
                    let dy = translation.y - lastPanY
                    lastPanY = translation.y
                    parent.onVerticalPanChanged(true, -dy / (height * 0.65))
                case .verticalRight:
                    let dy = translation.y - lastPanY
                    lastPanY = translation.y
                    parent.onVerticalPanChanged(false, -dy / (height * 0.65))
                case .undecided:
                    break
                }
            case .ended, .cancelled, .failed:
                switch panAxis {
                case .horizontal:
                    parent.onHorizontalPanEnded(translation.x / width)
                case .verticalLeft, .verticalRight:
                    parent.onVerticalPanEnded()
                case .undecided:
                    break
                }
                panAxis = .undecided
            default:
                break
            }
        }

        @objc func handlePinch(_ gr: UIPinchGestureRecognizer) {
            guard !parent.isLocked else { return }
            if gr.state == .ended {
                parent.onPinchEnded(gr.scale)
            }
        }
    }
}

/// Bridges Apple's MPVolumeView UISlider so right-side vertical drag gestures & drawer sliders control real hardware volume.
@MainActor
private final class SystemVolumeAdjuster {
    weak var slider: UISlider?

    func currentVolume() -> Float {
        let hw = AVAudioSession.sharedInstance().outputVolume
        if hw > 0.001 || slider == nil {
            return hw
        }
        return slider?.value ?? hw
    }

    func setVolume(_ value: Float) {
        let clamped = max(0.0, min(1.0, value))
        guard let slider else { return }
        slider.value = clamped
        slider.setValue(clamped, animated: false)
        slider.sendActions(for: .valueChanged)
        slider.sendActions(for: .touchUpInside)
    }

    func adjust(by delta: Float) -> Float {
        let next = max(0.0, min(1.0, currentVolume() + delta))
        setVolume(next)
        return next
    }
}

private struct HiddenSystemVolumeBridge: UIViewRepresentable {
    let adjuster: SystemVolumeAdjuster

    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 120, height: 32))
        view.layoutIfNeeded()
        DispatchQueue.main.async {
            if let slider = view.subviews.first(where: { $0 is UISlider }) as? UISlider {
                adjuster.slider = slider
            }
        }
        return view
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {
        if adjuster.slider == nil,
           let slider = uiView.subviews.first(where: { $0 is UISlider }) as? UISlider {
            adjuster.slider = slider
        }
    }
}

/// Gracefully enables iPad Magic Keyboard shortcuts on iPadOS 17+ while maintaining full iOS/iPadOS 16.0 compatibility.
private struct PlayerKeyboardShortcutsModifier: ViewModifier {
    let onTogglePlayPause: () -> Void
    let onSeekBackward: () -> Void
    let onSeekForward: () -> Void
    let onToggleDanmaku: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content
                .onKeyPress(.space) { onTogglePlayPause(); return .handled }
                .onKeyPress(.leftArrow) { onSeekBackward(); return .handled }
                .onKeyPress(.rightArrow) { onSeekForward(); return .handled }
                .onKeyPress("d") { onToggleDanmaku(); return .handled }
        } else {
            content
        }
    }
}

/// Custom Chinese-video-app style playback scrubber:
/// - Displays translucent buffered progress bar (`bufferedEndTime`) + chapter/intro markers
/// - Previews time smoothly while dragging and commits a single precise seek on finger release!
private struct PlayerScrubberBar: View {
    let currentTime: Double
    let bufferedEndTime: Double
    let duration: Double
    let markerTimes: [Double]
    let onScrubChanged: (Double) -> Void
    let onScrubEnded: (Double) -> Void

    @State private var isDragging: Bool = false

    var body: some View {
        GeometryReader { geo in
            let safeDuration = max(1.0, duration)
            let playedRatio = min(1.0, max(0.0, currentTime / safeDuration))
            let bufferedRatio = min(1.0, max(playedRatio, bufferedEndTime / safeDuration))
            let trackHeight: CGFloat = isDragging ? 6 : 4
            let knobSize: CGFloat = isDragging ? 18 : 13

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.24))
                    .frame(height: trackHeight)

                Capsule()
                    .fill(Color.white.opacity(0.52))
                    .frame(width: max(0, geo.size.width * bufferedRatio), height: trackHeight)

                Capsule()
                    .fill(AppTheme.accent)
                    .frame(width: max(0, geo.size.width * playedRatio), height: trackHeight)

                // Chapter / Intro / Outro markers
                ForEach(Array(markerTimes.enumerated()), id: \.offset) { _, mark in
                    let markRatio = min(0.99, max(0.01, mark / safeDuration))
                    Circle()
                        .fill(Color.white.opacity(0.9))
                        .frame(width: 4, height: 4)
                        .offset(x: geo.size.width * markRatio - 2)
                }

                Circle()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.35), radius: 3)
                    .frame(width: knobSize, height: knobSize)
                    .offset(x: max(0, min(geo.size.width - knobSize, geo.size.width * playedRatio - knobSize / 2)))
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !isDragging {
                            isDragging = true
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        }
                        let ratio = min(1.0, max(0.0, Double(value.location.x / max(1, geo.size.width))))
                        onScrubChanged(ratio * safeDuration)
                    }
                    .onEnded { value in
                        let ratio = min(1.0, max(0.0, Double(value.location.x / max(1, geo.size.width))))
                        isDragging = false
                        onScrubEnded(ratio * safeDuration)
                    }
            )
        }
        .frame(height: 28)
    }
}

/// Native iOS AirPlay / Bluetooth audio route picker for casting to Apple TV / smart TVs / HomePod.
private struct AirPlayRoutePickerButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white
        picker.activeTintColor = UIColor(AppTheme.accent)
        picker.prioritizesVideoDevices = true
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
