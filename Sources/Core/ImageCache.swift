import SwiftUI
import UIKit

/// Dedicated image cache with memory + disk LRU storage and smooth fade-in transition.
public actor EmbyImageLoader {
    public static let shared = EmbyImageLoader()

    private let session: URLSession
    private let memoryCache = NSCache<NSURL, UIImage>()

    private init() {
        let cache = URLCache(
            memoryCapacity: 60 * 1024 * 1024,
            diskCapacity: 500 * 1024 * 1024,
            diskPath: "embyflow_images"
        )
        let config = URLSessionConfiguration.default
        config.urlCache = cache
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.timeoutIntervalForRequest = 20
        self.session = URLSession(configuration: config)
        self.memoryCache.countLimit = 300
    }

    public func loadImage(from url: URL) async -> UIImage? {
        let nsURL = url as NSURL
        if let cached = memoryCache.object(forKey: nsURL) {
            return cached
        }
        var req = URLRequest(url: url)
        req.cachePolicy = .returnCacheDataElseLoad
        do {
            let (data, response) = try await session.data(for: req)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return nil
            }
            guard let img = UIImage(data: data) else { return nil }
            memoryCache.setObject(img, forKey: nsURL)
            return img
        } catch {
            return nil
        }
    }

    public func diskUsageBytes() -> UInt64 {
        UInt64(session.configuration.urlCache?.currentDiskUsage ?? 0)
    }

    public func clearCache() {
        memoryCache.removeAllObjects()
        session.configuration.urlCache?.removeAllCachedResponses()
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
            Rectangle()
                .fill(Color.secondary.opacity(0.14))

            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .transition(.opacity.animation(.easeOut(duration: 0.22)))
            }
        }
        .task(id: url) {
            guard let url else {
                image = nil
                return
            }
            image = await EmbyImageLoader.shared.loadImage(from: url)
        }
    }
}
