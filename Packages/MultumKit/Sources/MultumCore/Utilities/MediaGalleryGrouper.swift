import Foundation

public struct MediaGalleryItem: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let message: Message
    public let attachment: MessageAttachment

    public init(message: Message, attachment: MessageAttachment) {
        self.id = attachment.id
        self.message = message
        self.attachment = attachment
    }
}

public struct MessageDisplayGroup: Identifiable, Sendable {
    public let id: UUID
    public let primaryMessage: Message
    public let messages: [Message]
    public let galleryItems: [MediaGalleryItem]

    public var isGallery: Bool {
        galleryItems.count >= 2
    }

    public init(messages: [Message]) {
        precondition(!messages.isEmpty)
        self.id = messages[0].id
        self.messages = messages
        self.galleryItems = messages.flatMap { msg in
            msg.attachments.map { MediaGalleryItem(message: msg, attachment: $0) }
        }
        // Prefer the message that carries a non-placeholder caption, otherwise the last message for latest timestamp/status.
        let captioned = messages.first { MediaGalleryGrouper.hasCaption($0) }
        let last = messages[messages.count - 1]
        if let captioned, captioned.id != last.id {
            self.primaryMessage = Message(
                id: last.id,
                conversationID: last.conversationID,
                accountID: last.accountID,
                providerID: last.providerID,
                remoteID: last.remoteID,
                senderID: last.senderID,
                senderName: last.senderName,
                senderAddress: last.senderAddress,
                body: captioned.body,
                subject: captioned.subject ?? last.subject,
                timestamp: last.timestamp,
                isOutgoing: last.isOutgoing,
                deliveryStatus: last.deliveryStatus,
                replyToMessageID: messages[0].replyToMessageID,
                replyToSenderName: messages[0].replyToSenderName,
                replyToPreview: messages[0].replyToPreview,
                attachments: messages.flatMap(\.attachments),
                reactions: messages.flatMap(\.reactions),
                isPinned: messages.contains(where: \.isPinned),
                isEdited: messages.contains(where: \.isEdited)
            )
        } else if messages.count > 1 {
            self.primaryMessage = Message(
                id: last.id,
                conversationID: last.conversationID,
                accountID: last.accountID,
                providerID: last.providerID,
                remoteID: last.remoteID,
                senderID: last.senderID,
                senderName: last.senderName,
                senderAddress: last.senderAddress,
                body: last.body,
                subject: last.subject,
                timestamp: last.timestamp,
                isOutgoing: last.isOutgoing,
                deliveryStatus: last.deliveryStatus,
                replyToMessageID: messages[0].replyToMessageID,
                replyToSenderName: messages[0].replyToSenderName,
                replyToPreview: messages[0].replyToPreview,
                attachments: messages.flatMap(\.attachments),
                reactions: messages.flatMap(\.reactions),
                isPinned: messages.contains(where: \.isPinned),
                isEdited: messages.contains(where: \.isEdited)
            )
        } else {
            self.primaryMessage = last
        }
    }
}

public struct MediaGalleryLayout: Equatable, Sendable {
    public let galleryWidth: Double
    public let columns: Int
    public let tileSize: Double
    public let maxVisibleCount: Int
    public let spacing: Double

    public init(itemCount: Int, chatWidth: Double, isExpanded: Bool = false) {
        let clampedChat = max(320.0, chatWidth)
        let spacing = 3.0
        self.spacing = spacing
        self.galleryWidth = min(max(220.0, clampedChat * 0.66), 540.0)

        let cols: Int
        if itemCount <= 1 {
            cols = 1
        } else if clampedChat < 420 {
            cols = 2
        } else if clampedChat < 680 {
            cols = (itemCount == 2 || itemCount == 4) ? 2 : 3
        } else {
            if itemCount == 2 {
                cols = 2
            } else if itemCount == 3 || itemCount == 5 || itemCount == 6 {
                cols = 3
            } else {
                cols = 4
            }
        }
        self.columns = cols
        self.tileSize = max(64.0, (self.galleryWidth - spacing * Double(cols - 1)) / Double(cols))

        if isExpanded {
            self.maxVisibleCount = itemCount
        } else if clampedChat < 420 {
            self.maxVisibleCount = 4
        } else if clampedChat < 680 {
            self.maxVisibleCount = 6
        } else {
            self.maxVisibleCount = 9
        }
    }
}

public enum MediaGalleryGrouper {
    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "tif", "tiff", "bmp"
    ]
    private static let videoExtensions: Set<String> = [
        "mp4", "m4v", "mov"
    ]
    private static let mediaPlaceholders: Set<String> = [
        "[photo]", "[video]", "[media]", "photo", "video", "📷 photo", "🎥 video", "🖼️ photo", "🎬 video"
    ]

    public static func isPhotoOrVideo(_ attachment: MessageAttachment) -> Bool {
        let mime = attachment.mimeType.lowercased()
        let ext = (attachment.filename as NSString).pathExtension.lowercased()
        if mime == "application/x-tgsticker" || ext == "tgs" {
            return false
        }
        if mime.hasPrefix("audio/") {
            return false
        }
        return mime.hasPrefix("image/")
            || mime.hasPrefix("video/")
            || imageExtensions.contains(ext)
            || videoExtensions.contains(ext)
    }

    public static func isVideo(_ attachment: MessageAttachment) -> Bool {
        let mime = attachment.mimeType.lowercased()
        let ext = (attachment.filename as NSString).pathExtension.lowercased()
        return mime.hasPrefix("video/") || videoExtensions.contains(ext)
    }

    public static func hasCaption(_ message: Message) -> Bool {
        let trimmed = message.body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return !mediaPlaceholders.contains(trimmed.lowercased())
    }

    public static func isGalleryEligible(_ message: Message) -> Bool {
        guard !message.attachments.isEmpty else { return false }
        let trimmed = message.body.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed == "[sticker]" || trimmed == "sticker" || trimmed == "🖼️ sticker" {
            return false
        }
        return message.attachments.allSatisfy { isPhotoOrVideo($0) }
    }

    public static func canGroup(_ prev: Message, with curr: Message, timeWindowSeconds: TimeInterval = 60) -> Bool {
        guard isGalleryEligible(prev), isGalleryEligible(curr) else { return false }
        guard prev.accountID == curr.accountID,
              prev.providerID == curr.providerID,
              prev.isOutgoing == curr.isOutgoing else {
            return false
        }
        if !prev.isOutgoing {
            let sameSenderID = !prev.senderID.isEmpty && !curr.senderID.isEmpty && prev.senderID == curr.senderID
            let sameSenderName = prev.senderName.caseInsensitiveCompare(curr.senderName) == .orderedSame
            guard sameSenderID || sameSenderName else { return false }
        }
        guard abs(curr.timestamp.timeIntervalSince(prev.timestamp)) <= timeWindowSeconds else {
            return false
        }
        guard curr.replyToMessageID == nil else { return false }
        return true
    }

    public static func groupMessages(_ messages: [Message], timeWindowSeconds: TimeInterval = 60) -> [MessageDisplayGroup] {
        var groups: [MessageDisplayGroup] = []
        var currentBatch: [Message] = []

        func flush() {
            guard !currentBatch.isEmpty else { return }
            groups.append(MessageDisplayGroup(messages: currentBatch))
            currentBatch.removeAll(keepingCapacity: true)
        }

        for msg in messages {
            if let last = currentBatch.last,
               canGroup(last, with: msg, timeWindowSeconds: timeWindowSeconds),
               !(currentBatch.contains(where: { hasCaption($0) }) && hasCaption(msg)) {
                currentBatch.append(msg)
            } else {
                flush()
                currentBatch.append(msg)
            }
        }
        flush()
        return groups
    }
}
