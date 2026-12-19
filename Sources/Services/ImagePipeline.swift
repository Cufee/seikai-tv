import Foundation
import ImageIO
import SwiftUI

/// Each grant has its own in-memory cache, including any pending downloads.
public actor ImagePipeline {
    @MainActor static var shared = ImagePipeline()

    /// Decoded images. `NSCache` is thread-safe, so views read it directly without hopping to the actor.
    private nonisolated(unsafe) let cache = NSCache<NSString, PlatformImage>()
    private let client: SeikaiClient?
    private var inFlight: [String: Task<PlatformImage, Error>] = [:]
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private let maximumDownloads = 3
    private let cooldowns = NSCache<NSURL, NSDate>()

    init(client: SeikaiClient? = nil) {
        self.client = client
        cooldowns.countLimit = 256
        cache.countLimit = 400
        cache.totalCostLimit = 150 * 1024 * 1024 // 150 MB decoded bitmap budget
    }

    private nonisolated static func bucket(_ maxPixelSize: CGFloat) -> Int {
        Int((maxPixelSize / 100.0).rounded(.up) * 100.0)
    }

    /// An already decoded image, if there is one. Synchronous, so a view coming back on screen (a tab
    /// switch, a row scrolling back) draws its artwork in the same frame instead of flashing a placeholder.
    public nonisolated func cachedImage(for url: URL, maxPixelSize: CGFloat) -> PlatformImage? {
        cache.object(forKey: "\(url.absoluteString)#\(Self.bucket(maxPixelSize))" as NSString)
    }

    public func image(for url: URL, maxPixelSize: CGFloat) async -> PlatformImage? {
        var failures = 0, waits = 0
        var waitedForThumbnail = false
        while !Task.isCancelled {
            var delay = 1
            do {
                return try await attempt(url, maxPixelSize: maxPixelSize)
            } catch let retry as SeikaiClient.ImageRetry {
                // A busy server may not have tried the image provider yet.
                if retry.busy { waits += 1 } else { failures += 1 }
                delay = retry.seconds
            } catch let error as URLError where [.timedOut, .networkConnectionLost, .cannotConnectToHost].contains(error.code) {
                failures += 1
            } catch {
                return nil
            }
            guard failures < 3, waits <= 6 else { return nil }
            // Active stills can outlive the server's one-minute negative cache.
            // Only a visible consumer waits this long, at most once per visit.
            if delay > 15 {
                guard !waitedForThumbnail, delay <= 60, url.path.hasPrefix("/v1/thumbnails/"),
                      !url.path.hasSuffix("/saved") else { return nil }
                waitedForThumbnail = true
            }
            if failures > 1 { delay = max(delay, 2) }
            do { try await Task.sleep(for: .seconds(delay)) } catch { return nil }
        }
        return nil
    }

    private func attempt(_ url: URL, maxPixelSize: CGFloat) async throws -> PlatformImage? {
        guard let client else { return nil }
        let bucket = Self.bucket(maxPixelSize)
        let key = "\(url.absoluteString)#\(bucket)"
        // Only a live transfer occupies a slot. Recheck the cache and shared request
        // after waiting, as another card may have filled either in the meantime.
        defer {
            if inFlight.count < maximumDownloads, !waiting.isEmpty { waiting.removeFirst().resume() }
        }
        while true {
            try Task.checkCancellation()
            if let hit = cache.object(forKey: key as NSString) { return hit }
            if let existing = inFlight[key] { return try await existing.value }
            if let deadline = cooldowns.object(forKey: url as NSURL), deadline.timeIntervalSinceNow > 0 {
                let remaining = Int(exactly: ceil(deadline.timeIntervalSinceNow)) ?? Int.max
                throw SeikaiClient.ImageRetry(seconds: max(1, remaining), busy: true)
            }
            if inFlight.count < maximumDownloads { break }
            await withCheckedContinuation { waiting.append($0) }
        }
        let task = Task.detached(priority: .userInitiated) { () throws -> PlatformImage in
            let data = try await client.image(url)
            guard let image = Self.downsample(data: data, maxPixelSize: CGFloat(bucket)) else {
                throw SeikaiClient.ImageRetry(seconds: 1, busy: false)
            }
            return image
        }
        inFlight[key] = task
        defer { inFlight[key] = nil }
        do {
            let image = try await task.value
            cache.setObject(image, forKey: key as NSString, cost: image.decodedByteCount)
            cooldowns.removeObject(forKey: url as NSURL)
            return image
        } catch let retry as SeikaiClient.ImageRetry {
            // A newly mounted copy must also honor a pending Retry-After.
            cooldowns.setObject(NSDate(timeIntervalSinceNow: Double(retry.seconds)), forKey: url as NSURL)
            throw retry
        }
    }

    public func prefetch(urls: [URL], maxPixelSize: CGFloat) {
        Task(priority: .utility) {
            for url in urls.prefix(64) {
                // Leave room for visible cards. Only a visible consumer retries a miss.
                guard inFlight.count < maximumDownloads - 1 else { return }
                _ = try? await attempt(url, maxPixelSize: maxPixelSize)
            }
        }
    }

    public func clearAll() {
        cache.removeAllObjects()
    }

    private nonisolated static func downsample(data: Data, maxPixelSize: CGFloat) -> PlatformImage? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts as CFDictionary) else {
            return PlatformImage(data: data)
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, Int(maxPixelSize)),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return PlatformImage(data: data)
        }
        return PlatformImage.decoded(cgImage)
    }
}

/// Lightweight SwiftUI view backed by `ImagePipeline` with clean placeholder fallback.
public struct CachedArtworkView<Placeholder: View>: View {
    public let urlString: String?
    public let maxPixelSize: CGFloat
    public let contentMode: ContentMode
    @ViewBuilder public let placeholder: () -> Placeholder

    /// The image last loaded, with the address it belongs to.
    @State private var loaded: (id: String, image: PlatformImage)?
    private var loadID: String? { urlString.map { "\($0)#\(maxPixelSize)" } }

    public init(
        urlString: String?,
        maxPixelSize: CGFloat = 600,
        contentMode: ContentMode = .fill,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.urlString = urlString
        self.maxPixelSize = maxPixelSize
        self.contentMode = contentMode
        self.placeholder = placeholder
    }

    /// What to draw right now: the loaded image if it is for this address, otherwise whatever the memory
    /// cache already holds.
    private var image: PlatformImage? {
        guard let urlString else { return nil }
        if let loaded, loaded.id == loadID { return loaded.image }
        return URL(string: urlString).flatMap { ImagePipeline.shared.cachedImage(for: $0, maxPixelSize: maxPixelSize) }
    }

    public var body: some View {
        ZStack {
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                placeholder()
            }
        }
        .task(id: loadID) {
            // Also when the memory cache already had the image: the cache drops entries under pressure,
            // and a view that only read from it would fall back to its placeholder with nothing to
            // bring the image back. Holding it here keeps it for as long as the view is on screen.
            guard let loadID, let urlString, let url = URL(string: urlString), loaded?.id != loadID else { return }
            if let fetched = await ImagePipeline.shared.image(for: url, maxPixelSize: maxPixelSize), !Task.isCancelled {
                loaded = (loadID, fetched)
            }
        }
    }
}
