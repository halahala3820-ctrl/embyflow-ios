import SwiftUI
import EmbyCore

public struct DownloadsView: View {
    @Environment(AppState.self) private var appState

    public init() {}

    public var body: some View {
        List {
            if appState.downloads.records.isEmpty {
                ContentUnavailableView(
                    "暂无离线缓存",
                    systemImage: "arrow.down.circle",
                    description: Text("在影片或剧集详情页点击下载按钮，即可离线观看 4K 片源（不占用 iCloud 备份空间）")
                )
                .listRowBackground(Color.clear)
            } else {
                Section("存储概览") {
                    LabeledContent("已离线占用", value: EmbyFormatter.bytes(appState.downloads.totalDiskBytes))
                    LabeledContent("任务总数", value: "\(appState.downloads.records.count) 项")
                }

                Section("下载列表") {
                    ForEach(appState.downloads.records) { rec in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(rec.title)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    if let sub = rec.subtitle, !sub.isEmpty {
                                        Text(sub)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                statusControls(for: rec)
                            }

                            if !rec.status.isTerminalSuccess {
                                ProgressView(value: rec.progressFraction)
                                    .tint(AppTheme.accent)
                            }

                            HStack {
                                Text(rec.status.readableLabel)
                                    .font(.caption2)
                                    .foregroundStyle(rec.status.isTerminalSuccess ? .green : .secondary)
                                Spacer()
                                if rec.totalBytes > 0 {
                                    Text("\(EmbyFormatter.bytes(UInt64(max(0, rec.downloadedBytes)))) / \(EmbyFormatter.bytes(UInt64(max(0, rec.totalBytes))))")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                        .swipeActions(edge: .trailing) {
                            Button("删除", role: .destructive) {
                                appState.downloads.deleteDownload(itemId: rec.itemId)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("离线缓存")
        .task {
            await appState.downloads.refresh()
        }
    }

    @ViewBuilder
    private func statusControls(for rec: OfflineDownloadRecord) -> some View {
        switch rec.status {
        case .completed:
            Button {
                playOffline(rec)
            } label: {
                Label("播放", systemImage: "play.fill")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

        case .downloading, .queued:
            Button {
                appState.downloads.pauseDownload(itemId: rec.itemId)
            } label: {
                Image(systemName: "pause.circle.fill").font(.title3)
            }
            .buttonStyle(.plain)

        case .paused, .failed:
            Button {
                appState.downloads.resumeDownload(itemId: rec.itemId, token: appState.activeToken ?? "")
            } label: {
                Image(systemName: "arrow.clockwise.circle.fill").font(.title3)
            }
            .buttonStyle(.plain)
        }
    }

    private func playOffline(_ rec: OfflineDownloadRecord) {
        let offlineItem = MediaItem.offlinePlaceholder(from: rec)
        appState.activePlayback = PlaybackRequest(item: offlineItem, preferredMediaSourceId: rec.mediaSourceId)
    }
}
