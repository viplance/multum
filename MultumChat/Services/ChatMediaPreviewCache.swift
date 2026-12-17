import SwiftUI
import AVFoundation
import ImageIO

private struct ChatIsScrollingKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var chatIsScrolling: Bool {
        get { self[ChatIsScrollingKey.self] }
        set { self[ChatIsScrollingKey.self] = newValue }
    }
}

/// Serial decoding away from the main actor, with a bounded cache shared across row lifetimes.
actor ChatMediaPreviewCache {
    static let shared = ChatMediaPreviewCache()
    private let images: NSCache<NSURL, CGImage> = {
        let cache = NSCache<NSURL, CGImage>()
        cache.totalCostLimit = 32 * 1_024 * 1_024
        cache.countLimit = 120
        return cache
    }()

    private var pending: [URL: Task<CGImage?, Never>] = [:]
    private var lastDecode: Task<CGImage?, Never>?

    func image(for url: URL, isVideo: Bool) async -> CGImage? {
        if let image = images.object(forKey: url as NSURL) { return image }
        guard !Task.isCancelled else { return nil }
        if let task = pending[url] { return await task.value }
        let previous = lastDecode
        let task = Task {
            // Keep decoder concurrency bounded even while asynchronous video extraction suspends.
            _ = await previous?.value
            return await Self.decode(url: url, isVideo: isVideo)
        }
        pending[url] = task
        lastDecode = task
        let image = await task.value
        pending[url] = nil
        if pending.isEmpty { lastDecode = nil }
        if let image {
            images.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
        }
        return image
    }

    private static func decode(url: URL, isVideo: Bool) async -> CGImage? {
        if isVideo {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 720, height: 720)
            return try? await generator.image(at: .zero).image
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }
}
