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
        galleryItems.count >= 2 && galleryItems.allSatisfy { MediaGalleryGrouper.isPhotoOrVideo($0.attachment) }
    }

    public init(messages: [Message], id: UUID? = nil) {
        precondition(!messages.isEmpty)
        self.id = id ?? messages[0].id
        self.messages = messages
        self.galleryItems = messages.flatMap { msg in
            msg.attachments.map { MediaGalleryItem(message: msg, attachment: $0) }
        }
        let captions = messages.filter { MediaGalleryGrouper.hasCaption($0) }.map(\.body)
        let last = messages[messages.count - 1]
        if messages.count > 1 {
            self.primaryMessage = Message(
                id: last.id,
                conversationID: last.conversationID,
                accountID: last.accountID,
                providerID: last.providerID,
                remoteID: last.remoteID,
                senderID: last.senderID,
                senderName: last.senderName,
                senderAddress: last.senderAddress,
                body: captions.joined(separator: "\n\n"),
                subject: messages.compactMap(\.subject).first,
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
        guard !attachment.isRoundVideo else { return false }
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

    private static func hasSameSender(_ prev: Message, _ curr: Message) -> Bool {
        guard prev.accountID == curr.accountID,
              prev.conversationID == curr.conversationID,
              prev.providerID == curr.providerID,
              prev.isOutgoing == curr.isOutgoing else { return false }
        if prev.isOutgoing { return true }
        if !prev.senderID.isEmpty && !curr.senderID.isEmpty {
            return prev.senderID == curr.senderID
        }
        if let previousAddress = prev.senderAddress, let currentAddress = curr.senderAddress,
           !previousAddress.isEmpty, !currentAddress.isEmpty {
            return previousAddress.caseInsensitiveCompare(currentAddress) == .orderedSame
        }
        return !prev.senderName.isEmpty && !curr.senderName.isEmpty
            && prev.senderName.caseInsensitiveCompare(curr.senderName) == .orderedSame
    }

    public static func canGroup(_ prev: Message, with curr: Message, timeWindowSeconds: TimeInterval = 300) -> Bool {
        isGalleryEligible(prev) && isGalleryEligible(curr)
            && !hasCaption(prev) && !hasCaption(curr)
            && hasSameSender(prev, curr)
            && (0...max(0, timeWindowSeconds)).contains(curr.timestamp.timeIntervalSince(prev.timestamp))
    }

    /// Keep existing scroll targets and player state when a prepended page
    /// expands a gallery. A split may claim an old row ID only once.
    public static func preservingIdentity(_ groups: [MessageDisplayGroup], from previous: [MessageDisplayGroup], preferredID: UUID? = nil) -> [MessageDisplayGroup] {
        var oldIDs: [UUID: UUID] = [:]
        for group in previous { for message in group.messages { oldIDs[message.id] = group.id } }
        var owners: [UUID: Int] = [:]
        for (index, group) in groups.enumerated() { for message in group.messages { owners[message.id] = index } }
        var used = Set<UUID>()
        return groups.enumerated().map { index, group in
            let candidates = group.messages.compactMap { oldIDs[$0.id] }.filter {
                owners[$0] == nil || owners[$0] == index
            }
            let preferred = preferredID.flatMap { candidates.contains($0) ? $0 : nil }
            let id = ([preferred].compactMap { $0 } + candidates + [group.id])
                .first(where: { !used.contains($0) }) ?? group.id
            used.insert(id)
            return MessageDisplayGroup(messages: group.messages, id: id)
        }
    }

    public static func groupMessages(_ messages: [Message], timeWindowSeconds: TimeInterval = 300) -> [MessageDisplayGroup] {
        var groups: [MessageDisplayGroup] = []
        var currentBatch: [Message] = []

        func flush() {
            if !currentBatch.isEmpty {
                groups.append(MessageDisplayGroup(messages: currentBatch))
                currentBatch.removeAll(keepingCapacity: true)
            }
        }

        for msg in messages {
            if isGalleryEligible(msg) && !hasCaption(msg) {
                if let first = currentBatch.first,
                   hasSameSender(first, msg),
                   (0...max(0, timeWindowSeconds)).contains(msg.timestamp.timeIntervalSince(first.timestamp)) {
                    currentBatch.append(msg)
                    continue
                }
                flush()
                currentBatch.append(msg)
            } else {
                flush()
                groups.append(MessageDisplayGroup(messages: [msg]))
            }
        }
        flush()
        return groups
    }
}
