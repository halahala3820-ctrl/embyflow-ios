import SwiftUI
import UIKit
import EmbyCore

/// Personal Cinema Center ("我的"): unifies account/route card, offline downloads,
/// viewing & appearance preferences, danmaku settings, storage governance,
/// and neatly tucks developer diagnostics into a secondary screen.
public struct SettingsView: View {
    @EnvironmentObject private var appState: AppState

    @State private var routeLatencies: [String: String] = [:]
    @State private var newBackupRoute: String = ""
    @State private var imageBytes: UInt64 = 0
    @State private var videoBytes: UInt64 = 0
    @State private var danmakuBytes: UInt64 = 0
    @State private var snapshotBytes: UInt64 = 0
    @State private var blockedWordsText: String = ""
    @State private var isCheckingUpdate: Bool = false
    @State private var latestRelease: AppReleaseInfo?
    @State private var updateStatusMessage: String?

    public init() {}

    public var body: some View {
        Form {
            // MARK: 1. Cinema Profile Header Card
            if let server = appState.activeServer {
                Section {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 14) {
                            ZStack {
                                Circle()
                                    .fill(
                                        LinearGradient(
                                            colors: [AppTheme.accent, AppTheme.accent.opacity(0.65)],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        )
                                    )
                                    .frame(width: 52, height: 52)
                                Text(String(server.username.prefix(1)).uppercased())
                                    .font(.title2.bold())
                                    .foregroundStyle(.white)
                            }

                            VStack(alignment: .leading, spacing: 3) {
                                Text(server.username)
                                    .font(.title3.bold())
                                Text(server.name)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(Color.green)
                                        .frame(width: 7, height: 7)
                                    Text(server.activeBaseURL)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                        }

                        HStack(spacing: 10) {
                            Button {
                                Task { await probeAllRoutes(server.routes) }
                            } label: {
                                Label("线路测速", systemImage: "speedometer")
                                    .font(.subheadline.weight(.medium))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)

                            Button {
                                appState.showLoginSheet = true
                            } label: {
                                Label("切换账号", systemImage: "person.2")
                                    .font(.subheadline.weight(.medium))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            // MARK: 1.5 Local Watch History Strip (retains completed titles, matching Chinese video apps)
            if !appState.watchHistory.isEmpty {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(appState.watchHistory.prefix(15)) { entry in
                                NavigationLink(value: AppRoute.item(entry.seriesId ?? entry.itemId)) {
                                    VStack(alignment: .leading, spacing: 5) {
                                        ZStack(alignment: .bottomLeading) {
                                            CachedEmbyImage(
                                                url: EmbyClient.imageURL(
                                                    baseURL: appState.activeServer?.activeBaseURL ?? "",
                                                    itemId: entry.imageItemId,
                                                    type: "Primary",
                                                    tag: entry.imageTag,
                                                    maxWidth: 320
                                                )
                                            )
                                            .frame(width: 96, height: 136)
                                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(entry.isCompleted ? "已看完" : "看至 \(EmbyFormatter.clock(seconds: entry.positionSeconds))")
                                                    .font(.system(size: 9, weight: .semibold).monospacedDigit())
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(.black.opacity(0.65), in: Capsule())

                                                GeometryReader { g in
                                                    ZStack(alignment: .leading) {
                                                        Capsule().fill(.white.opacity(0.28))
                                                        Capsule()
                                                            .fill(entry.isCompleted ? Color.green : AppTheme.accent)
                                                            .frame(width: g.size.width * entry.progressFraction)
                                                    }
                                                }
                                                .frame(height: 3)
                                            }
                                            .padding(6)
                                        }

                                        Text(entry.title)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                            .frame(width: 96, alignment: .leading)
                                        if let sub = entry.subtitle {
                                            Text(sub)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .frame(width: 96, alignment: .leading)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button("删除此观看记录", role: .destructive) {
                                        appState.removeWatchHistory(id: entry.id)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    HStack {
                        Text("观看历史（\(appState.watchHistory.count)）")
                        Spacer()
                        Button("清空") {
                            appState.clearWatchHistory()
                        }
                        .font(.caption)
                    }
                }
            }

            // MARK: 2. Downloads & Route Management
            Section("片库与离线") {
                NavigationLink {
                    DownloadsView()
                } label: {
                    HStack {
                        Label("离线下载", systemImage: "arrow.down.circle.fill")
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(appState.downloads.records.isEmpty
                             ? "暂无下载"
                             : "\(appState.downloads.records.count) 部 · \(EmbyFormatter.bytes(appState.downloads.totalDiskBytes))")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                if let server = appState.activeServer {
                    DisclosureGroup {
                        ForEach(Array(server.routes.enumerated()), id: \.offset) { idx, route in
                            Button {
                                appState.switchRoute(serverId: server.id, routeIndex: idx)
                            } label: {
                                HStack {
                                    Image(systemName: idx == server.activeRouteIndex ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(idx == server.activeRouteIndex ? AppTheme.accent : .secondary)
                                    Text(route)
                                        .font(.footnote)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer()
                                    if let lat = routeLatencies[route] {
                                        Text(lat)
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }

                        HStack {
                            TextField("添加备用线路（如 https://v2.uhdnow.com）", text: $newBackupRoute)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                            Button("添加") {
                                let added = URLNormalizer.normalizeBaseURL(newBackupRoute)
                                if !added.isEmpty && !server.routes.contains(added) {
                                    appState.updateRoutes(serverId: server.id, routes: server.routes + [added])
                                    newBackupRoute = ""
                                }
                            }
                            .disabled(newBackupRoute.trimmingCharacters(in: .whitespaces).isEmpty)
                        }

                        Label(
                            server.isOnPrimaryRoute
                                ? "主线路已开启绿色片库过滤（自动屏蔽三级/成人内容）"
                                : "当前为备选线路（不限制内容过滤）",
                            systemImage: server.isOnPrimaryRoute ? "checkmark.shield.fill" : "shield.slash"
                        )
                        .font(.caption)
                        .foregroundStyle(server.isOnPrimaryRoute ? .green : .secondary)
                    } label: {
                        HStack {
                            Label("线路管理", systemImage: "antenna.radiowaves.left.and.right")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("\(server.routes.count) 条线路")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            // MARK: 3. Viewing & Appearance Preferences
            Section {
                Picker("外观主题", selection: $appState.appearanceMode) {
                    ForEach(AppAppearanceMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .onChange(of: appState.appearanceMode) { _ in appState.persistState() }

                Picker("播放引擎", selection: $appState.preferredEngine) {
                    Text("智能推荐").tag(PlaybackEnginePreference.auto)
                    Text("高清全能").tag(PlaybackEnginePreference.mpvKit)
                    Text("省电原生").tag(PlaybackEnginePreference.avPlayer)
                }
                .onChange(of: appState.preferredEngine) { _ in appState.persistState() }

                Picker("视频渲染模式", selection: $appState.preferredRenderBackend) {
                    ForEach(MPVRenderBackend.allCases) { backend in
                        Text(backend.rawValue).tag(backend)
                    }
                }
                .onChange(of: appState.preferredRenderBackend) { _ in appState.persistState() }

                Picker("多线程预加载加速", selection: $appState.streamConcurrency) {
                    Text("关闭（单线直连）").tag(0)
                    Text("4 并发预加载").tag(4)
                    Text("10 并发极速（推荐）").tag(10)
                    Text("14 并发满速").tag(14)
                }
                .onChange(of: appState.streamConcurrency) { val in
                    appState.preferLocalCacheProxy = val > 0
                    appState.persistState()
                }

                Toggle("自动跳过片头", isOn: $appState.autoSkipIntro)
                    .onChange(of: appState.autoSkipIntro) { _ in appState.persistState() }

                if UIDevice.current.userInterfaceIdiom == .phone {
                    Toggle("开播自动横屏", isOn: $appState.autoLandscapeOnPlay)
                        .onChange(of: appState.autoLandscapeOnPlay) { _ in appState.persistState() }
                }

                Picker("长按倍速", selection: $appState.longPressSpeed) {
                    Text("2.0x").tag(Float(2.0))
                    Text("2.5x").tag(Float(2.5))
                    Text("3.0x").tag(Float(3.0))
                }
                .onChange(of: appState.longPressSpeed) { _ in appState.persistState() }

                Toggle("后台继续听剧（切微信不断音）", isOn: $appState.allowBackgroundAudio)
                    .onChange(of: appState.allowBackgroundAudio) { _ in appState.persistState() }

                VStack(alignment: .leading) {
                    HStack {
                        Text("边播缓存空间")
                        Spacer()
                        Text("\(String(format: "%.1f", appState.videoCacheLimitGB)) GB")
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $appState.videoCacheLimitGB, in: 1...8, step: 0.5) { _ in
                        appState.persistState()
                    }
                }
            } header: {
                Text("观影偏好")
            } footer: {
                Text("智能模式：4K HDR / 杜比视界 MKV 与外挂字幕影片自动启用 MPVKit 硬件解码。多线程预加载采用独立多 TCP 2MB 滑动窗口 + 96MB 内存缓冲池，实测在主线路上可跑满 6.8 MB/s+；若看超高码率原盘可切至 14 并发满速。")
            }

            // MARK: 4. Danmaku Preferences
            Section {
                TextField("弹幕服务地址（留空则关闭）", text: $appState.danmakuAPIURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .onSubmit { appState.persistState() }

                HStack(spacing: 10) {
                    Button("恢复默认弹幕") {
                        appState.danmakuAPIURL = AppState.defaultDanmakuAPIURL
                        appState.persistState()
                        appState.showToast("已恢复默认自动弹幕接口")
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)

                    Button("内置 B 站源") {
                        appState.danmakuAPIURL = DanmakuService.builtinBilibiliSource
                        appState.persistState()
                        appState.showToast("已切换为内置 B 站直连弹幕源")
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                }

                Toggle("默认开启弹幕", isOn: $appState.danmakuStyle.enabled)
                    .onChange(of: appState.danmakuStyle.enabled) { _ in appState.persistState() }

                Toggle("合并刷屏弹幕", isOn: $appState.danmakuStyle.mergeDuplicates)
                    .onChange(of: appState.danmakuStyle.mergeDuplicates) { _ in appState.persistState() }

                VStack(alignment: .leading) {
                    HStack {
                        Text("弹幕透明度")
                        Spacer()
                        Text("\(Int(appState.danmakuStyle.opacity * 100))%").foregroundStyle(.secondary)
                    }
                    Slider(value: $appState.danmakuStyle.opacity, in: 0.1...1.0, step: 0.05) { _ in appState.persistState() }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("屏蔽关键词（逗号隔开）").font(.footnote).foregroundStyle(.secondary)
                    TextField("例如：剧透, 刷屏, 广告", text: $blockedWordsText)
                        .textInputAutocapitalization(.never)
                        .onChange(of: blockedWordsText) { newVal in
                            appState.danmakuStyle.blockedWords = DanmakuSeasonMatcher.parseBlockedWords(newVal)
                            appState.persistState()
                        }
                }

                if !appState.danmakuSeasonPicks.isEmpty {
                    HStack {
                        Text("已记住 \(appState.danmakuSeasonPicks.count) 部剧集的弹幕匹配")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("清空记忆", role: .destructive) {
                            appState.danmakuSeasonPicks.removeAll()
                            appState.persistState()
                        }
                        .font(.caption)
                    }
                }
            } header: {
                Text("弹幕偏好")
            } footer: {
                Text("默认已接入自动弹幕匹配接口，影片开播即自动按片名匹配；如需关闭可将服务地址清空。")
            }

            // MARK: 5. Storage Space
            Section("存储空间") {
                LabeledContent("视频预加载缓存", value: EmbyFormatter.bytes(videoBytes))
                LabeledContent("海报缩略图缓存", value: EmbyFormatter.bytes(imageBytes))
                LabeledContent("弹幕缓存", value: EmbyFormatter.bytes(danmakuBytes))
                LabeledContent("页面缓存", value: EmbyFormatter.bytes(snapshotBytes))

                Button("清理临时缓存（保留离线下载）", role: .destructive) {
                    Task { await clearAllCaches() }
                }
            }

            // MARK: 5.5 App Updates & SideStore / AltStore Direct Source
            Section {
                LabeledContent("当前版本", value: AppUpdateService.currentVersionLabel)

                Button {
                    Task { await checkForAppUpdate() }
                } label: {
                    HStack {
                        Label("检查云端新版本", systemImage: "arrow.triangle.2.circlepath.circle")
                        Spacer()
                        if isCheckingUpdate {
                            ProgressView()
                        }
                    }
                }
                .disabled(isCheckingUpdate)

                if let msg = updateStatusMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(latestRelease?.hasNewerBuild == true ? AppTheme.accent : .secondary)
                }

                if let info = latestRelease {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("\(info.title)（\(info.publishedAt)）")
                            .font(.subheadline.weight(.semibold))
                        Text(info.notes)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                        HStack(spacing: 8) {
                            if let sideURL = AppUpdateService.sideStoreSubscribeURL {
                                Link("SideStore 更新", destination: sideURL)
                                    .font(.caption.weight(.semibold))
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                            }
                            if let altURL = AppUpdateService.altStoreSubscribeURL {
                                Link("AltStore 更新", destination: altURL)
                                    .font(.caption.weight(.semibold))
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                            Link("下载 IPA", destination: info.ipaDownloadURL)
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 4)
                } else {
                    HStack(spacing: 10) {
                        if let sideURL = AppUpdateService.sideStoreSubscribeURL {
                            Link("添加到 SideStore 源", destination: sideURL)
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.bordered)
                        }
                        if let altURL = AppUpdateService.altStoreSubscribeURL {
                            Link("添加到 AltStore 源", destination: altURL)
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.bordered)
                        }
                    }
                }
            } header: {
                Text("应用更新")
            } footer: {
                Text("受苹果系统沙盒限制，iOS 应用无法静默自覆盖安装；添加 SideStore 源后可直接在 iPad 上免电脑免数据线一键更新。")
            }

            // MARK: 6. Advanced & Account Exit (tucked away cleanly)
            Section {
                NavigationLink {
                    AdvancedDiagnosticsView()
                } label: {
                    Label("实验室与调试工具", systemImage: "wrench.and.screwdriver")
                }

                if let server = appState.activeServer {
                    Button("退出当前账号", role: .destructive) {
                        appState.removeServer(id: server.id)
                    }
                }
            }
        }
        .navigationTitle("我的")
        .task {
            blockedWordsText = appState.danmakuStyle.blockedWords.joined(separator: ", ")
            await appState.downloads.refresh()
            await refreshCacheSizes()
        }
    }

    private func checkForAppUpdate() async {
        isCheckingUpdate = true
        updateStatusMessage = nil
        defer { isCheckingUpdate = false }
        do {
            let info = try await AppUpdateService.checkLatestRelease()
            latestRelease = info
            if info.hasNewerBuild {
                updateStatusMessage = "发现新版本 \(info.title)，可点击下方按钮一键更新！"
            } else {
                updateStatusMessage = "当前已是最新正式版本（Build \(AppUpdateService.currentBuildNumber)）"
            }
        } catch {
            updateStatusMessage = "检查更新失败：\(error.localizedDescription)"
        }
    }

    private func probeAllRoutes(_ routes: [String]) async {
        for route in routes {
            routeLatencies[route] = "测速中..."
            if let ms = await appState.client.probeRouteLatency(baseURL: route) {
                routeLatencies[route] = "\(ms) ms"
            } else {
                routeLatencies[route] = "不可达"
            }
        }
        if let first = routes.first, let lat = routeLatencies[first] {
            appState.showToast("主线路测速：\(lat)")
        }
    }

    private func refreshCacheSizes() async {
        imageBytes = await EmbyImageLoader.shared.diskUsageBytes()
        videoBytes = await appState.streamProxy.diskUsageBytes()
        danmakuBytes = await appState.danmakuService.cacheBytes()
        snapshotBytes = await appState.snapshots.totalBytes()
    }

    private func clearAllCaches() async {
        await EmbyImageLoader.shared.clearCache()
        await appState.streamProxy.clearCache()
        await appState.danmakuService.clearCache()
        await appState.snapshots.clear()
        await refreshCacheSizes()
        appState.showToast("已清理全部临时缓存")
    }
}

/// Secondary screen housing technical diagnostics & Windows LAN debug console
/// so daily cinema viewing stays clean and approachable.
public struct AdvancedDiagnosticsView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showDiagnosticsSheet: Bool = false

    public init() {}

    public var body: some View {
        Form {
            Section("播放内核状态") {
                LabeledContent("高清内核", value: DualEngineController.isMPVAvailable ? "MPVKit (libmpv · HDR/DV 已就绪)" : "仅系统 AVPlayer")
                LabeledContent("本地缓存代理", value: appState.preferLocalCacheProxy ? "已开启 (127.0.0.1)" : "已关闭")
            }

            Section {
                Toggle("开启局域网 Web 调试台（电脑浏览器直连）", isOn: Binding(
                    get: { appState.lanDebugEnabled },
                    set: { appState.toggleLANDebug($0) }
                ))

                if let url = appState.lanDebugURL {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("在同一 Wi-Fi 下的电脑浏览器打开以下地址，可实时查看脱敏日志、HTTP 耗时与缓存命中率：")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(url)
                            .font(.footnote.monospaced())
                            .textSelection(.enabled)
                            .foregroundStyle(AppTheme.accent)
                    }
                }

                Button("查看本机实时诊断日志") {
                    showDiagnosticsSheet = true
                }
            } header: {
                Text("远程调试（无需 MacBook）")
            } footer: {
                Text("所有诊断输出均经过自动脱敏，不包含密码、AccessToken 或弹幕令牌。")
            }
        }
        .navigationTitle("实验室与调试")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showDiagnosticsSheet) {
            NavigationStack {
                InAppDiagnosticsView()
            }
        }
    }
}

public struct InAppDiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: DiagnosticSnapshot?

    public var body: some View {
        List {
            if let snapshot {
                Section("本地缓存代理") {
                    LabeledContent("端口", value: snapshot.proxy.listeningPort == 0 ? "未启动" : "127.0.0.1:\(snapshot.proxy.listeningPort)")
                    LabeledContent("302 落地节点", value: snapshot.proxy.resolvedRedirectHost ?? "直连")
                    LabeledContent("命中 / 网络块", value: "\(snapshot.proxy.cacheHitBlocks) / \(snapshot.proxy.networkFetchBlocks)")
                    LabeledContent("对冲重连次数", value: "\(snapshot.proxy.hedgedRetries)")
                    LabeledContent("磁盘占用", value: EmbyFormatter.bytes(snapshot.proxy.diskUsageBytes))
                }

                Section("最近 HTTP 请求（\(snapshot.httpTraces.count)）") {
                    ForEach(snapshot.httpTraces.suffix(30).reversed()) { trace in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("\(trace.method) \(trace.path)")
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                Spacer()
                                Text(trace.statusCode.map(String.init) ?? "ERR")
                                    .font(.caption.bold())
                                    .foregroundStyle((trace.statusCode ?? 500) < 400 ? .green : .red)
                            }
                            HStack(spacing: 10) {
                                Text("\(trace.durationMs) ms")
                                if trace.retries > 0 { Text("重试 \(trace.retries) 次").foregroundStyle(.orange) }
                                if let ray = trace.cfRay { Text("CF: \(ray)") }
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("脱敏运行日志") {
                    ForEach(snapshot.logs.suffix(40).reversed()) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("[\(entry.category)] \(entry.message)")
                                .font(.caption)
                            Text(entry.timestamp.formatted(date: .omitted, time: .standard))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("诊断控制台")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("刷新") { Task { snapshot = await DiagnosticHub.shared.snapshot() } }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("关闭") { dismiss() }
            }
        }
        .task {
            snapshot = await DiagnosticHub.shared.snapshot()
        }
    }
}
