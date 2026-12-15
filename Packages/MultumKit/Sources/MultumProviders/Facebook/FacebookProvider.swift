import Foundation
import MultumCore

/// Local Facebook Messenger provider using isolated client-side web session
/// cookies (`www.messenger.com`) for non-commercial personal accounts.
public struct FacebookProvider: MessengerProvider {
    public let descriptor = ProviderDescriptor(
        id: .facebook,
        displayName: "Facebook Messenger",
        shortName: "FB",
        brandColorHex: "#0084FF",
        sfSymbolName: "bubble.left.and.bubble.right.fill",
        authStrategy: .webSession,
        authFields: [
            AuthFieldDescriptor(key: "username", label: "Facebook Profile / Email", placeholder: "alex.rivera", isSecret: false, isRequired: false, isPrimaryIdentifier: true)
        ],
        capabilities: [.directMessages, .groupChats, .audioCalls, .videoCalls, .reactions, .attachments],
        unofficialProtocolNote: "Uses an isolated local Messenger web session (no Meta Business app review required for personal accounts).",
        webLoginURL: URL(string: "https://www.facebook.com/messages/"),
        accountLabelPlaceholder: "Account Label (e.g. Facebook Personal)",
        identifierFieldLabel: "Facebook Profile or Email (e.g. alex.rivera)",
        identifierRequired: false,
        attachmentLimits: ProviderAttachmentLimits(
            maxFileSizeBytes: 25_000_000,
            maxImageSizeBytes: 25_000_000,
            maxFilesPerBatch: 10,
            maxBatchTotalBytes: 25_000_000
        )
    )

    public init() {}

    public func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        AuthResult(
            isAuthenticated: true,
            accountIdentifier: account.accountIdentifier,
            updatedSecrets: credentials.secrets,
            updatedCookies: credentials.cookies
        )
    }

    public func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] { [] }
    public func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] { [] }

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
            providerID: .facebook,
            remoteID: "fb-\(UUID().uuidString)",
            senderID: account.accountIdentifier,
            senderName: "You",
            body: body,
            timestamp: Date(),
            isOutgoing: true,
            replyToMessageID: replyTo?.remoteID
        )
    }

    public func initiateCall(account: Account, conversation: Conversation, mediaKind: CallMediaKind, credentials: AccountCredentials) async throws -> CallSession {
        CallSession(
            accountID: account.id,
            providerID: .facebook,
            conversationID: conversation.id,
            peerName: conversation.title,
            mediaKind: mediaKind,
            state: .dialing,
            externalLaunchURL: URL(string: "https://www.facebook.com/messages/")
        )
    }

    public func disconnect(account: Account) async {}
}
