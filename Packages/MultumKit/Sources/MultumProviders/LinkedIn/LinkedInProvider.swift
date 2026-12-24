import Foundation
import MultumCore

/// Local LinkedIn Messaging provider using Voyager session cookies (`li_at` + `JSESSIONID`)
/// with linkedingo embedded locally; the WebView is used for interactive sign-in.
public struct LinkedInProvider: LocalClientProvider, NativeAttachmentDownloading, OlderMessagesLoading, AccountHistoryRefreshPreparing, MessageReceiptRefreshing {
    public let descriptor = ProviderDescriptor(
        id: .linkedin,
        displayName: "LinkedIn",
        shortName: "IN",
        brandColorHex: "#0A66C2",
        sfSymbolName: "briefcase.fill",
        assetIconName: "LinkedInIcon",
        authStrategy: .webSession,
        authFields: [
            AuthFieldDescriptor(key: "profileSlug", label: "LinkedIn Handle / Email", placeholder: "alex-rivera-eng", isSecret: false, isRequired: false, isPrimaryIdentifier: true),
            AuthFieldDescriptor(key: "li_at", label: "Optional li_at Session Cookie", placeholder: "Captured via Web Login", isSecret: true, isRequired: false)
        ],
        capabilities: [.directMessages, .groupChats, .attachments, .reactions],
        unofficialProtocolNote: "Uses the unofficial Voyager API locally through linkedingo. Web sign-in supplies per-account session cookies stored in Keychain.",
        webLoginURL: URL(string: "https://www.linkedin.com/messaging/"),
        accountLabelPlaceholder: "Account Label (e.g. LinkedIn)",
        identifierFieldLabel: "LinkedIn Handle or Email (e.g. alex-rivera)",
        identifierRequired: false,
        attachmentLimits: ProviderAttachmentLimits(
            maxFileSizeBytes: 20_000_000,
            maxImageSizeBytes: 20_000_000,
            maxFilesPerBatch: 10,
            maxBatchTotalBytes: 20_000_000
        ),
        supportedReactions: ["👍", "❤️", "👏", "😂", "😮", "😢", "🙏", "🎉", "🔥", "💯"]
    )

    public init() {}

    public func openDirectConversation(account: Account, participant: Message, credentials: AccountCredentials) async throws -> Conversation {
        let pendingID = "li-dm:\(participant.senderID)"
        if account.isDemo { return try directConversation(account: account, participant: participant, remoteID: pendingID) }
        let id = try await LinkedInNativeService.shared.openDirectConversation(account: account, participantID: participant.senderID, credentials: credentials)
        return try directConversation(account: account, participant: participant, remoteID: id)
    }

    public func canonicalDirectConversationRemoteID(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> String? {
        guard conversation.remoteID.hasPrefix("li-dm:") else { return nil }
        let id = try await LinkedInNativeService.shared.openDirectConversation(account: account,
            participantID: String(conversation.remoteID.dropFirst(6)), credentials: credentials)
        return id.hasPrefix("li-dm:") ? nil : id
    }

    public func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        AuthResult(
            isAuthenticated: true,
            accountIdentifier: account.accountIdentifier,
            updatedSecrets: credentials.secrets,
            updatedCookies: credentials.cookies
        )
    }

    public func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        try await LinkedInNativeService.shared.conversations(account: account, credentials: credentials)
    }

    public func prepareForHistoryRefresh(account: Account) async {
        await LinkedInNativeService.shared.prepareForHistoryRefresh(accountID: account.id)
    }

    public func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] {
        try await LinkedInNativeService.shared.messages(account: account, conversation: conversation, credentials: credentials)
    }

    public func loadOlderMessages(account: Account, conversation: Conversation, before oldestMessage: Message?, credentials: AccountCredentials) async throws -> [Message] {
        try await LinkedInNativeService.shared.olderMessages(account: account, conversation: conversation, before: oldestMessage, credentials: credentials)
    }

    public func refreshMessageReceipts(account: Account, conversation: Conversation, messages: [Message], credentials: AccountCredentials) async throws -> [Message] {
        try await LinkedInNativeService.shared.refreshReadReceipts(account: account, conversation: conversation,
                                                                   messages: messages, credentials: credentials)
    }

    public func sendMessage(account: Account, conversation: Conversation, body: String, replyTo: Message?, subject: String?, credentials: AccountCredentials) async throws -> Message {
        try await LinkedInNativeService.shared.send(account: account, conversation: conversation, body: body, replyTo: replyTo, credentials: credentials)
    }

    public func sendAttachment(account: Account, conversation: Conversation, fileURL: URL, caption: String, replyTo: Message?, subject: String?, credentials: AccountCredentials) async throws -> Message {
        try await LinkedInNativeService.shared.sendAttachment(account: account, conversation: conversation, fileURL: fileURL, caption: caption, replyTo: replyTo, credentials: credentials)
    }

    public func downloadAttachment(account: Account, attachment: MessageAttachment, credentials: AccountCredentials) async throws -> String {
        try await LinkedInNativeService.shared.download(account: account, attachment: attachment, credentials: credentials)
    }

    public func toggleReaction(account: Account, conversation: Conversation, message: Message, emoji: String, credentials: AccountCredentials) async throws {
        try await LinkedInNativeService.shared.react(account: account, message: message, emoji: emoji, credentials: credentials)
    }

    public func deleteMessages(account: Account, conversation: Conversation, messages: [Message], credentials: AccountCredentials) async throws {
        for message in messages {
            try await deleteMessage(account: account, conversation: conversation, message: message, credentials: credentials)
        }
    }

    public func deleteMessage(account: Account, conversation: Conversation, message: Message, credentials: AccountCredentials) async throws {
        guard message.isOutgoing else { throw ProviderError.unsupportedCapability("Only your own LinkedIn messages can be deleted.") }
        guard message.accountID == account.id,
              !message.remoteID.hasPrefix("local-") else {
            throw ProviderError.protocolError("LinkedIn message does not belong to this account or has not been sent yet.")
        }
        try await LinkedInNativeService.shared.delete(account: account, message: message, credentials: credentials)
    }

    public func editMessage(account: Account, conversation: Conversation, message: Message, newBody: String, credentials: AccountCredentials) async throws {
        guard message.isOutgoing else { throw ProviderError.unsupportedCapability("Only your own LinkedIn messages can be edited.") }
        guard message.accountID == account.id,
              !message.remoteID.hasPrefix("local-") else {
            throw ProviderError.protocolError("LinkedIn message does not belong to this account or has not been sent yet.")
        }
        let body = newBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { throw ProviderError.protocolError("Edited message cannot be empty.") }
        try await LinkedInNativeService.shared.edit(account: account, message: message, body: body, credentials: credentials)
    }

    public func markConversationRead(account: Account, conversation: Conversation, messages: [Message], credentials: AccountCredentials) async throws {
        try await LinkedInNativeService.shared.markRead(account: account, conversation: conversation, credentials: credentials)
    }

    public func initiateCall(account: Account, conversation: Conversation, mediaKind: CallMediaKind, credentials: AccountCredentials) async throws -> CallSession {
        CallSession(
            accountID: account.id,
            providerID: .linkedin,
            conversationID: conversation.id,
            peerName: conversation.title,
            mediaKind: mediaKind,
            state: .dialing,
            externalLaunchURL: URL(string: "https://www.linkedin.com/messaging/")
        )
    }

    public func disconnect(account: Account) async { await LinkedInNativeService.shared.disconnect(accountID: account.id) }
}
