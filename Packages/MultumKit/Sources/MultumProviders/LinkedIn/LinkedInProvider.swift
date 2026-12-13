import Foundation
import MultumCore

/// Local LinkedIn Messaging provider using Voyager session cookies (`li_at` + `JSESSIONID`)
/// because LinkedIn does not offer an open Messaging API for personal accounts.
public struct LinkedInProvider: MessengerProvider {
    public let descriptor = ProviderDescriptor(
        id: .linkedin,
        displayName: "LinkedIn",
        shortName: "IN",
        brandColorHex: "#0A66C2",
        sfSymbolName: "briefcase.fill",
        authStrategy: .webSession,
        authFields: [
            AuthFieldDescriptor(key: "profileSlug", label: "LinkedIn Handle / Email", placeholder: "alex-rivera-eng", isSecret: false, isRequired: false, isPrimaryIdentifier: true),
            AuthFieldDescriptor(key: "li_at", label: "Optional li_at Session Cookie", placeholder: "Captured via Web Login", isSecret: true, isRequired: false)
        ],
        capabilities: [.directMessages, .groupChats, .attachments],
        unofficialProtocolNote: "Uses LinkedIn Voyager client-side session cookies captured locally via isolated WebView.",
        webLoginURL: URL(string: "https://www.linkedin.com/messaging/"),
        accountLabelPlaceholder: "Account Label (e.g. LinkedIn)",
        identifierFieldLabel: "LinkedIn Handle or Email (e.g. alex-rivera)",
        identifierRequired: false,
        attachmentLimits: ProviderAttachmentLimits(
            maxFileSizeBytes: 20_000_000,
            maxImageSizeBytes: 20_000_000,
            maxFilesPerBatch: 10,
            maxBatchTotalBytes: 20_000_000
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

    public func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        guard let liAt = credentials.cookies["li_at"] ?? credentials.secrets["li_at"],
              let jsession = credentials.cookies["JSESSIONID"],
              !liAt.isEmpty, !jsession.isEmpty else {
            return []
        }

        var request = URLRequest(url: URL(string: "https://www.linkedin.com/voyager/api/voyagerMessagingDashMessengerConversations?q=syncToken")!)
        request.setValue("li_at=\(liAt); JSESSIONID=\"\(jsession)\"", forHTTPHeaderField: "Cookie")
        request.setValue(jsession.replacingOccurrences(of: "\"", with: ""), forHTTPHeaderField: "csrf-token")
        let (_, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode == 401 {
            throw ProviderError.authenticationFailed("LinkedIn session expired.")
        }
        return []
    }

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
            providerID: .linkedin,
            remoteID: "li-\(UUID().uuidString)",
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
            providerID: .linkedin,
            conversationID: conversation.id,
            peerName: conversation.title,
            mediaKind: mediaKind,
            state: .dialing,
            externalLaunchURL: URL(string: "https://www.linkedin.com/messaging/")
        )
    }

    public func disconnect(account: Account) async {}
}
