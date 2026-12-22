import Foundation
import Combine
import EmbyCore

/// Manages full-file offline downloads (`Documents/EmbyFlowOffline/`, excluded from iCloud backup)
/// with pause/resume (`resumeData`), real-time progress, and Origin Token Isolation.
@MainActor
public final class OfflineDownloadManager: NSObject, ObservableObject {
    @Published public private(set) var records: [OfflineDownloadRecord] = []
    @Published public private(set) var totalDiskBytes: UInt64 = 0

    private let store: OfflineManifestStore
    private let directory: URL
    private var activeTasks: [String: URLSessionDownloadTask] = [:]
    private var resumeDataMap: [String: Data] = [:]
    private var taskIdToItemId: [Int: String] = [:]
    private var taskOriginBaseURL: [Int: String] = [:]
    private var session: URLSession!

    public override init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        var dir = docs.appendingPathComponent("EmbyFlowOffline", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)

        self.directory = dir
        self.store = OfflineManifestStore(directory: dir)
        super.init()

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 7200
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: .main)

        Task { await refresh() }
    }

    public func refresh() async {
        records = await store.allRecords()
        totalDiskBytes = await store.totalDiskBytes()
    }

    public func record(for itemId: String) -> OfflineDownloadRecord? {
        records.first(where: { $0.itemId == itemId })
    }

    public func completedFileURL(for itemId: String) async -> URL? {
        await store.completedFileURL(forItemId: itemId)
    }

    public func startDownload(
        item: MediaItem,
        source: MediaSource,
        streamURL: URL,
        serverBaseURL: String,
        token: String
    ) {
        if let existing = activeTasks[item.id] {
            existing.resume()
            return
        }

        let record = OfflineDownloadRecord(
            itemId: item.id,
            seriesId: item.seriesId,
            title: item.displayTitle,
            subtitle: item.episodeSubtitle,
            container: source.container ?? "mkv",
            mediaSourceId: source.id,
            streamURLString: streamURL.absoluteString,
            serverBaseURL: serverBaseURL,
            runtimeTicks: item.runTimeTicks,
            totalBytes: source.size ?? 0,
            downloadedBytes: 0,
            status: .downloading
        )

        var req = URLRequest(url: streamURL)
        req.setValue("\(EmbyClient.clientName)/\(EmbyClient.clientVersion)", forHTTPHeaderField: "User-Agent")
        if let policy = OriginTokenPolicy(serverBaseURL: serverBaseURL, token: token),
           policy.shouldAttachToken(for: streamURL) {
            req.setValue(token, forHTTPHeaderField: "X-Emby-Token")
        }

        let task = session.downloadTask(with: req)
        activeTasks[item.id] = task
        taskIdToItemId[task.taskIdentifier] = item.id
        taskOriginBaseURL[task.taskIdentifier] = serverBaseURL

        Task {
            await store.upsert(record)
            await refresh()
            await DiagnosticHub.shared.log(.info, category: "Offline", "开始离线缓存：《\(record.title)》")
        }
        task.resume()
    }

    public func pauseDownload(itemId: String) {
        guard let task = activeTasks.removeValue(forKey: itemId) else { return }
        task.cancel(byProducingResumeData: { [weak self] data in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let data { self.resumeDataMap[itemId] = data }
                if var rec = self.record(for: itemId) {
                    rec.status = .paused
                    await self.store.upsert(rec)
                    await self.refresh()
                }
            }
        })
    }

    public func resumeDownload(itemId: String, token: String) {
        guard var rec = record(for: itemId) else { return }
        rec.status = .downloading

        let task: URLSessionDownloadTask
        if let resumeData = resumeDataMap.removeValue(forKey: itemId) {
            task = session.downloadTask(withResumeData: resumeData)
        } else if let url = URL(string: rec.streamURLString) {
            var req = URLRequest(url: url)
            req.setValue("\(EmbyClient.clientName)/\(EmbyClient.clientVersion)", forHTTPHeaderField: "User-Agent")
            if let policy = OriginTokenPolicy(serverBaseURL: rec.serverBaseURL, token: token),
               policy.shouldAttachToken(for: url) {
                req.setValue(token, forHTTPHeaderField: "X-Emby-Token")
            }
            task = session.downloadTask(with: req)
        } else {
            return
        }

        activeTasks[itemId] = task
        taskIdToItemId[task.taskIdentifier] = itemId
        taskOriginBaseURL[task.taskIdentifier] = rec.serverBaseURL
        Task {
            await store.upsert(rec)
            await refresh()
        }
        task.resume()
    }

    public func deleteDownload(itemId: String) {
        activeTasks.removeValue(forKey: itemId)?.cancel()
        resumeDataMap.removeValue(forKey: itemId)
        Task {
            await store.remove(itemId: itemId)
            await refresh()
        }
    }
}

extension OfflineDownloadManager: URLSessionDownloadDelegate {
    /// Enforces strict Origin Token Isolation on 302 CDN redirects during offline downloads.
    nonisolated public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let taskId = task.taskIdentifier
        Task { @MainActor [weak self] in
            var nextReq = request
            if let originBase = self?.taskOriginBaseURL[taskId],
               let nextURL = request.url,
               let policy = OriginTokenPolicy(serverBaseURL: originBase, token: "guard"),
               !policy.shouldAttachToken(for: nextURL) {
                nextReq.setValue(nil, forHTTPHeaderField: "X-Emby-Token")
                nextReq.setValue(nil, forHTTPHeaderField: "X-Emby-Authorization")
            }
            completionHandler(nextReq)
        }
    }

    nonisolated public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let taskId = downloadTask.taskIdentifier
        Task { @MainActor [weak self] in
            guard let self, let itemId = self.taskIdToItemId[taskId],
                  var rec = self.record(for: itemId) else { return }
            rec.downloadedBytes = totalBytesWritten
            if totalBytesExpectedToWrite > 0 {
                rec.totalBytes = totalBytesExpectedToWrite
            }
            rec.status = .downloading
            if let idx = self.records.firstIndex(where: { $0.id == itemId }) {
                self.records[idx] = rec
            }
        }
    }

    nonisolated public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // Copy temp file synchronously before URLSession deletes `location` upon return!
        let tempCopy = FileManager.default.temporaryDirectory.appendingPathComponent("dl_\(UUID().uuidString)")
        let copied = (try? FileManager.default.copyItem(at: location, to: tempCopy)) != nil
        let taskId = downloadTask.taskIdentifier

        Task { @MainActor [weak self] in
            guard let self, let itemId = self.taskIdToItemId.removeValue(forKey: taskId) else {
                try? FileManager.default.removeItem(at: tempCopy)
                return
            }
            self.activeTasks.removeValue(forKey: itemId)
            guard copied, var rec = self.record(for: itemId) else {
                try? FileManager.default.removeItem(at: tempCopy)
                return
            }
            let destURL = await self.store.fileURL(for: rec)
            try? FileManager.default.removeItem(at: destURL)
            do {
                try FileManager.default.moveItem(at: tempCopy, to: destURL)
                let size = (try? destURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? rec.totalBytes
                rec.totalBytes = size
                rec.downloadedBytes = size
                rec.status = .completed
                await self.store.upsert(rec)
                await self.refresh()
                await DiagnosticHub.shared.log(.info, category: "Offline", "离线缓存完成：《\(rec.title)》（\(EmbyFormatter.bytes(UInt64(max(0, size))))）")
            } catch {
                try? FileManager.default.removeItem(at: tempCopy)
                rec.status = .failed("文件保存失败")
                await self.store.upsert(rec)
                await self.refresh()
            }
        }
    }

    nonisolated public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let nsErr = error as NSError
        if nsErr.code == NSURLErrorCancelled { return }
        let message = error.localizedDescription
        let taskId = task.taskIdentifier

        Task { @MainActor [weak self] in
            guard let self, let itemId = self.taskIdToItemId.removeValue(forKey: taskId) else { return }
            self.activeTasks.removeValue(forKey: itemId)
            if var rec = self.record(for: itemId) {
                rec.status = .failed(message)
                await self.store.upsert(rec)
                await self.refresh()
                await DiagnosticHub.shared.log(.warn, category: "Offline", "离线缓存失败（\(rec.title)）：\(message)")
            }
        }
    }
}
