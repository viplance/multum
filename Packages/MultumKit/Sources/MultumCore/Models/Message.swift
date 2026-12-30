import Foundation

public struct MessageAttachment: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let filename: String
    public let mimeType: String
    public let byteSize: Int64
    public let localPath: String?
    public let thumbnailPath: String?
    public let remotePayload: String?
    public let isRoundVideo: Bool

    private enum CodingKeys: String, CodingKey {
        case id, filename, mimeType, byteSize, localPath, thumbnailPath, remotePayload, isRoundVideo
    }

    public init(
        id: UUID = UUID(),
        filename: String,
        mimeType: String = "application/octet-stream",
        byteSize: Int64 = 0,
        localPath: String? = nil,
        thumbnailPath: String? = nil,
        remotePayload: String? = nil,
        isRoundVideo: Bool = false
    ) {
        self.id = id
        self.filename = filename
        self.mimeType = mimeType
        self.byteSize = byteSize
        self.localPath = localPath
        self.thumbnailPath = thumbnailPath
        self.remotePayload = remotePayload
        self.isRoundVideo = isRoundVideo
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.filename = try container.decode(String.self, forKey: .filename)
        self.mimeType = try container.decodeIfPresent(String.self, forKey: .mimeType) ?? "application/octet-stream"
        self.byteSize = try container.decodeIfPresent(Int64.self, forKey: .byteSize) ?? 0
        self.localPath = try container.decodeIfPresent(String.self, forKey: .localPath)
        self.thumbnailPath = try container.decodeIfPresent(String.self, forKey: .thumbnailPath)
        self.remotePayload = try container.decodeIfPresent(String.self, forKey: .remotePayload)
        self.isRoundVideo = try container.decodeIfPresent(Bool.self, forKey: .isRoundVideo) ?? false
    }

    /// A missing size is unknown metadata, not evidence that the remote file changed.
    public func matchesRemoteMedia(_ other: MessageAttachment) -> Bool {
        guard filename == other.filename, mimeType == other.mimeType,
              byteSize == 0 || other.byteSize == 0 || byteSize == other.byteSize else { return false }
        if let payload = remotePayload, !payload.isEmpty,
           let otherPayload = other.remotePayload, !otherPayload.isEmpty {
            return payload == otherPayload
        }
        return id == other.id
    }

    /// Returns a copy with an updated local file path (and optional thumbnail), preserving identity and remote payload.
    public func updatingLocalPath(_ newLocalPath: String, thumbnailPath newThumb: String? = nil) -> MessageAttachment {
        MessageAttachment(
            id: id,
            filename: filename,
            mimeType: mimeType,
            byteSize: byteSize,
            localPath: newLocalPath,
            thumbnailPath: newThumb ?? thumbnailPath,
            remotePayload: remotePayload,
            isRoundVideo: isRoundVideo
        )
    }
}

public enum MessageDeliveryStatus: String, Hashable, Codable, Sendable {
    case sending
    case sent
    case delivered
    case read
    case failed

    public var rank: Int {
        switch self {
        case .failed: -1
        case .sending: 0
        case .sent: 1
        case .delivered: 2
        case .read: 3
        }
    }
}

public struct MessageReaction: Hashable, Codable, Sendable {
    public let emoji: String
    public let senderID: String
    public let senderName: String
    public let isFromMe: Bool
    public let timestamp: Date
    public let imageURL: String?

    public init(
        emoji: String,
        senderID: String,
        senderName: String,
        isFromMe: Bool,
        timestamp: Date = Date(),
        imageURL: String? = nil
    ) {
        self.emoji = emoji
        self.senderID = senderID
        self.senderName = senderName
        self.isFromMe = isFromMe
        self.timestamp = timestamp
        self.imageURL = imageURL
    }
}

public struct Message: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let conversationID: UUID
    public let accountID: UUID
    public let providerID: ProviderID
    public let remoteID: String
    public let senderID: String
    public let senderName: String
    public let senderAddress: String?
    public let body: String
    public let subject: String?
    public let timestamp: Date
    public let isOutgoing: Bool
    public let deliveryStatus: MessageDeliveryStatus
    public let replyToMessageID: String?
    public let replyToSenderName: String?
    public let replyToPreview: String?
    public let emailMessageID: String?
    public let inReplyToHeader: String?
    public let referencesHeader: [String]
    public let threadID: String?
    public let attachments: [MessageAttachment]
    public let reactions: [MessageReaction]
    /// Transport metadata only. False means the response omitted reaction state;
    /// true permits an explicit empty snapshot to remove previously saved reactions.
    public let reactionsAreAuthoritative: Bool?
    public let isPinned: Bool
    public let isEdited: Bool
    public let mentions: [MessageMention]?
    public let translatedBody: String?
    public let translatedLanguage: String?
    public let buttons: [[MessageButton]]?

    public init(
        id: UUID = UUID(),
        conversationID: UUID,
        accountID: UUID,
        providerID: ProviderID,
        remoteID: String,
        senderID: String,
        senderName: String,
        senderAddress: String? = nil,
        body: String,
        subject: String? = nil,
        timestamp: Date = Date(),
        isOutgoing: Bool = false,
        deliveryStatus: MessageDeliveryStatus? = nil,
        replyToMessageID: String? = nil,
        replyToSenderName: String? = nil,
        replyToPreview: String? = nil,
        emailMessageID: String? = nil,
        inReplyToHeader: String? = nil,
        referencesHeader: [String] = [],
        threadID: String? = nil,
        attachments: [MessageAttachment] = [],
        reactions: [MessageReaction] = [],
        reactionsAreAuthoritative: Bool? = nil,
        isPinned: Bool = false,
        isEdited: Bool = false,
        mentions: [MessageMention]? = nil,
        translatedBody: String? = nil,
        translatedLanguage: String? = nil,
        buttons: [[MessageButton]]? = nil
    ) {
        self.id = id
        self.conversationID = conversationID
        self.accountID = accountID
        self.providerID = providerID
        self.remoteID = remoteID
        self.senderID = senderID
        self.senderName = senderName
        self.senderAddress = senderAddress
        self.body = body
        self.subject = subject
        self.timestamp = timestamp
        self.isOutgoing = isOutgoing
        self.deliveryStatus = deliveryStatus ?? (isOutgoing ? .sent : .read)
        self.replyToMessageID = replyToMessageID
        self.replyToSenderName = replyToSenderName
        self.replyToPreview = replyToPreview
        self.emailMessageID = emailMessageID
        self.inReplyToHeader = inReplyToHeader
        self.referencesHeader = referencesHeader
        self.threadID = threadID
        self.attachments = attachments
        self.reactions = reactions
        self.reactionsAreAuthoritative = reactionsAreAuthoritative
        self.isPinned = isPinned
        self.isEdited = isEdited
        self.mentions = mentions
        self.translatedBody = translatedBody
        self.translatedLanguage = translatedLanguage
        self.buttons = buttons
    }

    /// Returns a copy with an updated cached translation while keeping all other fields unchanged.
    public func updatingTranslation(_ newTranslatedBody: String?, language: String?) -> Message {
        Message(
            id: id,
            conversationID: conversationID,
            accountID: accountID,
            providerID: providerID,
            remoteID: remoteID,
            senderID: senderID,
            senderName: senderName,
            senderAddress: senderAddress,
            body: body,
            subject: subject,
            timestamp: timestamp,
            isOutgoing: isOutgoing,
            deliveryStatus: deliveryStatus,
            replyToMessageID: replyToMessageID,
            replyToSenderName: replyToSenderName,
            replyToPreview: replyToPreview,
            emailMessageID: emailMessageID,
            inReplyToHeader: inReplyToHeader,
            referencesHeader: referencesHeader,
            threadID: threadID,
            attachments: attachments,
            reactions: reactions,
            reactionsAreAuthoritative: reactionsAreAuthoritative,
            isPinned: isPinned,
            isEdited: isEdited,
            mentions: mentions,
            translatedBody: newTranslatedBody,
            translatedLanguage: language
        )
    }

    /// Returns a copy with updated reactions while keeping all other fields unchanged.
    public func updatingReactions(_ newReactions: [MessageReaction]) -> Message {
        Message(
            id: id,
            conversationID: conversationID,
            accountID: accountID,
            providerID: providerID,
            remoteID: remoteID,
            senderID: senderID,
            senderName: senderName,
            senderAddress: senderAddress,
            body: body,
            subject: subject,
            timestamp: timestamp,
            isOutgoing: isOutgoing,
            deliveryStatus: deliveryStatus,
            replyToMessageID: replyToMessageID,
            replyToSenderName: replyToSenderName,
            replyToPreview: replyToPreview,
            emailMessageID: emailMessageID,
            inReplyToHeader: inReplyToHeader,
            referencesHeader: referencesHeader,
            threadID: threadID,
            attachments: attachments,
            reactions: newReactions,
            reactionsAreAuthoritative: true,
            isPinned: isPinned,
            isEdited: isEdited,
            mentions: mentions
        )
    }

    /// Returns a copy with updated attachments while keeping all other fields unchanged.
    public func updatingAttachments(_ newAttachments: [MessageAttachment]) -> Message {
        Message(
            id: id,
            conversationID: conversationID,
            accountID: accountID,
            providerID: providerID,
            remoteID: remoteID,
            senderID: senderID,
            senderName: senderName,
            senderAddress: senderAddress,
            body: body,
            subject: subject,
            timestamp: timestamp,
            isOutgoing: isOutgoing,
            deliveryStatus: deliveryStatus,
            replyToMessageID: replyToMessageID,
            replyToSenderName: replyToSenderName,
            replyToPreview: replyToPreview,
            emailMessageID: emailMessageID,
            inReplyToHeader: inReplyToHeader,
            referencesHeader: referencesHeader,
            threadID: threadID,
            attachments: newAttachments,
            reactions: reactions,
            reactionsAreAuthoritative: reactionsAreAuthoritative,
            isPinned: isPinned,
            isEdited: isEdited,
            mentions: mentions
        )
    }

    /// Returns a copy with an updated delivery/read status while keeping all other fields unchanged.
    public func updatingDeliveryStatus(_ newStatus: MessageDeliveryStatus) -> Message {
        Message(
            id: id,
            conversationID: conversationID,
            accountID: accountID,
            providerID: providerID,
            remoteID: remoteID,
            senderID: senderID,
            senderName: senderName,
            senderAddress: senderAddress,
            body: body,
            subject: subject,
            timestamp: timestamp,
            isOutgoing: isOutgoing,
            deliveryStatus: newStatus,
            replyToMessageID: replyToMessageID,
            replyToSenderName: replyToSenderName,
            replyToPreview: replyToPreview,
            emailMessageID: emailMessageID,
            inReplyToHeader: inReplyToHeader,
            referencesHeader: referencesHeader,
            threadID: threadID,
            attachments: attachments,
            reactions: reactions,
            reactionsAreAuthoritative: reactionsAreAuthoritative,
            isPinned: isPinned,
            isEdited: isEdited,
            mentions: mentions
        )
    }

    /// Returns a copy with an updated pinned state while keeping all other fields unchanged.
    public func updatingPinned(_ newPinned: Bool) -> Message {
        Message(
            id: id,
            conversationID: conversationID,
            accountID: accountID,
            providerID: providerID,
            remoteID: remoteID,
            senderID: senderID,
            senderName: senderName,
            senderAddress: senderAddress,
            body: body,
            subject: subject,
            timestamp: timestamp,
            isOutgoing: isOutgoing,
            deliveryStatus: deliveryStatus,
            replyToMessageID: replyToMessageID,
            replyToSenderName: replyToSenderName,
            replyToPreview: replyToPreview,
            emailMessageID: emailMessageID,
            inReplyToHeader: inReplyToHeader,
            referencesHeader: referencesHeader,
            threadID: threadID,
            attachments: attachments,
            reactions: reactions,
            reactionsAreAuthoritative: reactionsAreAuthoritative,
            isPinned: newPinned,
            isEdited: isEdited,
            mentions: mentions
        )
    }

    /// Returns a copy with an updated body and edited flag while keeping all other fields unchanged.
    public func updatingBody(_ newBody: String, isEdited: Bool = true) -> Message {
        Message(
            id: id,
            conversationID: conversationID,
            accountID: accountID,
            providerID: providerID,
            remoteID: remoteID,
            senderID: senderID,
            senderName: senderName,
            senderAddress: senderAddress,
            body: newBody,
            subject: subject,
            timestamp: timestamp,
            isOutgoing: isOutgoing,
            deliveryStatus: deliveryStatus,
            replyToMessageID: replyToMessageID,
            replyToSenderName: replyToSenderName,
            replyToPreview: replyToPreview,
            emailMessageID: emailMessageID,
            inReplyToHeader: inReplyToHeader,
            referencesHeader: referencesHeader,
            threadID: threadID,
            attachments: attachments,
            reactions: reactions,
            reactionsAreAuthoritative: reactionsAreAuthoritative,
            isPinned: isPinned,
            isEdited: isEdited,
            mentions: newBody == body ? mentions : []
        )
    }
}
