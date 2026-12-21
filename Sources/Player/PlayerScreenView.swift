import SwiftUI
import UIKit
import AVFoundation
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
    @State private var playSessionId: String?
    @State private var introWindow: IntroWindow?
    @State private var hasAutoSkippedIntro: Bool = false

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
    @State private var showDanmakuMatchSheet: Bool = false

    @State private var gestureHint: String?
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

    private var showIntroSkipPill: Bool {
        guard let introWindow else { return false }
        return introWindow.contains(controller.currentTime)
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Hidden MPVolumeView bridge for true iOS hardware volume gesture control
            HiddenSystemVolumeBridge(adjuster: volumeAdjuster)
                .frame(width: 1, height: 1)
                .opacity(0.01)

            DualEngineSurfaceView(controller: controller)
                .ignoresSafeArea()

            DanmakuOverlayView(
                comments: danmakuComments,
                currentTime: controller.currentTime,
                isPlaying: controller.isPlaying,
                style: appState.danmakuStyle
            )
            .ignoresSafeArea()

            gestureCaptureLayer

            if controller.isBuffering && errorMessage == nil {
                ProgressView()
                    .scaleEffect(1.3)
                    .tint(.white)
                    .padding(16)
                    .background(.ultraThinMaterial, in: Circle())
            }

            if let hint = gestureHint {
                Text(hint)
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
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

            if showControls && !isLocked && !showSidePanel {
                controlsOverlay
            }

            if isLocked && showControls {
                VStack {
                    Spacer()
                    Button { isLocked = false } label: {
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
                Task { await reportProgress(force: true) }
            }
        }
        .onChange(of: controller.currentTime) { newTime in
            if appState.autoSkipIntro, !hasAutoSkippedIntro,
               let intro = introWindow, intro.contains(newTime) {
                hasAutoSkippedIntro = true
                controller.seek(to: intro.endSeconds)
                appState.showToast("已自动跳过片头")
            }
        }
        .task(id: currentItem.id) {
            await startPlayback(for: currentItem)
        }
        .onDisappear {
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

    // MARK: - Gesture Layer (3-zone double-tap, real volume/brightness, seek, 2x hold, pinch aspect)

    private var gestureCaptureLayer: some View {
        GeometryReader { geo in
            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    SpatialTapGesture(count: 2)
                        .onEnded { value in
                            guard !isLocked else { return }
                            let ratio = value.location.x / max(1, geo.size.width)
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            if ratio < 0.30 {
                                seek(by: -10)
                                showTransientHint("快退 10 秒")
                            } else if ratio > 0.70 {
                                seek(by: 10)
                                showTransientHint("快进 10 秒")
                            } else {
                                togglePlayPause()
                            }
                        }
                )
                .onTapGesture(count: 1) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showControls.toggle()
                    }
                    if showControls { scheduleAutoHideControls() }
                }
                .onLongPressGesture(minimumDuration: 0.4, pressing: { pressing in
                    guard !isLocked else { return }
                    if pressing {
                        isBoostSpeed = true
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        controller.setRate(2.0, temporary: true)
                        gestureHint = "2.0x 倍速播放中"
                    } else if isBoostSpeed {
                        isBoostSpeed = false
                        controller.setRate(controller.playbackRate, temporary: true)
                        gestureHint = nil
                    }
                }, perform: {})
                .gesture(
                    MagnificationGesture()
                        .onEnded { magnification in
                            guard !isLocked else { return }
                            let wantFill = magnification > 1.08
                            let wantFit = magnification < 0.92
                            if wantFill && !controller.isAspectFill {
                                controller.setAspectFill(true)
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                showTransientHint("画面：铺满全屏")
                            } else if wantFit && controller.isAspectFill {
                                controller.setAspectFill(false)
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                showTransientHint("画面：原始比例")
                            }
                        }
                )
                .gesture(
                    DragGesture(minimumDistance: 16)
                        .onChanged { value in
                            guard !isLocked else { return }
                            let dx = value.translation.width
                            let dy = value.translation.height
                            if abs(dx) > abs(dy) {
                                if seekDragStart == nil { seekDragStart = controller.currentTime }
                                let delta = Double(dx / geo.size.width) * 180.0
                                let target = max(0, min(controller.duration, (seekDragStart ?? controller.currentTime) + delta))
                                let sign = delta >= 0 ? "+" : ""
                                gestureHint = "\(EmbyFormatter.clock(seconds: target)) (\(sign)\(Int(delta))s)"
                            } else {
                                let step = Float(-dy / max(1, geo.size.height) * 0.04)
                                if value.startLocation.x < geo.size.width / 2 {
                                    let next = max(0.05, min(1.0, UIScreen.main.brightness + CGFloat(step)))
                                    UIScreen.main.brightness = next
                                    gestureHint = "亮度 \(Int(next * 100))%"
                                } else {
                                    let pct = volumeAdjuster.adjust(by: step)
                                    gestureHint = "音量 \(pct)%"
                                }
                            }
                        }
                        .onEnded { value in
                            if let base = seekDragStart {
                                let delta = Double(value.translation.width / geo.size.width) * 180.0
                                controller.seek(to: base + delta)
                            }
                            seekDragStart = nil
                            gestureHint = nil
                        }
                )
        }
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

                Button {
                    controller.setAspectFill(!controller.isAspectFill)
                } label: {
                    Image(systemName: controller.isAspectFill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .foregroundStyle(.white)
                        .padding(10)
                        .background(.ultraThinMaterial, in: Circle())
                }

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

                Button { isLocked = true } label: {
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
                    Text(EmbyFormatter.clock(seconds: controller.currentTime))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white)

                    Slider(
                        value: Binding(
                            get: { controller.currentTime },
                            set: { controller.seek(to: $0) }
                        ),
                        in: 0...max(1, controller.duration)
                    )
                    .tint(AppTheme.accent)

                    Text(EmbyFormatter.clock(seconds: controller.duration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white)
                }

                HStack(spacing: 18) {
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

                    Spacer()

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
                                        Spacer()
                                        if selectedSubtitleEmbyIndex == stream.index {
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
                            HStack {
                                Text(danmakuStatusText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("手动匹配") {
                                    showDanmakuMatchSheet = true
                                }
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }

                            Toggle("显示弹幕", isOn: $appState.danmakuStyle.enabled)
                            Toggle("合并重复", isOn: $appState.danmakuStyle.mergeDuplicates)
                            Toggle("屏蔽顶部", isOn: $appState.danmakuStyle.hideTop)
                            Toggle("屏蔽底部", isOn: $appState.danmakuStyle.hideBottom)
                            Toggle("屏蔽彩色", isOn: $appState.danmakuStyle.hideColor)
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
                            Text("显示区域：\(Int(appState.danmakuStyle.areaRatio * 100))%").font(.caption)
                            Slider(value: $appState.danmakuStyle.areaRatio, in: 0.25...1.0, step: 0.25)
                            Text("时间偏移：\(String(format: "%+.1fs", appState.danmakuStyle.timeOffsetSeconds))").font(.caption)
                            Slider(value: $appState.danmakuStyle.timeOffsetSeconds, in: -10...10, step: 0.5)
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
        statusBanner = "正在解析播放地址与音轨..."
        startClockAndBatteryLoop()

        if appState.isDemoMode {
            activeMediaSource = item.mediaSources?.first
            selectedAudioEmbyIndex = activeMediaSource?.audioStreams.first?.index
            selectedSubtitleEmbyIndex = activeMediaSource?.subtitleStreams.first?.index
            statusBanner = "高清硬解 · 极速预加载 · 4K 杜比视界 HEVC"
            danmakuComments = DemoFixtures.danmakuSamples
            danmakuStatusText = "星际穿越 · \(danmakuComments.count) 条"
            currentClockText = "20:30"
            batteryPercent = 88
            controller.setDemoPreviewState(
                currentTime: item.userData?.resumeSeconds ?? 3120,
                duration: max(item.runtimeSeconds, 10140)
            )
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
            controller.load(
                url: localFileURL,
                engine: chosenEngine,
                headers: [:],
                startSeconds: item.userData?.resumeSeconds ?? 0,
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
            guard let source = info.mediaSources.first(where: { $0.id == request.preferredMediaSourceId }) ?? info.mediaSources.first else {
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

            // Inherit cross-episode audio & subtitle language preference
            let tracks = TrackPreferenceMatcher.selectInitialTracks(
                from: source,
                preferredAudioLanguage: appState.preferredAudioLanguage,
                preferredSubtitleLanguage: appState.preferredSubtitleLanguage,
                subtitlesDisabled: appState.subtitlesDisabled
            )
            selectedAudioEmbyIndex = tracks.audioEmbyIndex
            selectedSubtitleEmbyIndex = tracks.subtitleEmbyIndex

            let externalSubURL: URL? = tracks.externalSubtitle.flatMap {
                EmbyClient.subtitleURL(baseURL: server.activeBaseURL, itemId: item.id, mediaSourceId: source.id, stream: $0)
            }

            guard let upstreamURL = EmbyClient.directStreamURL(baseURL: server.activeBaseURL, itemId: item.id, mediaSource: source) else {
                errorMessage = "无法构造视频流地址"
                return
            }

            let playURL: URL
            let modeLabel: String
            if appState.preferLocalCacheProxy,
               let proxyURL = await appState.streamProxy.registerStream(
                    upstreamURL: upstreamURL,
                    serverBaseURL: server.activeBaseURL,
                    token: token,
                    fileExtension: source.container
               ) {
                playURL = proxyURL
                modeLabel = "分块代理"
            } else {
                playURL = upstreamURL
                modeLabel = "直连"
            }

            let specs = source.specBadges.prefix(3).joined(separator: " ")
            statusBanner = "\(chosenEngine == .mpvKit ? "MPVKit 硬解" : "AVPlayer") · \(modeLabel) · \(specs)"

            var headers: [String: String] = ["User-Agent": "\(EmbyClient.clientName)/\(EmbyClient.clientVersion)"]
            if let policy = OriginTokenPolicy(serverBaseURL: server.activeBaseURL, token: token),
               policy.shouldAttachToken(for: playURL) {
                headers["X-Emby-Token"] = token
            }

            let stateRef = appState
            controller.onPlaybackEnded = { [weak stateRef] in
                if hasNextEpisode {
                    playNextEpisode()
                } else {
                    stateRef?.showToast("本片已播放完毕")
                }
            }

            controller.load(
                url: playURL,
                engine: chosenEngine,
                headers: headers,
                startSeconds: item.userData?.resumeSeconds ?? 0,
                initialAudioMpvId: tracks.audioMpvId,
                initialSubtitleMpvId: tracks.subtitleMpvId,
                externalSubtitleURL: externalSubURL,
                fallbackDuration: item.runtimeSeconds
            )

            updateNowPlayingInfo()

            await appState.client.reportPlaybackStart(
                profile: server,
                token: token,
                itemId: item.id,
                mediaSourceId: source.id,
                playSessionId: playSessionId,
                positionSeconds: controller.currentTime
            )
            startBackgroundLoops()
            scheduleAutoHideControls()
            await loadDanmakuIfConfigured(for: item)
        } catch {
            errorMessage = error.localizedDescription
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
        appState.preferredSubtitleLanguage = stream.language
        appState.persistState()

        if stream.isExternal == true,
           let server = appState.activeServer,
           let source = activeMediaSource,
           let url = EmbyClient.subtitleURL(baseURL: server.activeBaseURL, itemId: currentItem.id, mediaSourceId: source.id, stream: stream) {
            controller.selectSubtitleTrack(mpvId: nil, externalURL: url, languageCode: stream.language)
        } else {
            let mpvId = activeMediaSource.flatMap { TrackPreferenceMatcher.mpvInternalSubtitleId(forEmbyIndex: stream.index, in: $0) }
            controller.selectSubtitleTrack(mpvId: mpvId, externalURL: nil, languageCode: stream.language)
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

            // 2. Fallback to automatic title match
            let keyword = item.seriesName ?? item.name
            let results = try await appState.danmakuService.searchAnime(apiBase: api, keyword: keyword)
            guard let firstAnime = results.first else {
                danmakuComments = []
                danmakuStatusText = "未自动匹配，可点手动匹配"
                return
            }
            let episodes = try await appState.danmakuService.fetchEpisodes(apiBase: api, animeId: firstAnime.animeId)
            let epIdx = max(0, (item.indexNumber ?? 1) - 1)
            guard epIdx < episodes.count else {
                danmakuComments = []
                danmakuStatusText = "集号超出，请手动匹配"
                return
            }
            let loaded = try await appState.danmakuService.fetchComments(apiBase: api, episodeId: episodes[epIdx].episodeId)
            danmakuComments = loaded
            danmakuStatusText = "\(firstAnime.animeTitle) · \(loaded.count) 条"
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

    private func togglePhoneOrientation() {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        let isCurrentlyLandscape = scene.interfaceOrientation.isLandscape
        let target: UIInterfaceOrientationMask = isCurrentlyLandscape ? .portrait : .landscapeRight
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { _ in }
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
        Task { await reportStop() }
        queueIndex += 1
        currentItem = request.queue[queueIndex]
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

    private func cleanupPlayback() {
        autoHideTask?.cancel()
        reportTask?.cancel()
        telemetryTask?.cancel()
        clockTask?.cancel()
        sleepTimerTask?.cancel()
        controller.shutdown()
        Task { await reportStop() }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }
}

/// Bridges Apple's MPVolumeView UISlider so right-side vertical drag gestures control real hardware volume.
@MainActor
private final class SystemVolumeAdjuster {
    weak var slider: UISlider?

    func adjust(by delta: Float) -> Int {
        guard let slider else {
            return Int(AVAudioSession.sharedInstance().outputVolume * 100)
        }
        let next = max(0.0, min(1.0, slider.value + delta))
        slider.setValue(next, animated: false)
        slider.sendActions(for: .touchUpInside)
        return Int(round(next * 100))
    }
}

private struct HiddenSystemVolumeBridge: UIViewRepresentable {
    let adjuster: SystemVolumeAdjuster

    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: .zero)
        DispatchQueue.main.async {
            if let slider = view.subviews.first(where: { $0 is UISlider }) as? UISlider {
                adjuster.slider = slider
            }
        }
        return view
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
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
