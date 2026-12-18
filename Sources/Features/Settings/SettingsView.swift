import SwiftUI
import EmbyCore

public struct SettingsView: View {
    @Environment(AppState.self) private var appState

    @State private var routeLatencies: [String: String] = [:]
    @State private var newBackupRoute: String = ""
    @State private var imageBytes: UInt64 = 0
    @State private var videoBytes: UInt64 = 0
    @State private var danmakuBytes: UInt64 = 0
    @State private var snapshotBytes: UInt64 = 0
    @State private var blockedWordsText: String = ""
    @State private var showDiagnosticsSheet: Bool = false

    public init() {}

    public var body: some View {
        @Bindable var state = appState

        Form {
            // MARK: Server & Multi-route management
            if let server = appState.activeServer {
                Section("当前服务器与多线路") {
                    LabeledContent("服务器", value: server.name)
                    LabeledContent("登录用户", value: server.username)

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

                    Button("一键测速所有线路") {
                        Task { await probeAllRoutes(server.routes) }
                    }

                    Button("添加新服务器 / 切换账号") {
                        appState.showLoginSheet = true
                    }

                    Button("退出当前服务器", role: .destructive) {
                        appState.removeServer(id: server.id)
                    }
                }
            }

            // MARK: Playback & Local Proxy
            Section {
                LabeledContent("增强解码内核", value: DualEngineController.isMPVAvailable ? "MPVKit (libmpv · HDR/DV 已就绪)" : "仅系统 AVPlayer")

                Picker("播放内核策略", selection: $state.preferredEngine) {
                    Text("自动（推荐）").tag(PlaybackEnginePreference.auto)
                    Text("MPVKit 硬解").tag(PlaybackEnginePreference.mpvKit)
                    Text("系统 AVPlayer").tag(PlaybackEnginePreference.avPlayer)
                }
                .onChange(of: appState.preferredEngine) { _, _ in appState.persistState() }

                Toggle("启用 127.0.0.1 分块缓存代理", isOn: $state.preferLocalCacheProxy)
                    .onChange(of: appState.preferLocalCacheProxy) { _, _ in appState.persistState() }

                Toggle("自动跳过片头（检测章节）", isOn: $state.autoSkipIntro)
                    .onChange(of: appState.autoSkipIntro) { _, _ in appState.persistState() }

                VStack(alignment: .leading) {
                    HStack {
                        Text("边播缓存上限")
                        Spacer()
                        Text("\(String(format: "%.1f", appState.videoCacheLimitGB)) GB")
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $state.videoCacheLimitGB, in: 1...8, step: 0.5) { _ in
                        appState.persistState()
                    }
                }
            } header: {
                Text("播放与本地缓存代理")
            } footer: {
                Text("自动策略：MKV / HDR / 杜比视界与 EAC3/ASS 优先使用 MPVKit 硬解；原生 MP4 / HLS 优先使用系统 AVPlayer（支持画中画与 AirPlay）。")
            }

            // MARK: Danmaku (/api/v2)
            Section("弹幕设置（兼容 /api/v2 接口）") {
                TextField("弹幕接口地址（留空关闭弹幕）", text: $state.danmakuAPIURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .onSubmit { appState.persistState() }

                Toggle("默认开启弹幕", isOn: $state.danmakuStyle.enabled)
                    .onChange(of: appState.danmakuStyle.enabled) { _, _ in appState.persistState() }

                Toggle("合并重复弹幕", isOn: $state.danmakuStyle.mergeDuplicates)
                    .onChange(of: appState.danmakuStyle.mergeDuplicates) { _, _ in appState.persistState() }

                VStack(alignment: .leading) {
                    HStack {
                        Text("弹幕不透明度")
                        Spacer()
                        Text("\(Int(appState.danmakuStyle.opacity * 100))%").foregroundStyle(.secondary)
                    }
                    Slider(value: $state.danmakuStyle.opacity, in: 0.1...1.0, step: 0.05) { _ in appState.persistState() }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("屏蔽词（逗号或换行分隔）").font(.footnote).foregroundStyle(.secondary)
                    TextField("例如：剧透, 刷屏, 广告", text: $blockedWordsText)
                        .textInputAutocapitalization(.never)
                        .onChange(of: blockedWordsText) { _, newVal in
                            appState.danmakuStyle.blockedWords = DanmakuSeasonMatcher.parseBlockedWords(newVal)
                            appState.persistState()
                        }
                }

                if !appState.danmakuSeasonPicks.isEmpty {
                    HStack {
                        Text("已记住 \(appState.danmakuSeasonPicks.count) 个季的手动弹幕匹配")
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
            }

            // MARK: Storage Governance
            Section("缓存与离线下载管理") {
                NavigationLink {
                    DownloadsView()
                } label: {
                    LabeledContent("离线缓存片源（\(appState.downloads.records.count)）", value: EmbyFormatter.bytes(appState.downloads.totalDiskBytes))
                }
                LabeledContent("视频分块缓存", value: EmbyFormatter.bytes(videoBytes))
                LabeledContent("海报缩略图缓存", value: EmbyFormatter.bytes(imageBytes))
                LabeledContent("弹幕缓存", value: EmbyFormatter.bytes(danmakuBytes))
                LabeledContent("首页秒开快照", value: EmbyFormatter.bytes(snapshotBytes))

                Button("清理临时缓存（不删离线下载）", role: .destructive) {
                    Task { await clearAllCaches() }
                }
            }

            // MARK: Windows-friendly Remote LAN Debugger
            Section {
                Toggle("开启局域网 Web 调试台（Windows 浏览器直连）", isOn: Binding(
                    get: { appState.lanDebugEnabled },
                    set: { appState.toggleLANDebug($0) }
                ))

                if let url = appState.lanDebugURL {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("在 Windows 浏览器中打开以下地址实时查看日志、HTTP 耗时、代理分块与播放器状态：")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(url)
                            .font(.footnote.monospaced())
                            .textSelection(.enabled)
                            .foregroundStyle(AppTheme.accent)
                    }
                }

                Button("在 App 内查看实时诊断日志") {
                    showDiagnosticsSheet = true
                }
            } header: {
                Text("无 MacBook 远程调试工具")
            } footer: {
                Text("所有调试输出均经过自动脱敏，不包含密码、AccessToken 或弹幕令牌。")
            }
        }
        .navigationTitle("设置")
        .sheet(isPresented: $showDiagnosticsSheet) {
            NavigationStack {
                InAppDiagnosticsView()
            }
        }
        .task {
            blockedWordsText = appState.danmakuStyle.blockedWords.joined(separator: ", ")
            await appState.downloads.refresh()
            await refreshCacheSizes()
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
        appState.showToast("已清理全部本地缓存")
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
