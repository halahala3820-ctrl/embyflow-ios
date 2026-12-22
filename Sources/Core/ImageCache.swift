import SwiftUI
import UIKit
import ImageIO
import EmbyCore

/// Memory-safe Emby image loader with client-side ImageIO thumbnail downsampling.
///
/// Crucial for servers like v1.uhdnow.com that ignore `maxWidth` and return ~1 MB full-res JPEGs:
/// - Downsamples directly from compressed bytes via `CGImageSourceCreateThumbnailAtIndex`
///   without ever decoding the full 2000x3000 RGBA bitmap (~24 MB -> ~1.1 MB RAM).
/// - Saves compact re-encoded thumbnails (~30 KB) to disk (`Caches/embyflow_thumbs/`)
///   with LRU eviction and `isExcludedFromBackup = true`.
/// - Deduplicates concurrent requests for the same URL.
public actor EmbyImageLoader {
    public static let shared = EmbyImageLoader()

    private let session: URLSession
    private let memoryCache = NSCache<NSString, UIImage>()
    private let diskDirectory: URL
    private let maxDiskBytes: UInt64 = 300 * 1024 * 1024
    private var inflight: [String: Task<UIImage?, Never>] = [:]

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil // Disk caching is managed cleanly by our downsampled thumbnail store
        self.session = URLSession(configuration: config)

        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        var dir = caches.appendingPathComponent("embyflow_thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        self.diskDirectory = dir

        self.memoryCache.countLimit = 260
        self.memoryCache.totalCostLimit = 80 * 1024 * 1024 // 80 MB decoded bitmap cap
    }

    public func loadImage(from url: URL) async -> UIImage? {
        let tier = ImageSizeTier.infer(from: url)
        let filename = ImageSizeTier.cacheFilename(for: url, tier: tier)
        let memKey = filename as NSString

        if let cached = memoryCache.object(forKey: memKey) {
            return cached
        }

        if let existing = inflight[filename] {
            return await existing.value
        }

        let task = Task<UIImage?, Never> {
            let diskURL = diskDirectory.appendingPathComponent(filename)
            // 1. Check compressed disk thumbnail first
            if let diskData = try? Data(contentsOf: diskURL),
               let img = Self.downsample(data: diskData, maxPixelSize: tier.maxPixelSize) {
                return img
            }

            // 2. Fetch upstream & downsample on background thread
            var req = URLRequest(url: url)
            req.setValue("\(EmbyClient.clientName)/\(EmbyClient.clientVersion)", forHTTPHeaderField: "User-Agent")
            guard let (rawData, response) = try? await session.data(for: req),
                  let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let downsampled = Self.downsample(data: rawData, maxPixelSize: tier.maxPixelSize) else {
                return nil
            }

            // 3. Persist compact JPEG thumbnail (~30 KB instead of 1 MB original!)
            if let compact = downsampled.jpegData(compressionQuality: 0.82) {
                try? compact.write(to: diskURL, options: .atomic)
            }
            return downsampled
        }

        inflight[filename] = task
        let image = await task.value
        inflight.removeValue(forKey: filename)

        if let image {
            let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
            memoryCache.setObject(image, forKey: memKey, cost: max(1, cost))
            evictDiskIfNeeded()
        }
        return image
    }

    public func diskUsageBytes() -> UInt64 {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: diskDirectory,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }
        return files.reduce(0) { sum, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return sum + UInt64(size)
        }
    }

    public func clearCache() {
        memoryCache.removeAllObjects()
        if let files = try? FileManager.default.contentsOfDirectory(at: diskDirectory, includingPropertiesForKeys: nil) {
            for file in files {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private func evictDiskIfNeeded() {
        var total = diskUsageBytes()
        guard total > maxDiskBytes else { return }

        guard let files = try? FileManager.default.contentsOfDirectory(
            at: diskDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
        ) else { return }

        let sorted = files.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da < db
        }

        for file in sorted {
            if total <= maxDiskBytes * 8 / 10 { break }
            let size = UInt64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            try? FileManager.default.removeItem(at: file)
            total = total > size ? total - size : 0
        }
    }

    private nonisolated static func downsample(data: Data, maxPixelSize: Int) -> UIImage? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts as CFDictionary) else {
            return UIImage(data: data)
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cgImage)
    }
}

public struct CachedEmbyImage: View {
    let url: URL?
    var contentMode: ContentMode = .fill

    @State private var image: UIImage?

    public init(url: URL?, contentMode: ContentMode = .fill) {
        self.url = url
        self.contentMode = contentMode
    }

    public var body: some View {
        ZStack {
            if image == nil {
                ShimmerPlaceholder(cornerRadius: 0)
            } else {
                Rectangle()
                    .fill(Color.secondary.opacity(0.12))
            }

            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .transition(.opacity.animation(.easeOut(duration: 0.24)))
            }
        }
        .animation(.easeOut(duration: 0.24), value: image != nil)
        .task(id: url) {
            guard let url else {
                image = nil
                return
            }
            image = await EmbyImageLoader.shared.loadImage(from: url)
        }
    }
}
