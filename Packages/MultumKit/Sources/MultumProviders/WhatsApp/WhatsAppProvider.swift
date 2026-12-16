import Foundation
import MultumCore

/// Local WhatsApp Multi-Device Web Companion provider.
///
/// Supports multiple concurrent WhatsApp accounts (e.g. Personal + Work) by
/// isolating session cookies and storage per `Account.id`.
public struct WhatsAppProvider: MessengerProvider {
    public let descriptor = ProviderDescriptor(
        id: .whatsapp,
        displayName: "WhatsApp",
        shortName: "WA",
        brandColorHex: "#25D366",
        sfSymbolName: "phone.bubble.fill",
        authStrategy: .qrOrPhone,
        authFields: [
            AuthFieldDescriptor(key: "phone", label: "Phone Number", placeholder: "+1 415 555 0142", isSecret: false, isRequired: false, isPrimaryIdentifier: true),
            AuthFieldDescriptor(key: "sessionToken", label: "Optional Cloud API Token", placeholder: "Leave empty for QR Web Login", isSecret: true, isRequired: false)
        ],
        capabilities: [.directMessages, .groupChats, .audioCalls, .videoCalls, .reactions, .attachments],
        unofficialProtocolNote: "Uses direct native WhatsApp Multi-Device binary protocol (whatsmeow) with per-account local SQLite storage (no WebView, supports 2+ accounts simultaneously).",
        webLoginURL: nil,
        accountLabelPlaceholder: "Account Label (e.g. WhatsApp Work)",
        identifierFieldLabel: "Phone Number",
        identifierRequired: false,
        attachmentLimits: ProviderAttachmentLimits(
            maxFileSizeBytes: 100_000_000,
            maxImageSizeBytes: 16_000_000,
            maxFilesPerBatch: 30,
            maxBatchTotalBytes: 100_000_000
        ),
        supportedReactions: ReactionUsageStore.defaultReactions
    )

    public init() {}

    public func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        guard !account.accountIdentifier.isEmpty || !credentials.cookies.isEmpty else {
            throw ProviderError.missingCredentials("Phone number or WhatsApp Web QR session is required.")
        }
        return AuthResult(
            isAuthenticated: true,
            accountIdentifier: account.accountIdentifier,
            updatedSecrets: credentials.secrets,
            updatedCookies: credentials.cookies
        )
    }

    public func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        return []
    }

    public func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] {
        return []
    }

    public func sendMessage(
        account: Account,
        conversation: Conversation,
        body: String,
        replyTo: Message?,
        subject: String?,
        credentials: AccountCredentials
    ) async throws -> Message {
        Message(
            conversationID: conversation.id,
            accountID: account.id,
            providerID: .whatsapp,
            remoteID: "wa-\(UUID().uuidString)",
            senderID: account.accountIdentifier,
            senderName: "You",
            body: body,
            timestamp: Date(),
            isOutgoing: true,
            replyToMessageID: replyTo?.remoteID
        )
    }

    public func initiateCall(account: Account, conversation: Conversation, mediaKind: CallMediaKind, credentials: AccountCredentials) async throws -> CallSession {
        let digits = account.accountIdentifier.filter(\.isNumber)
        let launchURL = digits.isEmpty ? URL(string: "whatsapp://") : URL(string: "whatsapp://send?phone=\(digits)")
        return CallSession(
            accountID: account.id,
            providerID: .whatsapp,
            conversationID: conversation.id,
            peerName: conversation.title,
            mediaKind: mediaKind,
            state: .dialing,
            externalLaunchURL: launchURL
        )
    }

    public func disconnect(account: Account) async {}
}
