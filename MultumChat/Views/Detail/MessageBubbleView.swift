import AVFoundation
import AVKit
import ImageIO
import SwiftUI
import Translation
import MultumCore
import MultumProviders
#if os(macOS)
import AppKit
#else
import UIKit
#endif

private struct QuoteMediaThumbnailView: View {
    let attachment: MessageAttachment
    let isVideo: Bool
    @State private var thumb: Image?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.black.opacity(0.35))
            if let thumb {
                thumb
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: isVideo ? "play.rectangle.fill" : "photo")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.85))
            }
            if isVideo && thumb != nil {
                Circle()
                    .fill(Color.black.opacity(0.5))
                    .frame(width: 16, height: 16)
                    .overlay(
                        Image(systemName: "play.fill")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(.white)
                            .offset(x: 0.5)
                    )
            }
        }
        .frame(width: 28, height: 28)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .task(id: attachment.localPath ?? attachment.id.uuidString) {
            guard let path = attachment.localPath, !path.isEmpty else { return }
            let url = URL(fileURLWithPath: path)
            if let cg = await ChatMediaPreviewCache.shared.image(for: url, isVideo: isVideo),
               !Task.isCancelled {
                thumb = Image(decorative: cg, scale: 1.0)
            }
        }
    }
}

struct MessageBubbleView: View {
    let message: Message
    let brandHex: String
    let showSenderName: Bool
    var quotedMessage: Message? = nil
    var downloadingAttachmentIDs: Set<UUID> = []
    var attachmentErrors: [UUID: String] = [:]
    var galleryItems: [MediaGalleryItem]? = nil
    var chatAreaWidth: CGFloat = 680
    let onReply: () -> Void
    var onSenderTap: (() -> Void)? = nil
    var onMentionTap: ((MessageMention) -> Void)? = nil
    var onQuoteTap: (() -> Void)? = nil
    var isQuoteTargetHighlighted = false
    var onReact: ((String) -> Void)? = nil
    var onReactItem: ((Message, String) -> Void)? = nil
    var reactionRevealToken: UUID? = nil
    var onRevealReactions: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    var onEdit: (() -> Void)? = nil
    var onRetry: (() -> Void)? = nil
    var onDownloadAttachment: ((MessageAttachment) -> Void)? = nil
    var onPreviewAttachment: ((MessageAttachment, URL) -> Void)? = nil
    var onSaveAttachment: ((MessageAttachment, URL) -> Void)? = nil
    var isSelectionMode: Bool = false
    var isMessageSelected: Bool = false
    var selectedAttachmentIDs: Set<UUID> = []
    var onToggleSelectMessage: (() -> Void)? = nil
    var onForwardMessage: (() -> Void)? = nil
    var onTogglePin: (() -> Void)? = nil
    var isAutoTranslateEnabled: Bool = false
    var autoTranslateTargetLanguage: String? = nil
    var onTranslate: ((String?) -> Void)? = nil
    var onToggleShowOriginal: (() -> Void)? = nil
    var isShowingOriginal: Bool = false
    @State private var locallyShowingOriginal = false
    var onToggleSelectAttachment: ((MessageAttachment) -> Void)? = nil
    var onForwardAttachment: ((MessageAttachment) -> Void)? = nil
    var dragPayload: String? = nil
    var attachmentDragPayloads: [UUID: String] = [:]
    @Environment(\.supportedReactions) private var supportedReactions
    @Environment(\.locale) private var locale
    var showProviderBadge: Bool = false
    var providerDescriptor: ProviderDescriptor? = nil
    @AppStorage("collapseLongMessages") private var collapseLongMessages = true
    @State private var reactionUsageVersion = 0
    @State private var emailExpanded = false
    @State private var emailCanExpand = false
    @State private var showSystemTranslation = false

    @MainActor
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    private final class LinkifiedBox: NSObject {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    @MainActor
    private static let linkifiedCache: NSCache<NSString, LinkifiedBox> = {
        let cache = NSCache<NSString, LinkifiedBox>()
        cache.countLimit = 400
        return cache
    }()

    @MainActor
    private static let markdownLinkRegex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\((https?://[^)\s]+)\)"#)

    @MainActor
    private static func linkifiedBody(_ text: String, isOutgoing: Bool) -> AttributedString {
        guard !text.isEmpty else { return AttributedString(text) }
        guard text.contains("://") || text.contains("www.") || text.contains(".") || text.contains("@") else {
            return AttributedString(text)
        }
        let cacheKey = "\(isOutgoing ? 1 : 0):\(text)" as NSString
        if let cached = linkifiedCache.object(forKey: cacheKey) {
            return cached.value
        }

        let nsText = text as NSString
        let matches = markdownLinkRegex?.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length)) ?? []
        let result: AttributedString
        if matches.isEmpty {
            result = plainLinkifiedSegment(text, isOutgoing: isOutgoing)
        } else {
            var combined = AttributedString()
            var cursor = 0
            for match in matches {
                if match.range.location > cursor {
                    let prefix = nsText.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                    combined.append(plainLinkifiedSegment(prefix, isOutgoing: isOutgoing))
                }
                let anchor = nsText.substring(with: match.range(at: 1))
                let urlStr = nsText.substring(with: match.range(at: 2))
                var linkPart = AttributedString(anchor)
                if let url = URL(string: urlStr) {
                    linkPart.link = url
                    linkPart.underlineStyle = .single
                    linkPart.foregroundColor = isOutgoing ? .white : .accentColor
                }
                combined.append(linkPart)
                cursor = match.range.location + match.range.length
            }
            if cursor < nsText.length {
                let suffix = nsText.substring(with: NSRange(location: cursor, length: nsText.length - cursor))
                combined.append(plainLinkifiedSegment(suffix, isOutgoing: isOutgoing))
            }
            result = combined
        }

        linkifiedCache.setObject(LinkifiedBox(result), forKey: cacheKey)
        return result
    }

    @MainActor
    private static func plainLinkifiedSegment(_ text: String, isOutgoing: Bool) -> AttributedString {
        var attributed = AttributedString(text)
        guard let detector = linkDetector, !text.isEmpty else {
            return attributed
        }
        let fullRange = NSRange(location: 0, length: (text as NSString).length)
        for match in detector.matches(in: text, options: [], range: fullRange) {
            guard let url = match.url,
                  let swiftRange = Range(match.range, in: text),
                  let attrRange = Range(swiftRange, in: attributed) else {
                continue
            }
            attributed[attrRange].link = url
            attributed[attrRange].underlineStyle = .single
            attributed[attrRange].foregroundColor = isOutgoing ? .white : .accentColor
        }
        return attributed
    }

    @MainActor
    static func reactionScrollAnchor(for messageID: UUID) -> String {
        "message-reactions-\(messageID)"
    }

    private static var reactionImageCache: [String: Image] = [:]

    @MainActor
    private static func reactionEmojiImage(_ emoji: String) -> Image {
        if let cached = reactionImageCache[emoji] {
            return cached
        }
        let pointSize: CGFloat = 17
        let canvas = CGSize(width: 22, height: 22)
        #if os(macOS)
        let nsImage = NSImage(size: canvas, flipped: false) { rect in
            let font = NSFont.systemFont(ofSize: pointSize)
            let attrs: [NSAttributedString.Key: Any] = [.font: font]
            let attrStr = NSAttributedString(string: emoji, attributes: attrs)
            let size = attrStr.size()
            let origin = CGPoint(
                x: (rect.width - size.width) / 2,
                y: (rect.height - size.height) / 2
            )
            attrStr.draw(at: origin)
            return true
        }
        nsImage.isTemplate = false
        let img = Image(nsImage: nsImage)
        #else
        let renderer = UIGraphicsImageRenderer(size: canvas)
        let uiImage = renderer.image { _ in
            let font = UIFont.systemFont(ofSize: pointSize)
            let attrs: [NSAttributedString.Key: Any] = [.font: font]
            let attrStr = NSAttributedString(string: emoji, attributes: attrs)
            let size = attrStr.size()
            let origin = CGPoint(
                x: (canvas.width - size.width) / 2,
                y: (canvas.height - size.height) / 2
            )
            attrStr.draw(at: origin)
        }
        let img = Image(uiImage: uiImage.withRenderingMode(.alwaysOriginal))
        #endif
        reactionImageCache[emoji] = img
        return img
    }

    /// Ensures text-presentation emojis like bare U+2764 (`❤`) render as color emoji (`❤️`)
    /// and strips internal Teams custom emoji suffixes like `catjam;0-eus-d18-...`.
    private static func normalizedReactionEmoji(_ raw: String) -> String {
        if raw == "\u{2764}" { return "\u{2764}\u{FE0F}" }
        return TeamsChatServiceClient.emojiForEmotionKey(raw)
    }

    static func groupedReactions(for reactions: [MessageReaction]) -> [(emoji: String, count: Int, isMine: Bool, imageURL: String?)] {
        var order: [String] = []
        var counts: [String: Int] = [:]
        var seenSenders: [String: Set<String>] = [:]
        var mine: Set<String> = []
        var imageURLs: [String: String] = [:]
        for item in reactions where !item.emoji.isEmpty {
            let emoji = normalizedReactionEmoji(item.emoji)
            if counts[emoji] == nil {
                order.append(emoji)
                counts[emoji] = 0
                seenSenders[emoji] = []
            }
            let senderKey = item.isFromMe ? "__me__" : item.senderID
            if senderKey.isEmpty || seenSenders[emoji]?.insert(senderKey).inserted == true {
                counts[emoji, default: 0] += 1
            }
            if item.isFromMe {
                mine.insert(emoji)
            }
            if imageURLs[emoji] == nil,
               let url = item.imageURL ?? TeamsChatServiceClient.customEmojiImageURL(forEmotionKey: item.emoji) {
                imageURLs[emoji] = url
            }
        }
        return order.map { emoji in
            (emoji: emoji, count: max(1, counts[emoji] ?? 1), isMine: mine.contains(emoji), imageURL: imageURLs[emoji])
        }
    }

    private var groupedReactions: [(emoji: String, count: Int, isMine: Bool, imageURL: String?)] {
        if let items = resolvedGalleryItems {
            var seen = Set<UUID>()
            let distinct = items.map(\.message).filter { seen.insert($0.id).inserted }
            if distinct.count > 1 {
                return []
            }
        }
        return Self.groupedReactions(for: message.reactions)
    }

    private var quoteSenderDisplay: String {
        let fromLocal = quotedMessage?.senderName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !fromLocal.isEmpty { return fromLocal }
        let fromPayload = message.replyToSenderName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !fromPayload.isEmpty { return fromPayload }
        return ""
    }

    @ViewBuilder
    private var quoteContentPreview: some View {
        let fg: Color = message.isOutgoing ? .white.opacity(0.88) : .secondary
        if let q = quotedMessage, let att = q.attachments.first {
            let caption = q.body.trimmingCharacters(in: .whitespacesAndNewlines)
            if AttachmentBubbleCard.isAudioFile(att) {
                HStack(spacing: 4) {
                    Image(systemName: "waveform")
                        .font(.caption2)
                    Text(caption.isEmpty ? L("Voice message") : caption)
                        .font(.caption2)
                        .lineLimit(1)
                }
                .foregroundStyle(fg)
            } else if Self.isQuoteVideoAttachment(att) || Self.isQuoteImageAttachment(att) {
                let isVid = Self.isQuoteVideoAttachment(att)
                HStack(spacing: 6) {
                    QuoteMediaThumbnailView(attachment: att, isVideo: isVid)
                    if !caption.isEmpty {
                        Text(caption)
                            .font(.caption2)
                            .foregroundStyle(fg)
                            .lineLimit(2)
                    } else {
                        Text(L(isVid ? "Video" : "Photo"))
                            .font(.caption2)
                            .foregroundStyle(fg)
                            .lineLimit(1)
                    }
                }
            } else {
                Text(quoteSnippetDisplay)
                    .font(.caption2)
                    .foregroundStyle(fg)
                    .lineLimit(2)
            }
        } else {
            let raw = quoteSnippetDisplay
            let cleaned = raw.replacingOccurrences(of: "📎", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if cleaned == "voice message.ogg" || cleaned == "voice_message.ogg" || cleaned == "voice message" || cleaned == "[voice message]" || (cleaned.hasPrefix("voice") && (cleaned.hasSuffix(".ogg") || cleaned.hasSuffix(".opus") || cleaned.hasSuffix(".m4a"))) {
                HStack(spacing: 4) {
                    Image(systemName: "waveform")
                        .font(.caption2)
                    Text(L("Voice message"))
                        .font(.caption2)
                        .lineLimit(1)
                }
                .foregroundStyle(fg)
            } else if cleaned.hasSuffix(".mp4") || cleaned.hasSuffix(".mov") || cleaned.hasSuffix(".m4v") || cleaned.hasSuffix(".webm") || cleaned.hasSuffix(".avi") || cleaned.hasSuffix(".mkv") {
                HStack(spacing: 4) {
                    Image(systemName: "play.rectangle.fill")
                        .font(.caption2)
                    Text(L("Video"))
                        .font(.caption2)
                        .lineLimit(1)
                }
                .foregroundStyle(fg)
            } else if cleaned.hasSuffix(".jpg") || cleaned.hasSuffix(".jpeg") || cleaned.hasSuffix(".png") || cleaned.hasSuffix(".heic") || cleaned.hasSuffix(".gif") || cleaned.hasSuffix(".webp") {
                HStack(spacing: 4) {
                    Image(systemName: "photo")
                        .font(.caption2)
                    Text(L("Photo"))
                        .font(.caption2)
                        .lineLimit(1)
                }
                .foregroundStyle(fg)
            } else {
                Text(raw)
                    .font(.caption2)
                    .foregroundStyle(fg)
                    .lineLimit(2)
            }
        }
    }

    private static func isQuoteVideoAttachment(_ att: MessageAttachment) -> Bool {
        if att.mimeType.lowercased().hasPrefix("video/") { return true }
        let ext = (att.filename as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "m4v", "webm", "avi", "mkv"].contains(ext)
    }

    private static func isQuoteImageAttachment(_ att: MessageAttachment) -> Bool {
        if att.mimeType.lowercased().hasPrefix("image/") { return true }
        let ext = (att.filename as NSString).pathExtension.lowercased()
        return ["jpg", "jpeg", "png", "heic", "gif", "webp"].contains(ext)
    }

    private var quoteSnippetDisplay: String {
        if let q = quotedMessage {
            let trimmed = q.body.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            if let att = q.attachments.first {
                return TGSStickerDecoder.attachmentPreviewLabel(filename: att.filename, mimeType: att.mimeType)
            }
        }
        let fromPayload = message.replyToPreview?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !fromPayload.isEmpty { return fromPayload }
        return "Original message"
    }

    private var shouldRenderBodyText: Bool {
        let trimmed = message.body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasPrefix("📍 "), message.attachments.contains(where: { MessageLocation(attachment: $0) != nil }) { return false }
        let hasAudio = message.attachments.contains { AttachmentBubbleCard.isAudioFile($0) }
        if hasAudio {
            let normalized = trimmed.lowercased()
            let placeholders: Set<String> = [
                "[voice message]",
                "[audio]",
                "voice message",
                "audio message",
                "🎤 voice message",
                "🎵 audio",
                "voice_message.ogg",
                "voice message.ogg"
            ]
            if placeholders.contains(normalized) {
                return false
            }
        }
        let hasAnimatedSticker = message.attachments.contains { AttachmentBubbleCard.isAnimatedSticker($0) }
        if hasAnimatedSticker {
            let normalized = trimmed.lowercased()
            let placeholders: Set<String> = [
                "[sticker]",
                "sticker",
                "animatedsticker.tgs",
                "📎 animatedsticker.tgs"
            ]
            if placeholders.contains(normalized) {
                return false
            }
        }
        return true
    }

    private var isVoiceOnlyMessage: Bool {
        !message.attachments.isEmpty
            && message.attachments.allSatisfy { AttachmentBubbleCard.isAudioFile($0) }
            && !shouldRenderBodyText
            && message.replyToMessageID == nil
    }

    private var isStickerOnlyMessage: Bool {
        !message.attachments.isEmpty
            && message.attachments.allSatisfy { AttachmentBubbleCard.isAnimatedSticker($0) }
            && !shouldRenderBodyText
            && message.replyToMessageID == nil
    }

    private var isRoundVideoOnlyMessage: Bool {
        message.attachments.count == 1 && message.attachments[0].isRoundVideo && !shouldRenderBodyText
    }

    private var usesFloatingMediaStyle: Bool {
        isStickerOnlyMessage || isRoundVideoOnlyMessage
    }

    private var resolvedGalleryItems: [MediaGalleryItem]? {
        if let galleryItems, galleryItems.count >= 2 {
            return galleryItems
        }
        if message.attachments.count >= 2,
           message.attachments.allSatisfy({ MediaGalleryGrouper.isPhotoOrVideo($0) }) {
            return message.attachments.map { MediaGalleryItem(message: message, attachment: $0) }
        }
        return nil
    }

    private var callEventPresentation: (symbol: String, text: String)? {
        guard message.attachments.isEmpty else { return nil }
        let body = message.body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = body.range(
            of: #"^[^A-Za-z0-9]*(?:incoming|outgoing|outcoming)\s+(video|audio|voice)\s+call\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) else { return nil }
        let prefix = String(body[range])
        guard let titleStart = prefix.range(
            of: #"(?:incoming|outgoing|outcoming)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) else { return nil }
        return (
            prefix.lowercased().contains("video") ? "video.fill" : "speaker.wave.2.fill",
            String(body[titleStart.lowerBound...])
        )
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Color.clear
                .frame(width: 0, height: 0)
                .translationPresentation(isPresented: $showSystemTranslation, text: message.body)
            if message.isOutgoing {
                Spacer(minLength: 48)
                if isSelectionMode {
                    selectionCheckButton
                }
            }

            VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 4) {
                if showSenderName {
                    Button {
                        onSenderTap?()
                    } label: {
                        Text(message.senderName)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color(hex: message.providerID.rawValue == "slack" ? "#6A406F" : brandHex))
                            .padding(.horizontal, 4)
                    }
                    .buttonStyle(.plain)
                    .disabled(onSenderTap == nil)
                    .help(L("Open personal chat"))
                    .accessibilityLabel(message.senderName)
                    .accessibilityIdentifier("chat-sender-name")
                }

                VStack(alignment: (isVoiceOnlyMessage || usesFloatingMediaStyle) ? .trailing : .leading, spacing: (isVoiceOnlyMessage || usesFloatingMediaStyle) ? 2 : 6) {
                    if message.providerID == .email {
                        HStack(spacing: 4) {
                            Spacer(minLength: 0)
                            Text(MessageTimestampFormatter.format(message.timestamp, locale: locale))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            if showProviderBadge {
                                MessengerBadgeView(descriptor: providerDescriptor, fallbackID: message.providerID, size: 12)
                            }
                            if emailCanExpand && collapseLongMessages {
                                EmailExpansionButton(isExpanded: $emailExpanded)
                            }
                            if message.isOutgoing {
                                DeliveryStatusBadge(status: message.deliveryStatus, isOnBrandBackground: true)
                            }
                            if message.isPinned {
                                Image(systemName: "pin.fill").font(.system(size: 9))
                            }
                        }
                    }
                    if message.replyToMessageID != nil || !(message.replyToSenderName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                        Button {
                            onQuoteTap?()
                        } label: {
                            HStack(alignment: .top, spacing: 6) {
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(message.isOutgoing ? Color.white.opacity(0.85) : Color(hex: brandHex))
                                    .frame(width: 3)
                                VStack(alignment: .leading, spacing: 2) {
                                    if !quoteSenderDisplay.isEmpty {
                                        Text(quoteSenderDisplay)
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(message.isOutgoing ? Color.white : Color(hex: brandHex))
                                            .lineLimit(1)
                                    }
                                    quoteContentPreview
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(message.isOutgoing ? Color.black.opacity(0.16) : Color.secondary.opacity(0.1))
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(onQuoteTap == nil)
                        .accessibilityLabel(L("Go to original message"))
                        .accessibilityIdentifier("chat-message-quote")
                    }

                    if let items = resolvedGalleryItems {
                        MediaGalleryGridView(
                            items: items,
                            chatAreaWidth: chatAreaWidth,
                            isOutgoing: message.isOutgoing,
                            brandHex: brandHex,
                            downloadingAttachmentIDs: downloadingAttachmentIDs,
                            selectedAttachmentIDs: selectedAttachmentIDs,
                            isSelectionMode: isSelectionMode,
                            onDownload: { att in onDownloadAttachment?(att) },
                            onPreview: { att, url in onPreviewAttachment?(att, url) },
                            onToggleSelect: { att in onToggleSelectAttachment?(att) },
                            onReactItem: onReactItem,
                            onReactionUsed: { reactionUsageVersion += 1 },
                            messageActionSpecs: { messageActionMenuSpecs() },
                            attachmentDragPayloads: attachmentDragPayloads
                        )
                    } else if !message.attachments.isEmpty {
                        ForEach(message.attachments) { attachment in
                            AttachmentBubbleCard(
                                attachment: attachment,
                                isOutgoing: message.isOutgoing,
                                isDownloading: downloadingAttachmentIDs.contains(attachment.id),
                                isSelected: selectedAttachmentIDs.contains(attachment.id),
                                errorMessage: attachmentErrors[attachment.id],
                                onDownload: { onDownloadAttachment?(attachment) },
                                onPreview: { url in onPreviewAttachment?(attachment, url) },
                                onSave: { url in onSaveAttachment?(attachment, url) },
                                onToggleSelect: { onToggleSelectAttachment?(attachment) },
                                onForward: { onForwardAttachment?(attachment) },
                                dragPayload: attachmentDragPayloads[attachment.id],
                                reactionContextMenu: { AnyView(reactionContextMenuRow) },
                                messageContextMenu: { AnyView(messageActionMenuItems(includeForwardAndSelect: false)) },
                                onReact: onReact,
                                onReactionUsed: { reactionUsageVersion += 1 },
                                messageActionSpecs: { messageActionMenuSpecs(includeForwardAndSelect: false) }
                            )
                        }
                    }

                    if shouldRenderBodyText {
                        if let meetingCard = Self.parseMeetingRecapCard(from: message.body) {
                            let title = meetingCard.title
                            let detail = meetingCard.detail
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 8) {
                                    Image(systemName: "calendar")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(Color.accentColor)
                                    Text(title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                }
                                if let detail {
                                    Divider()
                                    HStack(spacing: 6) {
                                        Image(systemName: "doc.text")
                                            .font(.system(size: 12))
                                            .foregroundStyle(Color.accentColor)
                                        Text(detail)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .padding(.vertical, 10)
                            .padding(.horizontal, 12)
                            .frame(minWidth: 210, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.primary.opacity(0.04))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 1)
                            )
                        } else {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            if let call = callEventPresentation {
                                Image(systemName: call.symbol)
                                    .symbolRenderingMode(.monochrome)
                                    .foregroundStyle(.white)
                            }
                        if message.providerID == .email, EmailHTMLBodyView.looksLikeHTML(message.body) {
                            EmailHTMLBodyView(html: message.body, isExpanded: $emailExpanded, canExpand: $emailCanExpand)
                        } else if message.providerID == .email && (message.body.count > 200 || message.body.contains("\n")) {
                            EmailPlainTextBodyView(text: message.body, isExpanded: $emailExpanded, canExpand: $emailCanExpand)
                                .foregroundStyle(message.isOutgoing ? .white : .primary)
                        } else {
                            Text(mentionedBody)
                                .environment(\.openURL, OpenURLAction { url in
                                    guard url.scheme == "multum", url.host == "mention" else { return .systemAction }
                                    let parts = url.pathComponents.filter { $0 != "/" }
                                    guard parts.count == 2, parts[0] == message.id.uuidString,
                                          let index = Int(parts[1]), let mentions = message.mentions,
                                          mentions.indices.contains(index), let onMentionTap else { return .discarded }
                                    onMentionTap(mentions[index])
                                    return .handled
                                })
                                .lineLimit(nil)
                                // Lazy chat rows must measure the full wrapped body,
                                // including replies whose quote also consumes height.
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("chat-message-body")
                                .accessibilityHint(isQuoteTargetHighlighted ? L("Original message") : "")
                            .font(.body)
                            .foregroundStyle(message.isOutgoing ? .white : .primary)
                            .tint(message.isOutgoing ? .white : .accentColor)
                        }
                    }
                        }
                    }

                    if message.providerID != .email {
                    HStack(spacing: 4) {
                        if message.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 9))
                                .foregroundStyle((message.isOutgoing || usesFloatingMediaStyle) ? .white.opacity(0.85) : .orange)
                        }
                        Text(MessageTimestampFormatter.format(message.timestamp, locale: locale))
                            .font(.caption2)
                            .foregroundStyle((message.isOutgoing || usesFloatingMediaStyle) ? .white.opacity(usesFloatingMediaStyle ? 0.92 : 0.75) : .secondary)
                        if showProviderBadge {
                            MessengerBadgeView(
                                descriptor: providerDescriptor,
                                fallbackID: message.providerID,
                                size: 12
                            )
                        }
                        if message.isOutgoing {
                            DeliveryStatusBadge(
                                status: message.deliveryStatus,
                                isOnBrandBackground: true
                            )
                        }
                        if emailCanExpand && collapseLongMessages {
                            EmailExpansionButton(isExpanded: $emailExpanded)
                        }
                    }
                    .padding(.trailing, message.isEdited ? 20 : 0)
                    .padding(.horizontal, usesFloatingMediaStyle ? 7 : 0)
                    .padding(.vertical, usesFloatingMediaStyle ? 2 : 0)
                    .background(
                        Group {
                            if usesFloatingMediaStyle {
                                Capsule().fill(Color.black.opacity(0.35))
                            }
                        }
                    )
                    .padding(.top, isRoundVideoOnlyMessage ? -18 : 0)
                    }
                }
                .frame(maxWidth: (message.attachments.count == 1 && message.attachments[0].mimeType.hasPrefix("video/") && !message.attachments[0].isRoundVideo) ? 300 : nil, alignment: .leading)
                .padding(.horizontal, usesFloatingMediaStyle ? 4 : 12)
                .padding(.vertical, usesFloatingMediaStyle ? 4 : 8)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(usesFloatingMediaStyle ? Color.clear : (message.isOutgoing ? Color(hex: brandHex) : Color.secondary.opacity(0.14)))
                )
                .overlay(alignment: .bottomTrailing) {
                    if message.isEdited {
                        Image(systemName: "pencil.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle((message.isOutgoing || usesFloatingMediaStyle) ? .white.opacity(0.95) : .secondary)
                            .padding(.trailing, usesFloatingMediaStyle ? 4 : 8)
                            .padding(.bottom, usesFloatingMediaStyle ? 4 : 7)
                            .accessibilityLabel(L("Edited"))
                            .help(L("Edited"))
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(isMessageSelected || isQuoteTargetHighlighted ? Color.accentColor : Color.clear, lineWidth: 2)
                )
                .modifier(OptionalDraggableModifier(payload: dragPayload))

                if message.isOutgoing && message.deliveryStatus == .failed {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.caption2)
                        Text(L("Not delivered"))
                            .font(.caption2)
                        if let onRetry {
                            Button {
                                onRetry()
                            } label: {
                                Label("Retry", systemImage: "arrow.clockwise")
                                    .font(.caption2.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                    .foregroundStyle(.red)
                    .padding(.horizontal, 4)
                }

                if !groupedReactions.isEmpty {
                    let reactionsRow = HStack(spacing: 4) {
                        ForEach(groupedReactions, id: \.emoji) { entry in
                            Button {
                                if !entry.isMine {
                                    ReactionUsageStore.shared.recordUsage(of: entry.emoji)
                                    reactionUsageVersion += 1
                                }
                                onReact?(entry.emoji)
                            } label: {
                                HStack(spacing: 3) {
                                    if let imageURL = entry.imageURL {
                                        TeamsCustomEmojiView(
                                            accountID: message.accountID,
                                            remoteURL: imageURL,
                                            fallbackText: entry.emoji
                                        )
                                    } else {
                                        Text(entry.emoji)
                                            .font(.caption)
                                    }
                                    if entry.count > 1 {
                                        Text("\(entry.count)")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(entry.isMine ? Color(hex: brandHex) : .secondary)
                                    }
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    Capsule()
                                        .fill(entry.isMine ? Color(hex: brandHex).opacity(0.16) : Color.secondary.opacity(0.14))
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(entry.isMine ? Color(hex: brandHex).opacity(0.7) : Color.clear, lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 4)

                    ViewThatFits(in: .horizontal) {
                        reactionsRow
                        ScrollView(.horizontal, showsIndicators: false) {
                            reactionsRow
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, isRoundVideoOnlyMessage ? -26 : 0)
                    .id(Self.reactionScrollAnchor(for: message.id))
                    .task(id: reactionRevealToken) {
                        guard reactionRevealToken != nil else { return }
                        // The row must exist in the updated layout before the
                        // reader can reveal it. Do not wait for the provider RPC.
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        onRevealReactions?()
                    }
                }
            }

            if !message.isOutgoing {
                if isSelectionMode {
                    selectionCheckButton
                }
                Spacer(minLength: 48)
            }
        }
        .contentShape(Rectangle())
        .nativeReactionContextMenu(
            priority: 0,
            onReact: onReact,
            onReactionUsed: { reactionUsageVersion += 1 },
            macItems: { messageActionMenuSpecs() },
            fallbackMenu: {
                AnyView(Group {
                    reactionContextMenuRow
                    messageActionMenuItems()
                })
            }
        )
        .modifier(OptionalSelectionTapModifier(isEnabled: isSelectionMode) {
            onToggleSelectMessage?()
        })
    }

    private static func parseMeetingRecapCard(from body: String) -> (title: String, detail: String?)? {
        if body.hasPrefix("📅 Meeting") {
            let lines = body
                .replacingOccurrences(of: "📅 ", with: "")
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return (lines.first ?? "Meeting", lines.dropFirst().first)
        }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix("Play"), trimmed.count > 4 {
            let prefix = String(trimmed.dropLast(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty, let last = prefix.last, last.isLetter || last.isNumber {
                return (prefix, "▶ Play")
            }
        }
        let normalized = trimmed.replacingOccurrences(of: "\\\"", with: "\"")
        let lower = normalized.lowercased()
        guard lower.hasPrefix("{"), lower.hasSuffix("}"),
              lower.contains("\"meetingtenantid\"")
                  || (lower.contains("\"icaluid\"") && lower.contains("\"callid\""))
                  || (lower.contains("\"storageid\"") && lower.contains("\"meetingorganizerid\"")) else {
            return nil
        }
        if lower.contains("\"isdeleted\":true") {
            return ("Meeting notification removed", nil)
        }
        if lower.contains("\"isexportedtoodsp\":true") {
            return ("Meeting recap", "1 transcript")
        }
        return ("Meeting", nil)
    }

    private var mentionedBody: AttributedString {
        let activeBody: String = {
            if isAutoTranslateEnabled && !isShowingOriginal && !locallyShowingOriginal,
               let translated = MessageTranslationPolicy.cachedTranslation(for: message, targetLanguage: autoTranslateTargetLanguage),
               !translated.isEmpty,
               translated != message.body.trimmingCharacters(in: .whitespacesAndNewlines) {
                return translated
            }
            return message.body
        }()
        let body = callEventPresentation?.text ?? activeBody
        guard !(isAutoTranslateEnabled && !isShowingOriginal && !locallyShowingOriginal && activeBody != message.body),
              let mentions = message.mentions, !mentions.isEmpty else {
            return Self.linkifiedBody(body, isOutgoing: message.isOutgoing)
        }
        let text = body as NSString
        var result = AttributedString()
        var cursor = 0
        for (index, mention) in mentions.enumerated().sorted(by: { $0.element.offset < $1.element.offset }) {
            guard mention.isValid(in: body), mention.offset >= cursor else { continue }
            if mention.offset > cursor {
                result.append(Self.plainLinkifiedSegment(text.substring(with: NSRange(location: cursor, length: mention.offset - cursor)), isOutgoing: message.isOutgoing))
            }
            var part = AttributedString(text.substring(with: NSRange(location: mention.offset, length: mention.length)))
            part.link = URL(string: "multum://mention/\(message.id.uuidString)/\(index)")
            part.foregroundColor = message.isOutgoing ? .white : .accentColor
            part.underlineStyle = .single
            result.append(part)
            cursor = mention.offset + mention.length
        }
        if cursor < text.length {
            result.append(Self.plainLinkifiedSegment(text.substring(from: cursor), isOutgoing: message.isOutgoing))
        }
        return result
    }

    private var selectionCheckButton: some View {
        Button {
            onToggleSelectMessage?()
        } label: {
            Image(systemName: isMessageSelected ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(isMessageSelected ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private var reactionContextMenuRow: some View {
        if let onReact {
            let _ = reactionUsageVersion
            let allowed = supportedReactions.isEmpty ? nil : supportedReactions
            let topEmojis = ReactionUsageStore.shared.topReactions(limit: 6, allowed: allowed)
            let topSet = Set(topEmojis)
            let moreEmojis = ReactionUsageStore.shared.orderedAllReactions(allowed: allowed).filter { !topSet.contains($0) }
            let emojiRows = stride(from: 0, to: moreEmojis.count, by: 5).map {
                Array(moreEmojis[$0..<min($0 + 5, moreEmojis.count)])
            }
            ControlGroup {
                ForEach(topEmojis, id: \.self) { emoji in
                    Button {
                        ReactionUsageStore.shared.recordUsage(of: emoji)
                        reactionUsageVersion += 1
                        onReact(emoji)
                    } label: {
                        Self.reactionEmojiImage(emoji)
                    }
                    .accessibilityLabel(emoji)
                }
                if !emojiRows.isEmpty {
                    Menu {
                        ForEach(Array(emojiRows.enumerated()), id: \.offset) { _, row in
                            ControlGroup {
                                ForEach(row, id: \.self) { emoji in
                                    Button {
                                        ReactionUsageStore.shared.recordUsage(of: emoji)
                                        reactionUsageVersion += 1
                                        onReact(emoji)
                                    } label: {
                                        Self.reactionEmojiImage(emoji)
                                    }
                                    .accessibilityLabel(emoji)
                                }
                            }
                            .controlGroupStyle(.palette)
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                }
            }
            .controlGroupStyle(.palette)
            Divider()
        }
    }

    @ViewBuilder
    private func messageActionMenuItems(includeForwardAndSelect: Bool = true) -> some View {
        let trimmedBody = message.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBody.isEmpty {
            Button(L("Copy Text"), systemImage: "doc.on.doc") {
                #if os(macOS)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(message.body, forType: .string)
                #else
                UIPasteboard.general.string = message.body
                #endif
            }
            if message.isOutgoing,
               message.deliveryStatus != .sending,
               message.deliveryStatus != .failed,
               let onEdit {
                Button(L("Edit Text"), systemImage: "pencil") {
                    onEdit()
                }
            }
            if isAutoTranslateEnabled,
               let translated = MessageTranslationPolicy.cachedTranslation(for: message, targetLanguage: autoTranslateTargetLanguage),
               !translated.isEmpty,
               translated != trimmedBody {
                Button(
                    (isShowingOriginal || locallyShowingOriginal) ? L("Show Translation") : L("Show Original"),
                    systemImage: "globe"
                ) {
                    if let onToggleShowOriginal { onToggleShowOriginal() }
                    else { locallyShowingOriginal.toggle() }
                }
            } else {
                Button(L("Translate"), systemImage: "translate") {
                    if let onTranslate {
                        onTranslate(nil)
                    } else {
                        showSystemTranslation = true
                    }
                }
            }
        }
        if includeForwardAndSelect, let onForwardMessage {
            Button(L("Forward"), systemImage: "arrowshape.turn.up.right") {
                onForwardMessage()
            }
        }
        if includeForwardAndSelect, let onToggleSelectMessage {
            Button(
                isMessageSelected ? L("Deselect") : L("Select"),
                systemImage: isMessageSelected ? "checkmark.circle.fill" : "checkmark.circle"
            ) {
                onToggleSelectMessage()
            }
        }
        if message.isOutgoing && message.deliveryStatus == .failed, let onRetry {
            Button(L("Retry"), systemImage: "arrow.clockwise") {
                onRetry()
            }
        }
        Button(L("Reply"), systemImage: "arrowshape.turn.up.left") {
            onReply()
        }
        if let onTogglePin {
            Button(
                message.isPinned ? L("Unpin Message") : L("Pin Message"),
                systemImage: message.isPinned ? "pin.slash" : "pin"
            ) {
                onTogglePin()
            }
        }
        if let onDelete {
            Divider()
            Button(L("Delete Message"), systemImage: "trash", role: .destructive) {
                onDelete()
            }
        }
    }

    private func messageActionMenuSpecs(includeForwardAndSelect: Bool = true) -> [ContextMenuItemSpec] {
        var items: [ContextMenuItemSpec] = []
        let trimmedBody = message.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBody.isEmpty {
            items.append(.action(title: L("Copy Text"), systemImage: "doc.on.doc") {
                #if os(macOS)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(message.body, forType: .string)
                #else
                UIPasteboard.general.string = message.body
                #endif
            })
            if message.isOutgoing,
               message.deliveryStatus != .sending,
               message.deliveryStatus != .failed,
               let onEdit {
                items.append(.action(title: L("Edit Text"), systemImage: "pencil") {
                    onEdit()
                })
            }
            if isAutoTranslateEnabled,
               let translated = MessageTranslationPolicy.cachedTranslation(for: message, targetLanguage: autoTranslateTargetLanguage),
               !translated.isEmpty,
               translated != trimmedBody {
                items.append(.action(
                    title: (isShowingOriginal || locallyShowingOriginal) ? L("Show Translation") : L("Show Original"),
                    systemImage: "globe"
                ) {
                    if let onToggleShowOriginal { onToggleShowOriginal() }
                    else { locallyShowingOriginal.toggle() }
                })
            } else {
                items.append(.action(title: L("Translate"), systemImage: "translate") {
                    if let onTranslate {
                        onTranslate(nil)
                    } else {
                        showSystemTranslation = true
                    }
                })
            }
        }
        if includeForwardAndSelect, let onForwardMessage {
            items.append(.action(title: L("Forward"), systemImage: "arrowshape.turn.up.right") {
                onForwardMessage()
            })
        }
        if includeForwardAndSelect, let onToggleSelectMessage {
            items.append(.action(
                title: isMessageSelected ? L("Deselect") : L("Select"),
                systemImage: isMessageSelected ? "checkmark.circle.fill" : "checkmark.circle"
            ) {
                onToggleSelectMessage()
            })
        }
        if message.isOutgoing && message.deliveryStatus == .failed, let onRetry {
            items.append(.action(title: L("Retry"), systemImage: "arrow.clockwise") {
                onRetry()
            })
        }
        items.append(.action(title: L("Reply"), systemImage: "arrowshape.turn.up.left") {
            onReply()
        })
        if let onTogglePin {
            items.append(.action(
                title: message.isPinned ? L("Unpin Message") : L("Pin Message"),
                systemImage: message.isPinned ? "pin.slash" : "pin"
            ) {
                onTogglePin()
            })
        }
        if let onDelete {
            items.append(.divider)
            items.append(.action(title: L("Delete Message"), systemImage: "trash", isDestructive: true) {
                onDelete()
            })
        }
        return items
    }
}

struct DeliveryStatusBadge: View {
    let status: MessageDeliveryStatus
    let isOnBrandBackground: Bool

    private var singleColor: Color {
        isOnBrandBackground ? .white.opacity(0.8) : .secondary
    }

    private var readColor: Color {
        isOnBrandBackground ? Color(red: 0.56, green: 0.93, blue: 1.0) : .blue
    }

    var body: some View {
        Group {
            switch status {
            case .sending:
                Image(systemName: "clock")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(singleColor)
                    .help("Sending")

            case .sent, .delivered:
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(singleColor)
                    .help(status == .delivered ? "Delivered" : "Sent")

            case .read:
                HStack(spacing: -4.5) {
                    Image(systemName: "checkmark")
                    Image(systemName: "checkmark")
                }
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(readColor)
                .help("Read")

            case .failed:
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(isOnBrandBackground ? Color.yellow : Color.red)
                    .help("Failed to send")
            }
        }
    }
}

struct AttachmentBubbleCard: View {
    let attachment: MessageAttachment
    let isOutgoing: Bool
    let isDownloading: Bool
    var isSelected: Bool = false
    let errorMessage: String?
    let onDownload: () -> Void
    let onPreview: (URL) -> Void
    let onSave: (URL) -> Void
    var onToggleSelect: (() -> Void)? = nil
    var onForward: (() -> Void)? = nil
    var dragPayload: String? = nil
    var reactionContextMenu: (() -> AnyView)? = nil
    var messageContextMenu: (() -> AnyView)? = nil
    var onReact: ((String) -> Void)? = nil
    var onReactionUsed: (() -> Void)? = nil
    var messageActionSpecs: (() -> [ContextMenuItemSpec])? = nil

    private var localURL: URL? {
        guard let path = attachment.localPath,
              !path.isEmpty,
              FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        return URL(fileURLWithPath: path)
    }

    private var thumbnailURL: URL? {
        guard let path = attachment.thumbnailPath,
              !path.isEmpty,
              FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        return URL(fileURLWithPath: path)
    }

    private var hasRemotePayload: Bool {
        guard let payload = attachment.remotePayload else { return false }
        return !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func isAnimatedSticker(_ attachment: MessageAttachment) -> Bool {
        TGSStickerDecoder.isAnimatedSticker(filename: attachment.filename, mimeType: attachment.mimeType)
    }

    static func isAudioFile(_ attachment: MessageAttachment) -> Bool {
        if attachment.mimeType.hasPrefix("audio/") { return true }
        let ext = (attachment.filename as NSString).pathExtension.lowercased()
        return ["ogg", "oga", "opus", "m4a", "mp3", "wav", "aac", "caf", "amr"].contains(ext)
    }

    static func isVideoFile(_ attachment: MessageAttachment) -> Bool {
        if attachment.mimeType.hasPrefix("video/") { return true }
        let ext = (attachment.filename as NSString).pathExtension.lowercased()
        return ["mp4", "m4v", "mov"].contains(ext)
    }

    private var isAnimatedSticker: Bool {
        Self.isAnimatedSticker(attachment)
    }

    static func isImageFile(_ attachment: MessageAttachment) -> Bool {
        if attachment.mimeType.hasPrefix("image/") { return true }
        let ext = (attachment.filename as NSString).pathExtension.lowercased()
        return ["jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "tif", "tiff", "bmp"].contains(ext)
    }

    private var isImage: Bool {
        Self.isImageFile(attachment)
    }

    private var isAudio: Bool {
        Self.isAudioFile(attachment)
    }

    private var isVideo: Bool {
        Self.isVideoFile(attachment)
    }

    private var isPDF: Bool {
        attachment.mimeType.localizedCaseInsensitiveContains("pdf")
            || (attachment.filename as NSString).pathExtension.lowercased() == "pdf"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let location = MessageLocation(attachment: attachment) {
                LocationAttachmentView(location: location, isOutgoing: isOutgoing, thumbnailPath: attachment.thumbnailPath)
            } else if isAnimatedSticker {
                AnimatedStickerAttachmentView(
                    attachment: attachment,
                    localURL: localURL,
                    thumbnailURL: thumbnailURL,
                    hasRemotePayload: hasRemotePayload,
                    isOutgoing: isOutgoing,
                    isDownloading: isDownloading,
                    isSelected: isSelected,
                    onDownload: onDownload,
                    onPreview: onPreview,
                    onSave: onSave,
                    onToggleSelect: onToggleSelect,
                    onForward: onForward,
                    reactionContextMenu: reactionContextMenu,
                    messageContextMenu: messageContextMenu,
                    onReact: onReact,
                    onReactionUsed: onReactionUsed,
                    messageActionSpecs: messageActionSpecs
                )
            } else if isImage {
                imageAttachmentView
            } else if attachment.isRoundVideo {
                RoundVideoAttachmentView(
                    attachment: attachment, localURL: localURL, thumbnailURL: thumbnailURL,
                    hasRemotePayload: hasRemotePayload, isDownloading: isDownloading,
                    size: 240, onDownload: onDownload, onPreview: onPreview, onSave: onSave,
                    isSelected: isSelected, onToggleSelect: onToggleSelect, onForward: onForward,
                    onReact: onReact, onReactionUsed: onReactionUsed,
                    reactionContextMenu: reactionContextMenu, messageContextMenu: messageContextMenu,
                    messageActionSpecs: messageActionSpecs
                )
            } else if isVideo {
                VideoMessageAttachmentView(
                    attachment: attachment,
                    localURL: localURL,
                    thumbnailURL: thumbnailURL,
                    hasRemotePayload: hasRemotePayload,
                    isOutgoing: isOutgoing,
                    isDownloading: isDownloading,
                    isSelected: isSelected,
                    onDownload: onDownload,
                    onPreview: onPreview,
                    onSave: onSave,
                    onToggleSelect: onToggleSelect,
                    onForward: onForward,
                    reactionContextMenu: reactionContextMenu,
                    messageContextMenu: messageContextMenu,
                    onReact: onReact,
                    onReactionUsed: onReactionUsed,
                    messageActionSpecs: messageActionSpecs
                )
            } else if isAudio {
                VoiceMessageAttachmentView(
                    attachment: attachment,
                    localURL: localURL,
                    hasRemotePayload: hasRemotePayload,
                    isOutgoing: isOutgoing,
                    isDownloading: isDownloading,
                    isSelected: isSelected,
                    onDownload: onDownload,
                    onSave: onSave,
                    onToggleSelect: onToggleSelect,
                    onForward: onForward,
                    reactionContextMenu: reactionContextMenu,
                    messageContextMenu: messageContextMenu,
                    onReact: onReact,
                    onReactionUsed: onReactionUsed,
                    messageActionSpecs: messageActionSpecs
                )
            } else {
                documentAttachmentView
            }

            if let errorMessage, !errorMessage.isEmpty {
                Text(L(errorMessage))
                    .font(.caption2)
                    .foregroundStyle(isOutgoing ? Color.yellow.opacity(0.95) : .red)
            }
        }
        .overlay(alignment: .topTrailing) {
            if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.accentColor)
                    .padding(6)
            }
        }
        .modifier(OptionalDraggableModifier(payload: dragPayload))
    }

    @ViewBuilder
    private var imageAttachmentView: some View {
        if let localURL, let fullImage = loadPlatformImage(path: localURL.path) {
            Button {
                onPreview(localURL)
            } label: {
                fullImage
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: 260, maxHeight: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("View \(attachment.filename)")
            .nativeReactionContextMenu(
                priority: 1,
                onReact: onReact,
                onReactionUsed: onReactionUsed,
                macItems: {
                    Self.attachmentContextMenuSpecs(
                        url: localURL,
                        primaryTitle: L("View"),
                        isSelected: isSelected,
                        onPreview: onPreview,
                        onSave: onSave,
                        onToggleSelect: onToggleSelect,
                        onForward: onForward,
                        messageActionSpecs: messageActionSpecs
                    )
                },
                fallbackMenu: {
                    AnyView(attachmentContextMenu(url: localURL, primaryTitle: L("View")))
                }
            )
        } else {
            Button {
                if hasRemotePayload && !isDownloading {
                    onDownload()
                }
            } label: {
                ZStack {
                    if let thumb = thumbnailURL.flatMap({ loadPlatformImage(path: $0.path) }) {
                        thumb
                            .resizable()
                            .scaledToFill()
                            .frame(width: 220, height: 150)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Color.black.opacity(0.28))
                            )
                    } else {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(isOutgoing ? Color.black.opacity(0.18) : Color.secondary.opacity(0.12))
                            .frame(width: 220, height: 130)
                    }

                    VStack(spacing: 6) {
                        if isDownloading {
                            MultumSpinnerView(height: 16)
                                .tint(.white)
                        } else if hasRemotePayload {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.title)
                                .foregroundStyle(.white)
                            Text(subtitleLabel)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.black.opacity(0.45)))
                        } else {
                            Image(systemName: "photo.fill")
                                .font(.title2)
                                .foregroundStyle(isOutgoing ? .white.opacity(0.85) : .secondary)
                            Text("Re-link in Settings to fetch photo")
                                .font(.caption2)
                                .foregroundStyle(isOutgoing ? .white.opacity(0.85) : .secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 8)
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(!hasRemotePayload || isDownloading)
            .nativeReactionContextMenu(
                priority: 1,
                onReact: onReact,
                onReactionUsed: onReactionUsed,
                macItems: {
                    Self.selectionContextMenuSpecs(
                        isSelected: isSelected,
                        onToggleSelect: onToggleSelect,
                        onForward: onForward,
                        messageActionSpecs: messageActionSpecs
                    )
                },
                fallbackMenu: {
                    AnyView(Self.selectionContextMenuItems(
                        isSelected: isSelected,
                        onToggleSelect: onToggleSelect,
                        onForward: onForward,
                        reactionContextMenu: reactionContextMenu,
                        messageContextMenu: messageContextMenu
                    ))
                }
            )
        }
    }

    @ViewBuilder
    private var documentAttachmentView: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let localURL, isPDF, let pdfThumb = PDFThumbnailRenderer.shared.thumbnail(for: localURL) {
                Button {
                    onPreview(localURL)
                } label: {
                    pdfThumb
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: 250, maxHeight: 150)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(alignment: .topTrailing) {
                            Text("PDF")
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.black.opacity(0.6)))
                                .foregroundStyle(.white)
                                .padding(6)
                        }
                }
                .buttonStyle(.plain)
            } else if let thumbURL = thumbnailURL, let thumb = loadPlatformImage(path: thumbURL.path) {
                Button {
                    if let localURL {
                        onPreview(localURL)
                    } else if hasRemotePayload && !isDownloading {
                        onDownload()
                    }
                } label: {
                    thumb
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: 250, maxHeight: 140)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(localURL == nil && (!hasRemotePayload || isDownloading))
            }

            Button {
                if let localURL {
                    onPreview(localURL)
                } else if hasRemotePayload && !isDownloading {
                    onDownload()
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: iconName)
                        .font(.title3)
                        .foregroundStyle(isOutgoing ? .white : .accentColor)
                        .frame(width: 30, height: 30)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isOutgoing ? Color.white.opacity(0.18) : Color.accentColor.opacity(0.14))
                        )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(attachment.filename)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(isOutgoing ? .white : .primary)
                            .lineLimit(2)
                        Text(subtitleLabel)
                            .font(.caption2)
                            .foregroundStyle(isOutgoing ? .white.opacity(0.8) : .secondary)
                    }

                    Spacer(minLength: 4)

                    if isDownloading {
                        MultumSpinnerView(height: 16)
                            .controlSize(.small)
                    } else if localURL == nil && hasRemotePayload {
                        Image(systemName: "arrow.down.circle")
                            .foregroundStyle(isOutgoing ? .white : .accentColor)
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(localURL == nil && (!hasRemotePayload || isDownloading))

            if localURL == nil {
                if hasRemotePayload {
                    Button {
                        if !isDownloading { onDownload() }
                    } label: {
                        if isDownloading {
                            MultumSpinnerView(height: 16)
                                .controlSize(.small)
                        } else {
                            Label("Download", systemImage: "arrow.down.circle")
                                .font(.caption.weight(.medium))
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .tint(isOutgoing ? .white : .accentColor)
                    .disabled(isDownloading)
                } else {
                    Text("Re-link in Settings to fetch older file")
                        .font(.caption2)
                        .foregroundStyle(isOutgoing ? .white.opacity(0.75) : .secondary)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: 266, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isOutgoing ? Color.black.opacity(0.15) : Color.secondary.opacity(0.1))
        )
        .nativeReactionContextMenu(
            priority: 1,
            onReact: onReact,
            onReactionUsed: onReactionUsed,
            macItems: {
                if let localURL {
                    return Self.attachmentContextMenuSpecs(
                        url: localURL,
                        primaryTitle: L("View"),
                        isSelected: isSelected,
                        onPreview: onPreview,
                        onSave: onSave,
                        onToggleSelect: onToggleSelect,
                        onForward: onForward,
                        messageActionSpecs: messageActionSpecs
                    )
                } else {
                    return Self.selectionContextMenuSpecs(
                        isSelected: isSelected,
                        onToggleSelect: onToggleSelect,
                        onForward: onForward,
                        messageActionSpecs: messageActionSpecs
                    )
                }
            },
            fallbackMenu: {
                AnyView(Group {
                    if let localURL {
                        attachmentContextMenu(url: localURL, primaryTitle: L("View"))
                    } else {
                        Self.selectionContextMenuItems(
                            isSelected: isSelected,
                            onToggleSelect: onToggleSelect,
                            onForward: onForward,
                            reactionContextMenu: reactionContextMenu,
                            messageContextMenu: messageContextMenu
                        )
                    }
                })
            }
        )
    }

    @ViewBuilder
    private func attachmentContextMenu(url: URL, primaryTitle: String) -> some View {
        Self.contextMenuItems(
            url: url,
            primaryTitle: primaryTitle,
            isSelected: isSelected,
            onPreview: onPreview,
            onSave: onSave,
            onToggleSelect: onToggleSelect,
            onForward: onForward,
            reactionContextMenu: reactionContextMenu,
            messageContextMenu: messageContextMenu
        )
    }

    @ViewBuilder
    static func selectionContextMenuItems(
        isSelected: Bool,
        onToggleSelect: (() -> Void)?,
        onForward: (() -> Void)?,
        reactionContextMenu: (() -> AnyView)? = nil,
        messageContextMenu: (() -> AnyView)? = nil
    ) -> some View {
        if let reactionContextMenu {
            reactionContextMenu()
        }
        if let onForward {
            Button {
                onForward()
            } label: {
                Label(L("Forward"), systemImage: "arrowshape.turn.up.right")
            }
        }
        if let onToggleSelect {
            Button {
                onToggleSelect()
            } label: {
                Label(
                    isSelected ? L("Deselect") : L("Select"),
                    systemImage: isSelected ? "checkmark.circle.fill" : "checkmark.circle"
                )
            }
        }
        if let messageContextMenu {
            Divider()
            messageContextMenu()
        }
    }

    @ViewBuilder
    static func contextMenuItems(
        url: URL,
        primaryTitle: String,
        isSelected: Bool = false,
        onPreview: @escaping (URL) -> Void,
        onSave: @escaping (URL) -> Void,
        onToggleSelect: (() -> Void)? = nil,
        onForward: (() -> Void)? = nil,
        reactionContextMenu: (() -> AnyView)? = nil,
        messageContextMenu: (() -> AnyView)? = nil
    ) -> some View {
        if let reactionContextMenu {
            reactionContextMenu()
        }

        Button {
            onPreview(url)
        } label: {
            Label(primaryTitle, systemImage: "eye")
        }

        #if os(macOS)
        Button {
            onSave(url)
        } label: {
            Label(L("Save"), systemImage: "square.and.arrow.down")
        }
        #else
        ShareLink(item: url) {
            Label(L("Save"), systemImage: "square.and.arrow.up")
        }
        #endif

        if onForward != nil || onToggleSelect != nil || messageContextMenu != nil {
            Divider()
            selectionContextMenuItems(
                isSelected: isSelected,
                onToggleSelect: onToggleSelect,
                onForward: onForward,
                reactionContextMenu: nil,
                messageContextMenu: messageContextMenu
            )
        }
    }

    static func selectionContextMenuSpecs(
        isSelected: Bool,
        onToggleSelect: (() -> Void)?,
        onForward: (() -> Void)?,
        messageActionSpecs: (() -> [ContextMenuItemSpec])? = nil
    ) -> [ContextMenuItemSpec] {
        var specs: [ContextMenuItemSpec] = []
        if let onForward {
            specs.append(.action(title: L("Forward"), systemImage: "arrowshape.turn.up.right") {
                onForward()
            })
        }
        if let onToggleSelect {
            specs.append(.action(
                title: isSelected ? L("Deselect") : L("Select"),
                systemImage: isSelected ? "checkmark.circle.fill" : "checkmark.circle"
            ) {
                onToggleSelect()
            })
        }
        if let messageActionSpecs {
            let extra = messageActionSpecs()
            if !extra.isEmpty {
                specs.append(.divider)
                specs.append(contentsOf: extra)
            }
        }
        return specs
    }

    static func attachmentContextMenuSpecs(
        url: URL,
        primaryTitle: String,
        isSelected: Bool = false,
        onPreview: @escaping (URL) -> Void,
        onSave: @escaping (URL) -> Void,
        onToggleSelect: (() -> Void)? = nil,
        onForward: (() -> Void)? = nil,
        messageActionSpecs: (() -> [ContextMenuItemSpec])? = nil
    ) -> [ContextMenuItemSpec] {
        var specs: [ContextMenuItemSpec] = [
            .action(title: primaryTitle, systemImage: "eye") {
                onPreview(url)
            },
            .action(title: L("Save"), systemImage: "square.and.arrow.down") {
                onSave(url)
            }
        ]
        if onForward != nil || onToggleSelect != nil || messageActionSpecs != nil {
            specs.append(.divider)
            specs.append(contentsOf: selectionContextMenuSpecs(
                isSelected: isSelected,
                onToggleSelect: onToggleSelect,
                onForward: onForward,
                messageActionSpecs: messageActionSpecs
            ))
        }
        return specs
    }

    private var iconName: String {
        let ext = (attachment.filename as NSString).pathExtension.lowercased()
        if attachment.mimeType.hasPrefix("audio/") { return "waveform" }
        if attachment.mimeType.hasPrefix("video/") { return "film.fill" }
        if attachment.mimeType.hasPrefix("image/") { return "photo.fill" }
        switch ext {
        case "pdf": return "doc.richtext.fill"
        case "xls", "xlsx", "csv", "numbers": return "tablecells.fill"
        case "doc", "docx", "txt", "rtf", "pages": return "doc.text.fill"
        case "zip", "rar", "7z": return "archivebox.fill"
        default: return "paperclip"
        }
    }

    private var subtitleLabel: String {
        let ext = (attachment.filename as NSString).pathExtension.uppercased()
        let sizeText = attachment.byteSize > 0
            ? ByteCountFormatter.string(fromByteCount: attachment.byteSize, countStyle: .file)
            : nil
        if attachment.mimeType.hasPrefix("audio/") {
            return sizeText.map { "Audio · \($0)" } ?? "Audio Message"
        }
        if attachment.mimeType.hasPrefix("video/") {
            return sizeText.map { "Video · \($0)" } ?? "Video"
        }
        if let sizeText, !ext.isEmpty { return "\(ext) · \(sizeText)" }
        if !ext.isEmpty { return "\(ext) Document" }
        return sizeText ?? "Attachment"
    }

    private func loadPlatformImage(path: String) -> Image? {
        Self.loadPlatformImage(path: path)
    }

    private static let platformImageCache: NSCache<NSString, AnyObject> = {
        let cache = NSCache<NSString, AnyObject>()
        cache.countLimit = 120
        return cache
    }()

    static func loadPlatformImage(path: String) -> Image? {
        let key = path as NSString
        #if os(macOS)
        if let cached = platformImageCache.object(forKey: key) as? NSImage {
            return Image(nsImage: cached)
        }
        let nsImage: NSImage?
        if let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
           let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceThumbnailMaxPixelSize: 1024,
               kCGImageSourceCreateThumbnailWithTransform: true
           ] as CFDictionary) {
            nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        } else {
            nsImage = NSImage(contentsOfFile: path)
        }
        guard let nsImage else { return nil }
        platformImageCache.setObject(nsImage, forKey: key)
        return Image(nsImage: nsImage)
        #else
        if let cached = platformImageCache.object(forKey: key) as? UIImage {
            return Image(uiImage: cached)
        }
        let uiImage: UIImage?
        if let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
           let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceThumbnailMaxPixelSize: 1024,
               kCGImageSourceCreateThumbnailWithTransform: true
           ] as CFDictionary) {
            uiImage = UIImage(cgImage: cgImage)
        } else {
            uiImage = UIImage(contentsOfFile: path)
        }
        guard let uiImage else { return nil }
        platformImageCache.setObject(uiImage, forKey: key)
        return Image(uiImage: uiImage)
        #endif
    }
}

/// Inline MP4 / video player card for chat attachments with async poster frame,
/// duration badge, native AppKit/UIKit AVPlayerView controls, and Save / Open actions.
private struct VideoMessageAttachmentView: View {
    let attachment: MessageAttachment
    let localURL: URL?
    let thumbnailURL: URL?
    let hasRemotePayload: Bool
    let isOutgoing: Bool
    let isDownloading: Bool
    var isSelected: Bool = false
    let onDownload: () -> Void
    let onPreview: (URL) -> Void
    let onSave: (URL) -> Void
    var onToggleSelect: (() -> Void)? = nil
    var onForward: (() -> Void)? = nil
    var reactionContextMenu: (() -> AnyView)? = nil
    var messageContextMenu: (() -> AnyView)? = nil
    var onReact: ((String) -> Void)? = nil
    var onReactionUsed: (() -> Void)? = nil
    var messageActionSpecs: (() -> [ContextMenuItemSpec])? = nil

    @AppStorage("multum.autoPlayVideosEnabled") private var autoPlayVideosEnabled = true
    @AppStorage("multum.playVideosWithSound") private var playVideosWithSound = true
    @State private var player: AVPlayer?
    @State private var posterImage: Image?
    @State private var remotePosterImage: Image?
    @State private var durationSeconds: Double?
    @Environment(\.chatIsScrolling) private var isScrolling
    @State private var isVisible = false
    @State private var playbackRequested = false
    @State private var isHoveringVideo = false

    private var playbackURL: URL? {
        isVisible && !isScrolling && (autoPlayVideosEnabled || playbackRequested) ? localURL : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let localURL {
                downloadedPlayerView(url: localURL)
                    .nativeReactionContextMenu(
                        priority: 1,
                        onReact: onReact,
                        onReactionUsed: onReactionUsed,
                        macItems: {
                            AttachmentBubbleCard.attachmentContextMenuSpecs(
                                url: localURL,
                                primaryTitle: L("Open"),
                                isSelected: isSelected,
                                onPreview: { previewURL in
                                    player?.pause()
                                    onPreview(previewURL)
                                },
                                onSave: onSave,
                                onToggleSelect: onToggleSelect,
                                onForward: onForward,
                                messageActionSpecs: messageActionSpecs
                            )
                        },
                        fallbackMenu: {
                            AnyView(AttachmentBubbleCard.contextMenuItems(
                                url: localURL,
                                primaryTitle: L("Open"),
                                isSelected: isSelected,
                                onPreview: { previewURL in
                                    player?.pause()
                                    onPreview(previewURL)
                                },
                                onSave: onSave,
                                onToggleSelect: onToggleSelect,
                                onForward: onForward,
                                reactionContextMenu: reactionContextMenu,
                                messageContextMenu: messageContextMenu
                            ))
                        }
                    )
            } else {
                undownloadedCard
                    .nativeReactionContextMenu(
                        priority: 1,
                        onReact: onReact,
                        onReactionUsed: onReactionUsed,
                        macItems: {
                            AttachmentBubbleCard.selectionContextMenuSpecs(
                                isSelected: isSelected,
                                onToggleSelect: onToggleSelect,
                                onForward: onForward,
                                messageActionSpecs: messageActionSpecs
                            )
                        },
                        fallbackMenu: {
                            AnyView(AttachmentBubbleCard.selectionContextMenuItems(
                                isSelected: isSelected,
                                onToggleSelect: onToggleSelect,
                                onForward: onForward,
                                reactionContextMenu: reactionContextMenu,
                                messageContextMenu: messageContextMenu
                            ))
                        }
                    )
            }
        }
        .task(id: thumbnailURL) {
            remotePosterImage = nil
            if let thumbnailURL,
               let image = await ChatMediaPreviewCache.shared.image(for: thumbnailURL, isVideo: false),
               !Task.isCancelled {
                remotePosterImage = Image(decorative: image, scale: 1.0)
            }
        }
        .onScrollVisibilityChange(threshold: 0.25) { visible in
            isVisible = visible
            if !visible {
                player?.pause()
                player = nil
            }
        }
        .task(id: playbackURL) {
            guard let url = playbackURL else {
                player?.pause()
                return
            }
            // Wait for scrolling/layout to settle before constructing native playback controls.
            do { try await Task.sleep(for: .milliseconds(550)) } catch { return }
            guard !Task.isCancelled else { return }
            if let player {
                VideoPlaybackFocus.claim(player)
                player.play()
            } else {
                startPlayback(url: url, muted: !playVideosWithSound && !playbackRequested)
            }
        }
        .onChange(of: playVideosWithSound) { _, enabled in
            player?.isMuted = !enabled && !playbackRequested
            if let player, player.rate > 0 { VideoPlaybackFocus.claim(player) }
        }
        .onDisappear {
            isVisible = false
            isHoveringVideo = false
            player?.pause()
            player = nil
        }
    }

    private func startPlayback(url: URL, muted: Bool = false) {
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 2.0
        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.automaticallyWaitsToMinimizeStalling = false
        avPlayer.isMuted = muted
        VideoPlaybackFocus.claim(avPlayer)
        player = avPlayer
        avPlayer.play()
    }

    @ViewBuilder
    private func downloadedPlayerView(url: URL) -> some View {
        let isWebM = attachment.mimeType.lowercased().contains("webm")
            || url.pathExtension.lowercased() == "webm"
            || attachment.filename.lowercased().hasSuffix(".webm")
        Group {
            if isWebM && playbackRequested {
                WebMVideoPlayerView(
                    fileURL: url,
                    autoPlay: true,
                    muted: !playVideosWithSound
                )
                .id(url)
                .frame(width: 300, height: 190)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if isWebM {
                Button {
                    playbackRequested = true
                } label: {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.black.opacity(0.75))
                        Circle()
                            .fill(Color.black.opacity(0.55))
                            .frame(width: 48, height: 48)
                            .overlay(
                                Image(systemName: "play.fill")
                                    .font(.system(size: 19, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .offset(x: 1.5)
                            )
                    }
                    .frame(width: 300, height: 190)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Play \(attachment.filename)")
            } else if let player {
                NativeVideoPlayerView(player: player, showsControls: isHoveringVideo)
                    .frame(width: 300, height: 190)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .onHover { isHoveringVideo = $0 }
            } else {
                Button {
                    playbackRequested = true
                    startPlayback(url: url)
                } label: {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.black.opacity(0.75))
                            .frame(width: 300, height: 190)
                            .overlay {
                                if let poster = posterImage ?? remotePosterImage {
                                    poster
                                        .resizable()
                                        .scaledToFill()
                                }
                            }
                            .clipped()

                        Circle()
                            .fill(Color.black.opacity(0.55))
                            .frame(width: 48, height: 48)
                            .overlay(
                                Image(systemName: "play.fill")
                                    .font(.system(size: 19, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .offset(x: 1.5)
                            )
                    }
                    .frame(width: 300, height: 190)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        Text(durationBadgeText)
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.black.opacity(0.65)))
                            .padding(8)
                    }
                }
                .buttonStyle(.plain)
                .help("Play \(attachment.filename)")
                .task(id: url) {
                    await loadPosterAndDuration(for: url)
                }
            }
        }
    }

    private var undownloadedCard: some View {
        Button {
            if hasRemotePayload && !isDownloading {
                playbackRequested = true
                onDownload()
            }
        } label: {
            ZStack {
                if let thumb = remotePosterImage {
                    thumb
                        .resizable()
                        .scaledToFill()
                        .frame(width: 300, height: 190)
                        .clipped()
                        .overlay(Color.black.opacity(0.32))
                } else {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isOutgoing ? Color.black.opacity(0.24) : Color.secondary.opacity(0.16))
                }

                VStack(spacing: 6) {
                    if isDownloading {
                        MultumSpinnerView(height: 16)
                            .tint(.white)
                    } else if hasRemotePayload {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 34))
                            .foregroundStyle(.white)
                        Text(L("Download Video"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.black.opacity(0.5)))
                    } else {
                        Image(systemName: "film.fill")
                            .font(.title2)
                            .foregroundStyle(isOutgoing ? .white.opacity(0.85) : .secondary)
                        Text("Re-link in Settings to fetch video")
                            .font(.caption2)
                            .foregroundStyle(isOutgoing ? .white.opacity(0.85) : .secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                    }
                }
            }
            .frame(width: 300, height: 190)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(alignment: .bottomLeading) {
                Text(compactMetaText)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.black.opacity(0.55)))
                    .padding(8)
            }
        }
        .buttonStyle(.plain)
        .disabled(!hasRemotePayload || isDownloading)
    }

    private var durationBadgeText: String {
        if let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 {
            return Self.formatDuration(durationSeconds)
        }
        let ext = (attachment.filename as NSString).pathExtension.uppercased()
        return ext.isEmpty ? "VIDEO" : ext
    }

    private var compactMetaText: String {
        let ext = (attachment.filename as NSString).pathExtension.uppercased()
        let sizeText = attachment.byteSize > 0
            ? ByteCountFormatter.string(fromByteCount: attachment.byteSize, countStyle: .file)
            : nil
        if let sizeText, !ext.isEmpty { return "\(ext) · \(sizeText)" }
        if !ext.isEmpty { return ext }
        return sizeText ?? "Video"
    }

    private static func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    private func loadPosterAndDuration(for url: URL) async {
        let asset = AVURLAsset(url: url)
        if let duration = try? await asset.load(.duration) {
            let secs = CMTimeGetSeconds(duration)
            if secs.isFinite && secs > 0 {
                durationSeconds = secs
            }
        }
        guard !Task.isCancelled else { return }
        if let image = await ChatMediaPreviewCache.shared.image(for: url, isVideo: true), !Task.isCancelled {
            posterImage = Image(decorative: image, scale: 1.0)
        }
    }
}

#if os(macOS)
private struct NativeVideoPlayerView: NSViewRepresentable {
    let player: AVPlayer
    let showsControls: Bool

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = showsControls ? .inline : .none
        view.showsFullScreenToggleButton = true
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: ()) {
        nsView.player = nil
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
        let isFullScreen = nsView.window?.styleMask.contains(.fullScreen) == true
        let targetStyle: AVPlayerViewControlsStyle = isFullScreen ? .floating : (showsControls ? .inline : .none)
        if nsView.controlsStyle != targetStyle {
            nsView.controlsStyle = targetStyle
        }
    }
}
#else
private struct NativeVideoPlayerView: UIViewControllerRepresentable {
    let player: AVPlayer
    let showsControls: Bool

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.showsPlaybackControls = true
        controller.player = player
        return controller
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: ()) {
        controller.player = nil
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
    }
}
#endif

private struct VoiceMessageAttachmentView: View {
    let attachment: MessageAttachment
    let localURL: URL?
    let hasRemotePayload: Bool
    let isOutgoing: Bool
    let isDownloading: Bool
    var isSelected: Bool = false
    let onDownload: () -> Void
    let onSave: (URL) -> Void
    var onToggleSelect: (() -> Void)? = nil
    var onForward: (() -> Void)? = nil
    var reactionContextMenu: (() -> AnyView)? = nil
    var messageContextMenu: (() -> AnyView)? = nil
    var onReact: ((String) -> Void)? = nil
    var onReactionUsed: (() -> Void)? = nil
    var messageActionSpecs: (() -> [ContextMenuItemSpec])? = nil

    @ObservedObject private var player = VoiceMessagePlayer.shared
    @ObservedObject private var transcriber = VoiceTranscriptionService.shared

    private let barCount = 42
    private let barWidth: CGFloat = 2
    private let barSpacing: CGFloat = 2

    private var waveformTotalWidth: CGFloat {
        CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * barSpacing
    }

    private var isThisActive: Bool {
        player.activeAttachmentID == attachment.id
    }

    private var isThisPlaying: Bool {
        isThisActive && player.isPlaying
    }

    private var totalDuration: Double? {
        if isThisActive && player.duration > 0 {
            return player.duration
        }
        return player.durations[attachment.id]
    }

    private var progress: Double {
        guard isThisActive, let total = totalDuration, total > 0 else { return 0 }
        return min(1, max(0, player.currentTime / total))
    }

    private var displayDurationText: String {
        if isThisActive && (player.isPlaying || player.currentTime > 0) {
            return player.formatDuration(player.currentTime)
        }
        if let totalDuration, totalDuration > 0 {
            return player.formatDuration(totalDuration)
        }
        return "--:--"
    }

    private var sizeText: String? {
        guard attachment.byteSize > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: attachment.byteSize, countStyle: .file)
    }

    private var metadataLine: String {
        if let sizeText {
            return "\(displayDurationText), \(sizeText)"
        }
        return displayDurationText
    }

    private var isUnplayed: Bool {
        !player.playedIDs.contains(attachment.id)
    }

    private var playButtonFill: Color {
        isOutgoing
            ? Color(red: 0.30, green: 0.64, blue: 0.96)
            : Color.accentColor
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 10) {
                Button {
                    handlePlayTap()
                } label: {
                    ZStack {
                        Circle()
                            .fill(playButtonFill)
                            .frame(width: 42, height: 42)
                        if isDownloading {
                            MultumSpinnerView(height: 16)
                                .controlSize(.small)
                                .tint(.white)
                        } else {
                            Image(systemName: isThisPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(.white)
                                .offset(x: isThisPlaying ? 0 : 1.5)
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(localURL == nil && (!hasRemotePayload || isDownloading))
                .help(isThisPlaying ? "Pause voice message" : "Play voice message")

                VStack(alignment: .leading, spacing: 5) {
                    waveformView

                    HStack(spacing: 5) {
                        Text(metadataLine)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(isOutgoing ? Color.white.opacity(0.82) : Color.secondary)

                        if isUnplayed {
                            Circle()
                                .fill(isOutgoing ? Color(red: 0.42, green: 0.78, blue: 1.0) : Color.accentColor)
                                .frame(width: 5.5, height: 5.5)
                        }
                    }
                }

                if transcriber.transcribingIDs.contains(attachment.id) {
                    MultumSpinnerView(height: 16)
                        .controlSize(.small)
                        .tint(isOutgoing ? .white : .accentColor)
                        .frame(width: 30, height: 30)
                } else if transcriber.transcripts[attachment.id] == nil,
                          (localURL != nil || (hasRemotePayload && !isDownloading))
                {
                    Button {
                        handleTranscribeTap()
                    } label: {
                        HStack(spacing: 1.5) {
                            Image(systemName: "arrow.right")
                                .font(.system(size: 9, weight: .bold))
                            Text("A")
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                        }
                        .foregroundStyle(isOutgoing ? Color.white.opacity(0.95) : Color.accentColor)
                        .frame(width: 30, height: 30)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isOutgoing ? Color.white.opacity(0.18) : Color.accentColor.opacity(0.14))
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Transcribe voice message locally")
                }
            }

            if let transcript = transcriber.transcripts[attachment.id] {
                VStack(alignment: .leading, spacing: 4) {
                    Text(transcript.text)
                        .font(.callout)
                        .foregroundStyle(isOutgoing ? .white : .primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 4) {
                        Text(transcript.languageCode)
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                Capsule()
                                    .fill(isOutgoing ? Color.white.opacity(0.2) : Color.secondary.opacity(0.16))
                            )
                            .foregroundStyle(isOutgoing ? Color.white.opacity(0.9) : Color.secondary)

                        Text("On-device")
                            .font(.caption2)
                            .foregroundStyle(isOutgoing ? Color.white.opacity(0.68) : Color.secondary.opacity(0.8))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: 270, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isOutgoing ? Color.black.opacity(0.15) : Color.secondary.opacity(0.09))
                )
            }

            if let transcribeError = transcriber.errors[attachment.id] {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L(transcribeError.message))
                        .font(.caption2)
                        .foregroundStyle(isOutgoing ? Color.yellow : .red)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 6) {
                        if let action = transcribeError.action {
                            Button {
                                transcriber.openSettings(for: action)
                            } label: {
                                Label(
                                    action == .openDictationSettings ? "Open Dictation Settings" : "Open Privacy Settings",
                                    systemImage: "gearshape"
                                )
                                .font(.caption2.weight(.medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .tint(isOutgoing ? .white : .accentColor)
                        }

                        Button {
                            handleTranscribeTap()
                        } label: {
                            Label("Retry", systemImage: "arrow.clockwise")
                                .font(.caption2.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .tint(isOutgoing ? .white : .accentColor)
                    }
                }
                .frame(maxWidth: 270, alignment: .leading)
            }

            if let err = player.playbackError, isThisActive {
                Text(L(err))
                    .font(.caption2)
                    .foregroundStyle(isOutgoing ? Color.yellow : .red)
            }
        }
        .padding(.top, 2)
        .task(id: localURL) {
            guard let localURL else { return }
            player.preloadMetadata(attachmentID: attachment.id, url: localURL)
            if player.pendingAutoPlayID == attachment.id {
                player.pendingAutoPlayID = nil
                player.togglePlay(attachmentID: attachment.id, url: localURL)
            }
            if transcriber.pendingAutoTranscribeID == attachment.id {
                transcriber.pendingAutoTranscribeID = nil
                await transcriber.transcribe(attachmentID: attachment.id, sourceURL: localURL)
            }
        }
        .nativeReactionContextMenu(
            priority: 1,
            onReact: onReact,
            onReactionUsed: onReactionUsed,
            macItems: {
                var specs: [ContextMenuItemSpec] = []
                if let localURL {
                    specs.append(.action(title: "Save Audio...", systemImage: "square.and.arrow.down") {
                        onSave(localURL)
                    })
                } else if hasRemotePayload && !isDownloading {
                    specs.append(.action(title: L("Download Voice Message"), systemImage: "arrow.down.circle") {
                        onDownload()
                    })
                }
                if onForward != nil || onToggleSelect != nil || messageActionSpecs != nil {
                    specs.append(.divider)
                    specs.append(contentsOf: AttachmentBubbleCard.selectionContextMenuSpecs(
                        isSelected: isSelected,
                        onToggleSelect: onToggleSelect,
                        onForward: onForward,
                        messageActionSpecs: messageActionSpecs
                    ))
                }
                return specs
            },
            fallbackMenu: {
                AnyView(Group {
                    if let reactionContextMenu {
                        reactionContextMenu()
                    }
                    if let localURL {
                        #if os(macOS)
                        Button("Save Audio...", systemImage: "square.and.arrow.down") {
                            onSave(localURL)
                        }
                        #else
                        ShareLink(item: localURL) {
                            Label("Save Audio", systemImage: "square.and.arrow.up")
                        }
                        #endif
                    } else if hasRemotePayload && !isDownloading {
                        Button(L("Download Voice Message"), systemImage: "arrow.down.circle") {
                            onDownload()
                        }
                    }
                    if onForward != nil || onToggleSelect != nil || messageContextMenu != nil {
                        Divider()
                        AttachmentBubbleCard.selectionContextMenuItems(
                            isSelected: isSelected,
                            onToggleSelect: onToggleSelect,
                            onForward: onForward,
                            reactionContextMenu: nil,
                            messageContextMenu: messageContextMenu
                        )
                    }
                })
            }
        )
    }

    private var waveformView: some View {
        let bars = player.waveform(for: attachment.id, barCount: barCount)
        return HStack(alignment: .center, spacing: barSpacing) {
            ForEach(0..<bars.count, id: \.self) { index in
                let barProgress = Double(index) / Double(max(1, bars.count - 1))
                let isBarPlayed = isThisActive && barProgress <= progress
                Capsule()
                    .fill(barColor(isPlayed: isBarPlayed))
                    .frame(width: barWidth, height: max(3, bars[index] * 21))
            }
        }
        .frame(width: waveformTotalWidth, height: 22, alignment: .leading)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let fraction = min(1, max(0, value.location.x / max(1, waveformTotalWidth)))
                    if isThisActive {
                        player.seek(attachmentID: attachment.id, progress: fraction)
                    }
                }
                .onEnded { value in
                    let fraction = min(1, max(0, value.location.x / max(1, waveformTotalWidth)))
                    if isThisActive {
                        player.seek(attachmentID: attachment.id, progress: fraction)
                    } else if let localURL {
                        player.togglePlay(attachmentID: attachment.id, url: localURL)
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(80))
                            player.seek(attachmentID: attachment.id, progress: fraction)
                        }
                    } else if hasRemotePayload && !isDownloading {
                        player.pendingAutoPlayID = attachment.id
                        onDownload()
                    }
                }
        )
    }

    private func barColor(isPlayed: Bool) -> Color {
        if isThisActive {
            if isPlayed {
                return isOutgoing ? Color.white : Color.accentColor
            }
            return isOutgoing ? Color.white.opacity(0.45) : Color.secondary.opacity(0.38)
        }
        return isOutgoing ? Color.white.opacity(0.65) : Color.secondary.opacity(0.55)
    }

    private func handlePlayTap() {
        if let localURL {
            player.togglePlay(attachmentID: attachment.id, url: localURL)
        } else if hasRemotePayload && !isDownloading {
            player.pendingAutoPlayID = attachment.id
            onDownload()
        }
    }

    private func handleTranscribeTap() {
        if let localURL {
            Task {
                await transcriber.transcribe(attachmentID: attachment.id, sourceURL: localURL)
            }
        } else if hasRemotePayload && !isDownloading {
            transcriber.pendingAutoTranscribeID = attachment.id
            onDownload()
        }
    }
}

private struct OptionalDraggableModifier: ViewModifier {
    let payload: String?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let payload, !payload.isEmpty {
            content.draggable(payload)
        } else {
            content
        }
    }
}

private struct OptionalSelectionTapModifier: ViewModifier {
    let isEnabled: Bool
    let action: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.onTapGesture(perform: action)
        } else {
            content
        }
    }
}

private struct TeamsCustomEmojiView: View {
    @Environment(AppState.self) private var appState
    let accountID: UUID
    let remoteURL: String
    let fallbackText: String

    @State private var localPath: String?

    var body: some View {
        Group {
            if let localPath, let image = platformImage(at: localPath) {
                image
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 16, height: 16)
            } else {
                Text(fallbackText)
                    .font(.caption)
            }
        }
        .task(id: remoteURL) {
            if localPath == nil {
                localPath = await appState.downloadReactionImage(accountID: accountID, remoteURL: remoteURL)
            }
        }
    }

    private func platformImage(at path: String) -> Image? {
        #if os(macOS)
        guard let ns = NSImage(contentsOfFile: path) else { return nil }
        return Image(nsImage: ns)
        #else
        guard let ui = UIImage(contentsOfFile: path) else { return nil }
        return Image(uiImage: ui)
        #endif
    }
}

private struct MediaGalleryGridView: View {
    let items: [MediaGalleryItem]
    let chatAreaWidth: CGFloat
    let isOutgoing: Bool
    let brandHex: String
    let downloadingAttachmentIDs: Set<UUID>
    let selectedAttachmentIDs: Set<UUID>
    let isSelectionMode: Bool
    let onDownload: (MessageAttachment) -> Void
    let onPreview: (MessageAttachment, URL) -> Void
    let onToggleSelect: (MessageAttachment) -> Void
    let onReactItem: ((Message, String) -> Void)?
    let onReactionUsed: () -> Void
    let messageActionSpecs: () -> [ContextMenuItemSpec]
    let attachmentDragPayloads: [UUID: String]

    @State private var isExpanded = false

    var body: some View {
        let layout = MediaGalleryLayout(
            itemCount: items.count,
            chatWidth: Double(chatAreaWidth),
            isExpanded: isExpanded
        )
        let visibleCount = min(items.count, layout.maxVisibleCount)
        let visibleItems = Array(items.prefix(visibleCount))
        let hiddenCount = items.count - visibleCount
        let gridColumns = Array(
            repeating: GridItem(.fixed(layout.tileSize), spacing: layout.spacing),
            count: layout.columns
        )

        LazyVGrid(columns: gridColumns, alignment: .leading, spacing: layout.spacing) {
            ForEach(Array(visibleItems.enumerated()), id: \.element.id) { index, item in
                let isOverflowTile = hiddenCount > 0 && index == visibleItems.count - 1
                MediaGalleryTileView(
                    attachment: item.attachment,
                    tileSize: layout.tileSize,
                    isDownloading: downloadingAttachmentIDs.contains(item.attachment.id),
                    isSelected: selectedAttachmentIDs.contains(item.attachment.id),
                    isSelectionMode: isSelectionMode,
                    overflowCount: isOverflowTile ? (hiddenCount + 1) : 0,
                    accountID: item.message.accountID,
                    brandHex: brandHex,
                    reactions: MessageBubbleView.groupedReactions(for: item.message.reactions),
                    onTap: {
                        if isOverflowTile {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                isExpanded = true
                            }
                        } else if isSelectionMode {
                            onToggleSelect(item.attachment)
                        } else if let path = item.attachment.localPath,
                                  FileManager.default.fileExists(atPath: path) {
                            onPreview(item.attachment, URL(fileURLWithPath: path))
                        } else {
                            onDownload(item.attachment)
                        }
                    },
                    onReact: onReactItem.map { handler in { emoji in handler(item.message, emoji) } },
                    onReactionUsed: onReactionUsed,
                    messageActionSpecs: messageActionSpecs,
                    dragPayload: attachmentDragPayloads[item.attachment.id]
                )
            }
        }
        .frame(width: layout.galleryWidth, alignment: .leading)
    }
}

private struct MediaGalleryTileView: View {
    let attachment: MessageAttachment
    let tileSize: CGFloat
    let isDownloading: Bool
    let isSelected: Bool
    let isSelectionMode: Bool
    let overflowCount: Int
    let accountID: UUID
    let brandHex: String
    let reactions: [(emoji: String, count: Int, isMine: Bool, imageURL: String?)]
    let onTap: () -> Void
    let onReact: ((String) -> Void)?
    let onReactionUsed: () -> Void
    let messageActionSpecs: () -> [ContextMenuItemSpec]
    let dragPayload: String?

    @State private var previewImage: Image?

    private var localURL: URL? {
        guard let path = attachment.localPath,
              FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        return URL(fileURLWithPath: path)
    }

    private var isVideo: Bool {
        MediaGalleryGrouper.isVideo(attachment)
    }

    var body: some View {
        Button(action: onTap) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.black.opacity(0.18))

                if localURL != nil {
                    if isVideo {
                        if let previewImage {
                            previewImage
                                .resizable()
                                .scaledToFill()
                        } else {
                            Color.black.opacity(0.7)
                        }
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: min(32, tileSize * 0.3)))
                            .foregroundStyle(.white)
                            .shadow(radius: 4)
                    } else if let previewImage {
                        previewImage
                            .resizable()
                            .scaledToFill()
                    }
                } else if isDownloading {
                    MultumSpinnerView(height: 16)
                        .controlSize(.small)
                } else {
                    VStack(spacing: 4) {
                        Image(systemName: isVideo ? "video.fill" : "photo")
                            .font(.system(size: min(22, tileSize * 0.22)))
                            .foregroundStyle(.white.opacity(0.85))
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.9))
                    }
                }

                if overflowCount > 0 {
                    Rectangle()
                        .fill(Color.black.opacity(0.55))
                    Text("+\(overflowCount)")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: tileSize, height: tileSize)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(alignment: .topTrailing) {
                if isSelectionMode {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 18))
                        .foregroundStyle(isSelected ? Color.accentColor : Color.white)
                        .shadow(radius: 2)
                        .padding(5)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if overflowCount == 0 && !reactions.isEmpty {
                    HStack(spacing: 3) {
                        ForEach(reactions.prefix(3), id: \.emoji) { entry in
                            Button {
                                if !entry.isMine {
                                    ReactionUsageStore.shared.recordUsage(of: entry.emoji)
                                    onReactionUsed()
                                }
                                onReact?(entry.emoji)
                            } label: {
                                HStack(spacing: 2) {
                                    if let imageURL = entry.imageURL {
                                        TeamsCustomEmojiView(
                                            accountID: accountID,
                                            remoteURL: imageURL,
                                            fallbackText: entry.emoji
                                        )
                                    } else {
                                        Text(entry.emoji)
                                            .font(.caption2)
                                    }
                                    if entry.count > 1 {
                                        Text("\(entry.count)")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.white)
                                    }
                                }
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(
                                    Capsule()
                                        .fill(entry.isMine ? Color(hex: brandHex).opacity(0.82) : Color.black.opacity(0.62))
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(entry.isMine ? Color.white.opacity(0.85) : Color.clear, lineWidth: 0.75)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(5)
                }
            }
        }
        .buttonStyle(.plain)
        .nativeReactionContextMenu(
            priority: 1,
            onReact: onReact,
            onReactionUsed: onReactionUsed,
            macItems: messageActionSpecs,
            fallbackMenu: { AnyView(EmptyView()) }
        )
        .onDrag {
            if let dragPayload {
                return NSItemProvider(object: dragPayload as NSString)
            }
            return NSItemProvider()
        }
        .task(id: localURL) {
            previewImage = nil
            guard let url = localURL else { return }
            if let image = await ChatMediaPreviewCache.shared.image(for: url, isVideo: isVideo), !Task.isCancelled {
                previewImage = Image(decorative: image, scale: 1.0)
            }
        }
    }
}
