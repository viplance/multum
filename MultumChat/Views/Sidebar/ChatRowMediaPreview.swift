import OSLog
import SwiftUI
import ImageIO
import AVFoundation
import Lottie
import MultumCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Last-message line of a chat row: text, or tiny media thumbnails for media-only messages.
struct ChatRowPreviewContent: View {
    @Environment(AppState.self) private var appState
    let conversation: Conversation

    @State private var media: ChatRowMedia?

    private var preview: String {
        let raw = conversation.lastMessagePreview
        if conversation.providerID == .email {
            let cleaned = Self.stripHTMLPreview(raw)
            if let addr = conversation.senderAddress?.trimmingCharacters(in: .whitespacesAndNewlines), !addr.isEmpty {
                return cleaned.isEmpty ? addr : "\(addr): \(cleaned)"
            }
            return cleaned
        }
        return raw
    }

    private static let htmlPreviewCache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 400
        return cache
    }()

    static func stripHTMLPreview(_ raw: String) -> String {
        let cacheKey = raw as NSString
        if let cached = htmlPreviewCache.object(forKey: cacheKey) {
            return cached as String
        }
        let lower = raw.prefix(1000).lowercased()
        let looksHTML = lower.contains("<!doctype") || lower.contains("<html") || lower.contains("<head")
            || lower.contains("<style") || lower.contains("<body") || lower.contains("<table")
            || lower.contains("<div") || lower.contains("<p>") || lower.contains("<br")
        guard looksHTML else {
            let plain = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            htmlPreviewCache.setObject(plain as NSString, forKey: cacheKey)
            return plain
        }

        var text = raw
        // Drop comments, style, script, and head blocks.
        let blocks = [
            "<!--[\\s\\S]*?-->",
            "<head\\b[^>]*>[\\s\\S]*?</head>",
            "<style\\b[^>]*>[\\s\\S]*?</style>",
            "<script\\b[^>]*>[\\s\\S]*?</script>",
            "<!DOCTYPE[^>]*>",
            "<[^>]+>"
        ]
        for pattern in blocks {
            text = text.replacingOccurrences(of: pattern, with: " ", options: [.regularExpression, .caseInsensitive])
        }
        // Handle previews truncated in SQLite before the closing '>' or '</style>'.
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedLower = trimmed.lowercased()
        if trimmedLower.hasPrefix("<!doctype") || trimmedLower.hasPrefix("<html")
            || trimmedLower.hasPrefix("<head") || trimmedLower.hasPrefix("<style")
            || trimmedLower.hasPrefix("body{") || trimmedLower.hasPrefix("body {")
            || trimmed.contains("font-family:") {
            htmlPreviewCache.setObject("" as NSString, forKey: cacheKey)
            return ""
        }
        let entities: [(String, String)] = [
            ("&nbsp;", " "), ("&zwnj;", " "), ("&zwj;", " "), ("&shy;", ""),
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"),
            ("&mdash;", "—"), ("&ndash;", "–"), ("&hellip;", "…"),
            ("&copy;", "©"), ("&reg;", "®"), ("&trade;", "™"),
            ("&laquo;", "«"), ("&raquo;", "»"),
            ("&lsquo;", "‘"), ("&rsquo;", "’"),
            ("&ldquo;", "“"), ("&rdquo;", "”"),
            ("&bull;", "•"), ("&middot;", "·")
        ]
        for (entity, replacement) in entities {
            text = text.replacingOccurrences(of: entity, with: replacement, options: .caseInsensitive)
        }
        // Decode numeric decimal (&#8199;) and hex (&#xa0;) HTML entities.
        if text.contains("&#"),
           let regex = try? NSRegularExpression(pattern: "&#(?:[xX]([0-9a-fA-F]+)|(\\d+));") {
            let ns = NSMutableString(string: text)
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                let codePoint: UInt32?
                if match.range(at: 1).location != NSNotFound {
                    let hex = ns.substring(with: match.range(at: 1))
                    codePoint = UInt32(hex, radix: 16)
                } else if match.range(at: 2).location != NSNotFound {
                    let dec = ns.substring(with: match.range(at: 2))
                    codePoint = UInt32(dec, radix: 10)
                } else {
                    codePoint = nil
                }
                guard let cp = codePoint else { continue }
                let replacement: String
                switch cp {
                case 0x00A0, 0x2000...0x200A, 0x202F, 0x205F, 0x3000:
                    replacement = " "
                case 0x00AD, 0x200B...0x200F, 0x202A...0x202E, 0x2060, 0xFEFF:
                    replacement = ""
                default:
                    if let scalar = UnicodeScalar(cp) {
                        replacement = String(scalar)
                    } else {
                        continue
                    }
                }
                ns.replaceCharacters(in: match.range, with: replacement)
            }
            text = ns as String
        }
        let result = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        htmlPreviewCache.setObject(result as NSString, forKey: cacheKey)
        return result
    }

    private var mediaRefreshID: String {
        "\(conversation.id)|\(conversation.lastMessageAt.timeIntervalSince1970)|\(conversation.lastMessagePreview)|\(appState.mediaDownloadRevision)"
    }

    /// Sender prefix ("Name: ") and whether the remainder is an attachment label.
    private var split: (prefix: String, isAttachment: Bool) {
        var prefix = ""
        var rest = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = rest.range(of: ": ") {
            prefix = String(rest[..<r.upperBound])
            rest = String(rest[r.upperBound...])
        }
        let lower = rest.lowercased()
        let isMediaPlaceholder = rest.hasPrefix("📎")
            || rest.hasPrefix("📷")
            || rest.hasPrefix("🎥")
            || rest.hasPrefix("🖼")
            || rest.hasPrefix("🎬")
            || lower == "sticker"
            || lower == "photo"
            || lower == "[photo]"
            || lower == "фото"
            || lower == "video"
            || lower == "[video]"
            || lower == "видео"
        return (prefix, isMediaPlaceholder)
    }

    private var isVoiceMessagePreview: Bool {
        let trimmed = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        let body: String
        if let r = trimmed.range(of: ": ") {
            body = String(trimmed[r.upperBound...])
        } else {
            body = trimmed
        }
        let normalized = body
            .replacingOccurrences(of: "📎", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let matches: Set<String> = [
            "voice message.ogg",
            "voice_message.ogg",
            "voice message",
            "[voice message]",
            "audio message",
            "[audio]",
            "🎤 voice message",
            "голосовое сообщение"
        ]
        return matches.contains(normalized)
            || (normalized.hasPrefix("voice") && (normalized.hasSuffix(".ogg") || normalized.hasSuffix(".opus") || normalized.hasSuffix(".m4a")))
    }

    var body: some View {
        Group {
            if let media, !media.isEmpty {
                HStack(spacing: 3) {
                    if !split.prefix.isEmpty {
                        Text(split.prefix)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    ForEach(media.images) { ChatRowThumbnailView(item: $0) }
                    if media.imageTotal > ChatRowMedia.maxPerGroup {
                        Text("(\(media.imageTotal))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(media.videos) { ChatRowThumbnailView(item: $0) }
                    if media.videoTotal > ChatRowMedia.maxPerGroup {
                        Text("(\(media.videoTotal))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if isVoiceMessagePreview {
                HStack(spacing: 4) {
                    if !split.prefix.isEmpty {
                        Text(split.prefix)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Image(systemName: "waveform")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(L("Voice message"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else if split.isAttachment && (preview.lowercased().contains("photo") || preview.lowercased().contains("фото") || preview.lowercased().contains("video") || preview.lowercased().contains("видео")) {
                Color.clear
                    .frame(height: 1)
            } else {
                Text(TGSStickerDecoder.humanReadablePreview(preview))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .task(id: mediaRefreshID) {
            let log = Logger(subsystem: "enotix.MultumChat", category: "ChatRowDiag")
            let isTarget = conversation.title.contains("Чебуреки")
            if isTarget {
                log.info("task start title=\(conversation.title, privacy: .public) split=\(split.isAttachment) preview=\(preview, privacy: .public) key=\(mediaRefreshID, privacy: .public)")
            }
            guard split.isAttachment else {
                if isTarget { log.warning("exit: split.isAttachment is false") }
                media = nil
                return
            }
            let key = mediaRefreshID as NSString
            if let cached = ChatRowMediaCache.shared.object(forKey: key) {
                media = cached.value
                if isTarget { log.info("cache hit imgs=\(cached.value.images.count) vids=\(cached.value.videos.count)") }
            }
            let attachments: [MessageAttachment]
            if conversation.id == appState.selectedConversationID,
               let lastGroup = MediaGalleryGrouper.groupMessages(appState.messages).last,
               lastGroup.messages.contains(where: { !$0.attachments.isEmpty }) {
                attachments = lastGroup.messages.flatMap(\.attachments)
                if isTarget { log.info("source=selectedGallery count=\(attachments.count)") }
            } else {
                attachments = await appState.latestMediaOnlyAttachments(conversationID: conversation.id)
                if isTarget { log.info("source=store count=\(attachments.count)") }
            }
            guard !Task.isCancelled else {
                if isTarget { log.warning("exit: task cancelled after fetch") }
                return
            }
            let built = ChatRowMedia(attachments: attachments)
            if isTarget {
                log.info("built imgs=\(built.images.count) vids=\(built.videos.count) firstPath=\(built.images.first?.path ?? "nil", privacy: .public)")
            }
            ChatRowMediaCache.shared.setObject(ChatRowMediaBox(built), forKey: key)
            media = built
        }
    }
}

// MARK: - Model

struct ChatRowMediaItem: Identifiable, Hashable {
    enum Kind { case image, video, sticker }
    let id: UUID
    let kind: Kind
    let path: String?
    let thumbnailPath: String?
    let isAnimatedSticker: Bool
    let isRoundVideo: Bool
}

struct ChatRowMedia {
    static let maxPerGroup = 5

    let images: [ChatRowMediaItem]
    let videos: [ChatRowMediaItem]
    let imageTotal: Int
    let videoTotal: Int

    var isEmpty: Bool { images.isEmpty && videos.isEmpty }

    init(attachments: [MessageAttachment]) {
        var imgs: [ChatRowMediaItem] = []
        var vids: [ChatRowMediaItem] = []
        for a in attachments {
            let sticker = TGSStickerDecoder.isAnimatedSticker(filename: a.filename, mimeType: a.mimeType)
            let kind: ChatRowMediaItem.Kind
            if sticker { kind = .sticker }
            else if AttachmentBubbleCard.isImageFile(a) { kind = .image }
            else if AttachmentBubbleCard.isVideoFile(a) { kind = .video }
            else { continue }
            let item = ChatRowMediaItem(id: a.id, kind: kind, path: a.localPath,
                                        thumbnailPath: a.thumbnailPath, isAnimatedSticker: sticker,
                                        isRoundVideo: a.isRoundVideo)
            if kind == .video { vids.append(item) } else { imgs.append(item) }
        }
        imageTotal = imgs.count
        videoTotal = vids.count
        images = Self.sample(imgs)
        videos = Self.sample(vids)
    }

    /// Up to 5 evenly spaced items including first and last (10 items → 1, 3, 5, 7, 10).
    static func sample(_ items: [ChatRowMediaItem]) -> [ChatRowMediaItem] {
        let n = items.count
        guard n > maxPerGroup else { return items }
        return (0..<maxPerGroup).map { items[($0 * (n - 1)) / (maxPerGroup - 1)] }
    }
}

private final class ChatRowMediaBox {
    let value: ChatRowMedia
    init(_ v: ChatRowMedia) { value = v }
}

private enum ChatRowMediaCache {
    nonisolated(unsafe) static let shared: NSCache<NSString, ChatRowMediaBox> = {
        let c = NSCache<NSString, ChatRowMediaBox>()
        c.countLimit = 300
        return c
    }()
}

// MARK: - Thumbnail view

struct ChatRowThumbnailView: View {
    let item: ChatRowMediaItem
    private static let side: CGFloat = 22

    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 2)
                    .resizable()
                    .aspectRatio(contentMode: item.kind == .sticker ? .fit : .fill)
            } else {
                Rectangle().fill(Color.secondary.opacity(0.15))
                Image(systemName: failed ? placeholderSymbol : "photo")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            if item.kind == .video, image != nil {
                Image(systemName: "play.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.white)
                    .shadow(radius: 1.5)
            }
        }
        .frame(width: Self.side, height: Self.side)
        .clipShape(RoundedRectangle(cornerRadius: item.isRoundVideo ? Self.side / 2 : 5, style: .continuous))
        .task(id: item.id) {
            if let cached = ChatRowThumbnailLoader.cached(item) { image = cached; return }
            let loaded = await ChatRowThumbnailLoader.load(item)
            guard !Task.isCancelled else { return }
            image = loaded
            failed = loaded == nil
        }
    }

    private var placeholderSymbol: String {
        switch item.kind {
        case .video: return "video.fill"
        case .sticker: return "face.smiling"
        case .image: return "photo"
        }
    }
}

// MARK: - Loader (downsampled, cached, off the main thread)

private struct SendableCGImage: @unchecked Sendable { let image: CGImage? }

enum ChatRowThumbnailLoader {
    private static let maxPixel = 64 // 28pt @2x, rounded up
    nonisolated(unsafe) private static let cache: NSCache<NSString, CGImage> = {
        let c = NSCache<NSString, CGImage>()
        c.countLimit = 1000
        c.totalCostLimit = 24 * 1024 * 1024
        return c
    }()

    private static func key(_ item: ChatRowMediaItem) -> NSString { item.id.uuidString as NSString }

    static func cached(_ item: ChatRowMediaItem) -> CGImage? { cache.object(forKey: key(item)) }

    static func load(_ item: ChatRowMediaItem) async -> CGImage? {
        let result: CGImage?
        if item.isAnimatedSticker {
            result = await renderTGS(item)
        } else {
            result = await Task.detached(priority: .utility) { () -> SendableCGImage in
                SendableCGImage(image: decode(item))
            }.value.image
        }
        if let result {
            cache.setObject(result, forKey: key(item), cost: result.bytesPerRow * result.height)
        }
        return result
    }

    private static func existing(_ path: String?) -> URL? {
        guard let path, !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    private static func downsample(_ url: URL) -> CGImage? {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts as CFDictionary) else { return nil }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary)
    }

    private static func decode(_ item: ChatRowMediaItem) -> CGImage? {
        switch item.kind {
        case .image, .sticker:
            if let url = existing(item.path), let img = downsample(url) { return img }
            if let url = existing(item.thumbnailPath) { return downsample(url) }
            return nil
        case .video:
            if let url = existing(item.thumbnailPath), let img = downsample(url) { return img }
            guard let url = existing(item.path) else { return nil }
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: maxPixel, height: maxPixel)
            do {
                return try gen.copyCGImage(at: .zero, actualTime: nil)
            } catch {
                let firstError = error.localizedDescription
                do {
                    return try gen.copyCGImage(at: CMTime(seconds: 0.1, preferredTimescale: 600), actualTime: nil)
                } catch {
                    Logger(subsystem: "enotix.MultumChat", category: "ChatRowMediaPreview")
                        .error("Video thumbnail decode failed path=\(url.lastPathComponent, privacy: .public) t0=\(firstError, privacy: .public) t01=\(error.localizedDescription, privacy: .public)")
                    return nil
                }
            }
        }
    }

    @MainActor
    private static func renderTGS(_ item: ChatRowMediaItem) async -> CGImage? {
        if let url = existing(item.thumbnailPath), let img = downsample(url) { return img }
        guard let url = existing(item.path) else { return nil }
        let path = url.path
        var animation = TGSAnimationCache.shared.animation(for: path)
        if animation == nil {
            animation = await Task.detached(priority: .utility) { () -> LottieAnimation? in
                guard let json = try? TGSStickerDecoder.decompress(at: url) else { return nil }
                return try? LottieAnimation.from(data: json)
            }.value
            if let animation { TGSAnimationCache.shared.store(animation, for: path) }
        }
        guard let animation else { return nil }
        let side = CGFloat(maxPixel)
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        let view = LottieAnimationView(animation: animation, configuration: LottieConfiguration(renderingEngine: .mainThread))
        view.frame = rect
        view.currentProgress = 0
        #if os(macOS)
        view.wantsLayer = true
        view.layoutSubtreeIfNeeded()
        view.forceDisplayUpdate()
        guard let layer = view.layer else { return nil }
        layer.frame = rect
        layer.layoutSublayers()
        let width = Int(side)
        let height = Int(side)
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        // Flip vertically when Lottie's CALayer tree is geometry-flipped (top-left origin).
        if layer.isGeometryFlipped {
            ctx.translateBy(x: 0, y: side)
            ctx.scaleBy(x: 1, y: -1)
        }
        layer.render(in: ctx)
        return ctx.makeImage()
        #else
        view.layoutIfNeeded()
        view.forceDisplayUpdate()
        let renderer = UIGraphicsImageRenderer(size: rect.size)
        return renderer.image { ctx in view.layer.render(in: ctx.cgContext) }.cgImage
        #endif
    }
}
