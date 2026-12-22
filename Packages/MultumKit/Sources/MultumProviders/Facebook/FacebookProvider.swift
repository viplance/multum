import Foundation
import MultumCore

/// Direct local Messenger client; the isolated Facebook web session is used for sign-in and encrypted-history recovery.
public struct FacebookProvider: LocalClientProvider, NativeAttachmentDownloading, WebAccountRecoveryProviding, LiveMessageReceiving {
    public let descriptor = ProviderDescriptor(
        id: .facebook,
        displayName: "Facebook Messenger",
        shortName: "FB",
        brandColorHex: "#0866FF",
        sfSymbolName: "bubble.left.and.bubble.right.fill",
        assetIconName: "MessengerIcon",
        authStrategy: .webSession,
        authFields: [
            AuthFieldDescriptor(key: "username", label: "Facebook Profile / Email", placeholder: "alex.rivera", isSecret: false, isRequired: false, isPrimaryIdentifier: true)
        ],
        capabilities: [.directMessages, .groupChats, .audioCalls, .videoCalls, .attachments],
        unofficialProtocolNote: "Uses the unofficial Messenger client protocol locally. Web sign-in supplies the session; encrypted history keys stay in Keychain.",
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

    public func openDirectConversation(account: Account, participant: Message, credentials: AccountCredentials) async throws -> Conversation {
        let id = account.isDemo ? "fb:\(participant.senderID)" : try await FacebookNativeService.shared.openDirectConversation(
            account: account, participantID: participant.senderID, credentials: credentials
        )
        return try directConversation(account: account, participant: participant, remoteID: id)
    }

    public func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        AuthResult(
            isAuthenticated: true,
            accountIdentifier: account.accountIdentifier,
            updatedSecrets: credentials.secrets,
            updatedCookies: credentials.cookies
        )
    }

    public func startReceivingMessages(account: Account, credentials: AccountCredentials, store: SQLiteStore,
                                       onMessagesSaved: @escaping @Sendable (UUID, [Message]) -> Void) async throws {
        try await FacebookNativeService.shared.startReceiving(account: account, credentials: credentials,
                                                               store: store, onMessagesSaved: onMessagesSaved)
    }

    public func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        try await FacebookNativeService.shared.conversations(account: account, credentials: credentials)
    }
    public func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] {
        try await FacebookNativeService.shared.messages(account: account, conversation: conversation, credentials: credentials)
    }

    public func sendMessage(
        account: Account,
        conversation: Conversation,
        body: String,
        replyTo: Message?,
        subject: String?,
        credentials: AccountCredentials
    ) async throws -> Message {
        try await FacebookNativeService.shared.send(account: account, conversation: conversation, body: body, replyTo: replyTo, credentials: credentials)
    }

    public func sendAttachment(
        account: Account, conversation: Conversation, fileURL: URL, caption: String,
        replyTo: Message?, subject: String?, credentials: AccountCredentials
    ) async throws -> Message {
        throw ProviderError.unsupportedCapability("Sending attachments through the native Messenger client is not implemented yet.")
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

    public func downloadAttachment(account: Account, attachment: MessageAttachment, credentials: AccountCredentials) async throws -> String {
        try await FacebookNativeService.shared.download(account: account, attachment: attachment, credentials: credentials)
    }

    @MainActor
    public func makeWebRecovery(account: Account, conversation: Conversation?) -> any WebAccountRecoverySession {
        FacebookWebRecoverySession(account: account, conversation: conversation)
    }

    public func disconnect(account: Account) async {
        await FacebookNativeService.shared.disconnect(accountID: account.id)
    }
}
