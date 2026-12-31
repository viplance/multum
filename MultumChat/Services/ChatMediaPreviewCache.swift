import SwiftUI
import AVFoundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

private struct ChatIsScrollingKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var chatIsScrolling: Bool {
        get { self[ChatIsScrollingKey.self] }
        set { self[ChatIsScrollingKey.self] = newValue }
    }
}

/// Serial decoding away from the main actor, with a bounded in-memory cache and HEIC disk cache.
actor ChatMediaPreviewCache {
    static let shared = ChatMediaPreviewCache()
    static let maxDiskCacheMBKey = "multum.mediaPreviewCache.maxMB"
    static let maxDiskCacheAgeDaysKey = "multum.mediaPreviewCache.maxAgeDays"
    static let defaultMaxDiskCacheMB = 256
    static let defaultMaxDiskCacheAgeDays = 30

    static var maxDiskCacheMB: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: maxDiskCacheMBKey)
            return stored > 0 ? stored : defaultMaxDiskCacheMB
        }
        set {
            UserDefaults.standard.set(max(16, newValue), forKey: maxDiskCacheMBKey)
        }
    }

    static var maxDiskCacheAgeDays: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: maxDiskCacheAgeDaysKey)
            return stored > 0 ? stored : defaultMaxDiskCacheAgeDays
        }
        set {
            UserDefaults.standard.set(max(1, newValue), forKey: maxDiskCacheAgeDaysKey)
        }
    }

    private let images: NSCache<NSURL, CGImage> = {
        let cache = NSCache<NSURL, CGImage>()
        cache.totalCostLimit = 64 * 1_024 * 1_024
        cache.countLimit = 240
        return cache
    }()

    private static let diskCacheDir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("MultumChat/media_previews", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private var pending: [URL: Task<CGImage?, Never>] = [:]
    private var lastDecode: Task<CGImage?, Never>?
    private var writesSincePrune = 0

    func image(for url: URL, isVideo: Bool) async -> CGImage? {
        if let image = images.object(forKey: url as NSURL) { return image }
        guard !Task.isCancelled else { return nil }
        if let task = pending[url] { return await task.value }
        let previous = lastDecode
        let diskURL = Self.diskCacheURL(for: url)
        let task = Task { () -> CGImage? in
            // Keep decoder concurrency bounded even while asynchronous video extraction suspends.
            _ = await previous?.value
            if FileManager.default.fileExists(atPath: diskURL.path),
               let cached = Self.decodeImage(url: diskURL) {
                return cached
            }
            guard let decoded = await Self.decode(url: url, isVideo: isVideo) else { return nil }
            Self.writeHEICThumbnail(decoded, to: diskURL, quality: 0.75)
            return decoded
        }
        pending[url] = task
        lastDecode = task
        let image = await task.value
        pending[url] = nil
        if pending.isEmpty { lastDecode = nil }
        if let image {
            images.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
            writesSincePrune += 1
            if writesSincePrune >= 20 {
                writesSincePrune = 0
                pruneDiskCache()
            }
        }
        return image
    }

    func pruneDiskCache() {
        let fm = FileManager.default
        let maxBytes = Int64(Self.maxDiskCacheMB) * 1_024 * 1_024
        let cutoffDate = Date().addingTimeInterval(-Double(Self.maxDiskCacheAgeDays) * 86_400)
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let urls = try? fm.contentsOfDirectory(at: Self.diskCacheDir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return
        }
        struct Entry {
            let url: URL
            let size: Int64
            let modified: Date
        }
        var kept: [Entry] = []
        var totalSize: Int64 = 0
        for url in urls {
            guard let vals = try? url.resourceValues(forKeys: Set(keys)),
                  vals.isRegularFile == true else { continue }
            let modified = vals.contentModificationDate ?? .distantPast
            let size = Int64(vals.fileSize ?? 0)
            if modified < cutoffDate {
                try? fm.removeItem(at: url)
                continue
            }
            kept.append(Entry(url: url, size: size, modified: modified))
            totalSize += size
        }
        if totalSize > maxBytes {
            kept.sort { $0.modified < $1.modified }
            for entry in kept {
                if totalSize <= maxBytes { break }
                try? fm.removeItem(at: entry.url)
                totalSize -= entry.size
            }
        }
    }

    func clearCache() {
        images.removeAllObjects()
        try? FileManager.default.removeItem(at: Self.diskCacheDir)
        try? FileManager.default.createDirectory(at: Self.diskCacheDir, withIntermediateDirectories: true)
    }

    private static func diskCacheURL(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.path.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return diskCacheDir.appendingPathComponent("\(hex).heic")
    }

    private static func decode(url: URL, isVideo: Bool) async -> CGImage? {
        if isVideo {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 720, height: 720)
            return try? await generator.image(at: .zero).image
        }
        return decodeImage(url: url)
    }

    private static func decodeImage(url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    /// Writes a CGImage preview to disk as HEIC (falls back to JPEG if HEIC encoding is unavailable).
    @discardableResult
    static func writeHEICThumbnail(_ image: CGImage, to url: URL, quality: CGFloat = 0.75) -> Bool {
        let heicID = UTType.heic.identifier as CFString
        let options: CFDictionary = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        if let dest = CGImageDestinationCreateWithURL(url as CFURL, heicID, 1, nil) {
            CGImageDestinationAddImage(dest, image, options)
            if CGImageDestinationFinalize(dest) { return true }
        }
        let jpegID = UTType.jpeg.identifier as CFString
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, jpegID, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, image, options)
        return CGImageDestinationFinalize(dest)
    }
}
