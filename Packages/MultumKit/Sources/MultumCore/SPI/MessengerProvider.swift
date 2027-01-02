import Foundation
import UniformTypeIdentifiers

public struct AuthResult: Sendable, Equatable {
    public let isAuthenticated: Bool
    public let accountIdentifier: String
    public let updatedSecrets: [String: String]
    public let updatedCookies: [String: String]

    public init(
        isAuthenticated: Bool,
        accountIdentifier: String,
        updatedSecrets: [String: String] = [:],
        updatedCookies: [String: String] = [:]
    ) {
        self.isAuthenticated = isAuthenticated
        self.accountIdentifier = accountIdentifier
        self.updatedSecrets = updatedSecrets
        self.updatedCookies = updatedCookies
    }
}

public enum ProviderError: LocalizedError, Sendable {
    case missingCredentials(String)
    case authenticationFailed(String)
    case networkFailure(String)
    case protocolError(String)
    case unsupportedCapability(String)

    public var errorDescription: String? {
        switch self {
        case .missingCredentials(let msg): "Missing credentials: \(msg)"
        case .authenticationFailed(let msg): "Authentication failed: \(msg)"
        case .networkFailure(let msg): "Network error: \(msg)"
        case .protocolError(let msg): "Protocol error: \(msg)"
        case .unsupportedCapability(let msg): "Unsupported capability: \(msg)"
        }
    }
}

/// Service Provider Interface implemented by every messaging/email module.
public protocol MessengerProvider: Sendable {
    var descriptor: ProviderDescriptor { get }

    func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult
    func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation]
    func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message]
    func sendMessage(
        account: Account,
        conversation: Conversation,
        body: String,
        replyTo: Message?,
        subject: String?,
        credentials: AccountCredentials
    ) async throws -> Message
    func initiateCall(
        account: Account,
        conversation: Conversation,
        mediaKind: CallMediaKind,
        credentials: AccountCredentials
    ) async throws -> CallSession
    func markConversationRead(
        account: Account,
        conversation: Conversation,
        messages: [Message],
        credentials: AccountCredentials
    ) async throws
    func sendAttachment(
        account: Account,
        conversation: Conversation,
        fileURL: URL,
        caption: String,
        replyTo: Message?,
        subject: String?,
        credentials: AccountCredentials
    ) async throws -> Message
    func deleteMessages(
        account: Account,
        conversation: Conversation,
        messages: [Message],
        credentials: AccountCredentials
    ) async throws
    /// Attempts a native server-side forward within the same account without re-uploading attachments.
    /// Returns `true` if handled server-side, or `false` to fall back to sending text/attachments.
    func forwardMessages(
        account: Account,
        from sourceConversation: Conversation,
        to destinationConversation: Conversation,
        messages: [Message],
        credentials: AccountCredentials
    ) async throws -> Bool
    func pinMessage(
        account: Account,
        conversation: Conversation,
        message: Message,
        pinned: Bool,
        credentials: AccountCredentials
    ) async throws
    func toggleReaction(
        account: Account,
        conversation: Conversation,
        message: Message,
        emoji: String,
        credentials: AccountCredentials
    ) async throws
    func editMessage(
        account: Account,
        conversation: Conversation,
        message: Message,
        newBody: String,
        credentials: AccountCredentials
    ) async throws
    /// Searches messages within a single conversation via the provider's remote API.
    /// Providers that do not support server-side search inherit the default implementation returning `[]`.
    func searchMessages(
        account: Account,
        conversation: Conversation,
        query: String,
        limit: Int,
        credentials: AccountCredentials
    ) async throws -> [Message]
    func disconnect(account: Account) async
}

public extension MessengerProvider {
    func markConversationRead(
        account: Account,
        conversation: Conversation,
        messages: [Message],
        credentials: AccountCredentials
    ) async throws {}

    func deleteMessages(
        account: Account,
        conversation: Conversation,
        messages: [Message],
        credentials: AccountCredentials
    ) async throws {
        guard account.isDemo else {
            throw ProviderError.unsupportedCapability("Deleting messages is not supported by \(descriptor.displayName).")
        }
    }

    func forwardMessages(
        account: Account,
        from sourceConversation: Conversation,
        to destinationConversation: Conversation,
        messages: [Message],
        credentials: AccountCredentials
    ) async throws -> Bool {
        false
    }

    func pinMessage(
        account: Account,
        conversation: Conversation,
        message: Message,
        pinned: Bool,
        credentials: AccountCredentials
    ) async throws {
        guard account.isDemo else {
            throw ProviderError.unsupportedCapability("Pinning messages is not supported by \(descriptor.displayName).")
        }
    }

    func toggleReaction(
        account: Account,
        conversation: Conversation,
        message: Message,
        emoji: String,
        credentials: AccountCredentials
    ) async throws {
        throw ProviderError.unsupportedCapability("Reactions are not supported by this provider.")
    }

    func editMessage(
        account: Account,
        conversation: Conversation,
        message: Message,
        newBody: String,
        credentials: AccountCredentials
    ) async throws {
        throw ProviderError.unsupportedCapability("Message editing is not supported by this provider.")
    }

    func searchMessages(
        account: Account,
        conversation: Conversation,
        query: String,
        limit: Int,
        credentials: AccountCredentials
    ) async throws -> [Message] {
        []
    }

    func sendAttachment(
        account: Account,
        conversation: Conversation,
        fileURL: URL,
        caption: String,
        replyTo: Message?,
        subject: String?,
        credentials: AccountCredentials
    ) async throws -> Message {
        guard account.isDemo else {
            throw ProviderError.protocolError("Sending attachments is not supported for \(descriptor.displayName) yet.")
        }
        let filename = fileURL.lastPathComponent.isEmpty ? "Attachment" : fileURL.lastPathComponent
        let ext = fileURL.pathExtension
        let mimeType = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        let byteSize = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
        let attachment = MessageAttachment(
            filename: filename,
            mimeType: mimeType,
            byteSize: byteSize,
            localPath: fileURL.path
        )
        return Message(
            conversationID: conversation.id,
            accountID: account.id,
            providerID: account.providerID,
            remoteID: UUID().uuidString,
            senderID: account.accountIdentifier,
            senderName: "You",
            senderAddress: conversation.senderAddress,
            body: caption,
            subject: subject,
            timestamp: Date(),
            isOutgoing: true,
            deliveryStatus: .sent,
            replyToMessageID: replyTo?.remoteID,
            replyToSenderName: replyTo?.senderName,
            replyToPreview: replyTo?.body,
            attachments: [attachment]
        )
    }
}

/// A direct protocol supplies authoritative message timestamps and preview fields.
/// Allows correcting estimates previously captured by a web transport.
public protocol AuthoritativeConversationPreviewProviding: MessengerProvider {}

/// A provider whose `syncConversations` returns authoritative `unreadCount` values,
/// allowing read state changed in another client to clear local unread counts.
public protocol AuthoritativeUnreadCountProviding: MessengerProvider {}
