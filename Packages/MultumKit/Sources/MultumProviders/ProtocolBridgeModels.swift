import Foundation
import OSLog
import MultumCore

private let protocolBridgeLogger = Logger(subsystem: "enotix.MultumChat", category: "ProtocolBridge")

public struct NativeConversationUpdate: Sendable {
    public let accountID: UUID
    public let remoteID: String
    public let title: String
    public let isGroup: Bool
    public let unreadCount: Int
    public let lastMessageTimestamp: Date
    public let lastMessagePreview: String
    public let isArchived: Bool?
    public let isPinned: Bool?
    public let avatarURL: String?
    public let parentRemoteID: String?
    public let hasSubchats: Bool
    public let presence: UserPresence
    public var aliasRemoteIDs: [String] = []
    public var identityOnly: Bool = false
    public var participantCount: Int? = nil
}

public struct NativeMessageAttachmentPayload: Decodable, Sendable {
    public let filename: String
    public let mimeType: String
    public let byteSize: Int64
    public let localPath: String
    public let thumbnailPath: String
    public let remotePayload: String
    public let isRoundVideo: Bool

    private enum CodingKeys: String, CodingKey {
        case filename, mimeType, byteSize, localPath, thumbnailPath, remotePayload, isRoundVideo
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.filename = try c.decodeIfPresent(String.self, forKey: .filename) ?? "Attachment"
        self.mimeType = try c.decodeIfPresent(String.self, forKey: .mimeType) ?? "application/octet-stream"
        self.byteSize = try c.decodeIfPresent(Int64.self, forKey: .byteSize) ?? 0
        self.localPath = try c.decodeIfPresent(String.self, forKey: .localPath) ?? ""
        self.thumbnailPath = try c.decodeIfPresent(String.self, forKey: .thumbnailPath) ?? ""
        self.remotePayload = try c.decodeIfPresent(String.self, forKey: .remotePayload) ?? ""
        self.isRoundVideo = try c.decodeIfPresent(Bool.self, forKey: .isRoundVideo) ?? false
    }
}

public struct NativeReactionPayload: Decodable, Sendable {
    public let conversationRemoteID: String
    public let targetMessageRemoteID: String
    public let emoji: String
    public let senderID: String
    public let senderName: String
    public let isFromMe: Bool
    public let timestamp: Int64

    private enum CodingKeys: String, CodingKey {
        case conversationRemoteID, targetMessageRemoteID, emoji, senderID, senderName, isFromMe, timestamp
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.conversationRemoteID = try c.decodeIfPresent(String.self, forKey: .conversationRemoteID) ?? ""
        self.targetMessageRemoteID = try c.decodeIfPresent(String.self, forKey: .targetMessageRemoteID) ?? ""
        self.emoji = try c.decodeIfPresent(String.self, forKey: .emoji) ?? ""
        self.senderID = try c.decodeIfPresent(String.self, forKey: .senderID) ?? ""
        self.senderName = try c.decodeIfPresent(String.self, forKey: .senderName) ?? ""
        self.isFromMe = try c.decodeIfPresent(Bool.self, forKey: .isFromMe) ?? false
        self.timestamp = try c.decodeIfPresent(Int64.self, forKey: .timestamp) ?? 0
    }

    public func toMessageReaction() -> MessageReaction {
        MessageReaction(
            emoji: emoji,
            senderID: senderID,
            senderName: senderName.isEmpty ? (isFromMe ? "You" : senderID) : senderName,
            isFromMe: isFromMe,
            timestamp: timestamp > 0 ? Date(timeIntervalSince1970: TimeInterval(timestamp)) : Date()
        )
    }
}

public struct NativeReceiptPayload: Decodable, Sendable {
    public let conversationRemoteID: String
    public let messageRemoteIDs: [String]
    public let status: String

    private enum CodingKeys: String, CodingKey {
        case conversationRemoteID, messageRemoteIDs, status
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.conversationRemoteID = try c.decodeIfPresent(String.self, forKey: .conversationRemoteID) ?? ""
        self.messageRemoteIDs = try c.decodeIfPresent([String].self, forKey: .messageRemoteIDs) ?? []
        self.status = try c.decodeIfPresent(String.self, forKey: .status) ?? ""
    }
}

public struct NativeButtonPayload: Decodable, Sendable {
    public let id: String
    public let text: String
    public let kind: String
    public let data: String?
    public let url: String?
    public let isInline: Bool

    private enum CodingKeys: String, CodingKey {
        case id, text, kind, data, url, isInline
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        self.text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "unsupported"
        self.data = try c.decodeIfPresent(String.self, forKey: .data)
        self.url = try c.decodeIfPresent(String.self, forKey: .url)
        self.isInline = try c.decodeIfPresent(Bool.self, forKey: .isInline) ?? true
    }

    public func toMessageButton() -> MessageButton {
        MessageButton(
            id: id,
            text: text,
            kind: MessageButtonKind(rawValue: kind) ?? .unsupported,
            data: data,
            url: url,
            isInline: isInline
        )
    }
}

public struct NativeMessagePayload: Decodable, Sendable {
    public let remoteID: String
    public let conversationRemoteID: String
    public let senderID: String
    public let senderName: String
    public let body: String
    public let timestamp: Double
    public let isOutgoing: Bool
    public let deliveryStatus: String
    public let replyToMessageID: String
    public let replyToSenderName: String
    public let replyToPreview: String
    public let attachments: [NativeMessageAttachmentPayload]
    public let reactions: [NativeReactionPayload]
    public let isPinned: Bool
    public let isEdited: Bool
    public let buttons: [[NativeButtonPayload]]

    private enum CodingKeys: String, CodingKey {
        case remoteID, conversationRemoteID, senderID, senderName, body, timestamp, isOutgoing, deliveryStatus, replyToMessageID, replyToSenderName, replyToPreview, attachments, reactions, isPinned, isEdited, buttons
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.remoteID = try c.decode(String.self, forKey: .remoteID)
        self.conversationRemoteID = try c.decode(String.self, forKey: .conversationRemoteID)
        self.senderID = try c.decodeIfPresent(String.self, forKey: .senderID) ?? ""
        self.senderName = try c.decodeIfPresent(String.self, forKey: .senderName) ?? ""
        self.body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
        self.timestamp = try c.decodeIfPresent(Double.self, forKey: .timestamp) ?? 0
        self.isOutgoing = try c.decodeIfPresent(Bool.self, forKey: .isOutgoing) ?? false
        self.deliveryStatus = try c.decodeIfPresent(String.self, forKey: .deliveryStatus) ?? ""
        self.replyToMessageID = try c.decodeIfPresent(String.self, forKey: .replyToMessageID) ?? ""
        self.replyToSenderName = try c.decodeIfPresent(String.self, forKey: .replyToSenderName) ?? ""
        self.replyToPreview = try c.decodeIfPresent(String.self, forKey: .replyToPreview) ?? ""
        self.attachments = try c.decodeIfPresent([NativeMessageAttachmentPayload].self, forKey: .attachments) ?? []
        self.reactions = try c.decodeIfPresent([NativeReactionPayload].self, forKey: .reactions) ?? []
        self.isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        self.isEdited = try c.decodeIfPresent(Bool.self, forKey: .isEdited) ?? false
        self.buttons = try c.decodeIfPresent([[NativeButtonPayload]].self, forKey: .buttons) ?? []
    }
}

struct NativeConversationPayload: Decodable {
    let remoteID: String
    let title: String
    let isGroup: Bool
    let unreadCount: Int
    let lastMessageTimestamp: Int64
    let lastMessagePreview: String
    let isArchived: Bool?
    let isPinned: Bool?
    let avatarURL: String?
    let parentRemoteID: String?
    let hasSubchats: Bool?
    let presence: String?
    let aliasRemoteIDs: [String]?
    let identityOnly: Bool?
    let participantCount: Int?
}

public enum NativeProtocolMapper {
    public static func toMessages(
        _ payloads: [NativeMessagePayload],
        accountID: UUID,
        conversationID: UUID,
        providerID: ProviderID
    ) -> [Message] {
        NativePayloadDecoder.toMessages(
            payloads,
            accountID: accountID,
            conversationID: conversationID,
            providerID: providerID
        )
    }
}

enum NativePayloadDecoder {
    static func decodeConversation(accountID: UUID, json: String) -> NativeConversationUpdate? {
        guard let data = json.data(using: .utf8) else { return nil }
        do {
            let dto = try JSONDecoder().decode(NativeConversationPayload.self, from: data)
            guard !dto.remoteID.isEmpty else { return nil }
            let ts = dto.lastMessageTimestamp > 0
                ? Date(timeIntervalSince1970: TimeInterval(dto.lastMessageTimestamp))
                : Date(timeIntervalSince1970: 0)
            return NativeConversationUpdate(
                accountID: accountID,
                remoteID: dto.remoteID,
                title: dto.title.isEmpty ? dto.remoteID : dto.title,
                isGroup: dto.isGroup,
                unreadCount: dto.unreadCount,
                lastMessageTimestamp: ts,
                lastMessagePreview: dto.lastMessagePreview,
                isArchived: dto.isArchived,
                isPinned: dto.isPinned,
                avatarURL: (dto.avatarURL?.isEmpty == false) ? dto.avatarURL : nil,
                parentRemoteID: (dto.parentRemoteID?.isEmpty == false) ? dto.parentRemoteID : nil,
                hasSubchats: dto.hasSubchats ?? false,
                presence: dto.presence.flatMap { UserPresence(rawValue: $0) } ?? .unknown,
                aliasRemoteIDs: dto.aliasRemoteIDs ?? [],
                identityOnly: dto.identityOnly ?? false,
                participantCount: dto.participantCount
            )
        } catch {
            protocolBridgeLogger.error("Failed to decode native conversation JSON: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    static func decodeMessages(json: String) -> [NativeMessagePayload] {
        guard let data = json.data(using: .utf8) else { return [] }
        do {
            return try JSONDecoder().decode([NativeMessagePayload].self, from: data)
        } catch {
            protocolBridgeLogger.error("Failed to decode native messages JSON: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    static func decodeReaction(json: String) -> NativeReactionPayload? {
        guard let data = json.data(using: .utf8) else { return nil }
        do {
            let payload = try JSONDecoder().decode(NativeReactionPayload.self, from: data)
            return payload.targetMessageRemoteID.isEmpty ? nil : payload
        } catch {
            protocolBridgeLogger.error("Failed to decode native reaction JSON: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    static func decodeReactions(json: String) -> [NativeReactionPayload] {
        guard let data = json.data(using: .utf8) else { return [] }
        do {
            return try JSONDecoder().decode([NativeReactionPayload].self, from: data)
                .filter { !$0.emoji.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        } catch {
            protocolBridgeLogger.error("Failed to decode native reactions JSON: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    static func decodeReceipt(json: String) -> NativeReceiptPayload? {
        guard let data = json.data(using: .utf8) else { return nil }
        do {
            let payload = try JSONDecoder().decode(NativeReceiptPayload.self, from: data)
            return payload.messageRemoteIDs.isEmpty ? nil : payload
        } catch {
            protocolBridgeLogger.error("Failed to decode native receipt JSON: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    static func toMessages(
        _ payloads: [NativeMessagePayload],
        accountID: UUID,
        conversationID: UUID,
        providerID: ProviderID
    ) -> [Message] {
        payloads.map { dto in
            let atts = dto.attachments.map { att in
                MessageAttachment(
                    filename: att.filename,
                    mimeType: att.mimeType,
                    byteSize: att.byteSize,
                    localPath: att.localPath.isEmpty ? nil : att.localPath,
                    thumbnailPath: att.thumbnailPath.isEmpty ? nil : att.thumbnailPath,
                    remotePayload: att.remotePayload.isEmpty ? nil : att.remotePayload,
                    isRoundVideo: att.isRoundVideo
                )
            }
            let reactions = dto.reactions
                .filter { !$0.emoji.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .map { $0.toMessageReaction() }
            let deliveryStatus = MessageDeliveryStatus(rawValue: dto.deliveryStatus) ?? (dto.isOutgoing ? .sent : .read)
            return Message(
                conversationID: conversationID,
                accountID: accountID,
                providerID: providerID,
                remoteID: dto.remoteID,
                senderID: dto.senderID,
                senderName: dto.senderName,
                body: dto.body,
                timestamp: Date(timeIntervalSince1970: TimeInterval(dto.timestamp)),
                isOutgoing: dto.isOutgoing,
                deliveryStatus: deliveryStatus,
                replyToMessageID: dto.replyToMessageID.isEmpty ? nil : dto.replyToMessageID,
                replyToSenderName: dto.replyToSenderName.isEmpty ? nil : dto.replyToSenderName,
                replyToPreview: dto.replyToPreview.isEmpty ? nil : dto.replyToPreview,
                attachments: atts,
                reactions: reactions,
                isPinned: dto.isPinned,
                isEdited: dto.isEdited,
                buttons: dto.buttons.isEmpty ? nil : dto.buttons.map { row in row.map { $0.toMessageButton() } }
            )
        }
    }
}
