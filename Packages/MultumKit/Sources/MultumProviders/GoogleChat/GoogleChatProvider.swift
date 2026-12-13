import Foundation
import MultumCore

/// Google Chat provider supporting Workspace OAuth2 REST API (`chat.googleapis.com`)
/// and local `chat.google.com` isolated web sessions for personal Gmail accounts.
public struct GoogleChatProvider: MessengerProvider {
    public let descriptor = ProviderDescriptor(
        id: .googleChat,
        displayName: "Google Chat",
        shortName: "GC",
        brandColorHex: "#00AC47",
        sfSymbolName: "ellipsis.message.fill",
        authStrategy: .webSession,
        authFields: [
            AuthFieldDescriptor(key: "email", label: "Google / Gmail Address", placeholder: "you@gmail.com", isSecret: false, isRequired: false, isPrimaryIdentifier: true),
            AuthFieldDescriptor(key: "accessToken", label: "Optional Workspace OAuth Token", placeholder: "ya29...", isSecret: true, isRequired: false)
        ],
        capabilities: [.directMessages, .groupChats, .audioCalls, .videoCalls, .reactions, .attachments],
        unofficialProtocolNote: "Uses Google Chat REST API for Workspace or an isolated local chat.google.com web session for personal Gmail accounts.",
        webLoginURL: URL(string: "https://chat.google.com/"),
        accountLabelPlaceholder: "Account Label (e.g. Google Chat Personal)",
        identifierFieldLabel: "Google / Gmail Address (e.g. you@gmail.com)",
        identifierRequired: false,
        attachmentLimits: ProviderAttachmentLimits(
            maxFileSizeBytes: 200_000_000,
            maxImageSizeBytes: 20_000_000,
            maxFilesPerBatch: 10,
            maxBatchTotalBytes: 200_000_000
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
        guard let token = credentials.secrets["accessToken"], !token.isEmpty else { return [] }
        var req = URLRequest(url: URL(string: "https://chat.googleapis.com/v1/spaces?pageSize=25")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, _) = try await URLSession.shared.data(for: req)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let spaces = json["spaces"] as? [[String: Any]] else {
            return []
        }
        return spaces.compactMap { sp in
            guard let name = sp["name"] as? String else { return nil }
            let displayName = (sp["displayName"] as? String) ?? "Google Chat Space"
            let spaceType = (sp["spaceType"] as? String) ?? "SPACE"
            return Conversation(
                accountID: account.id,
                providerID: .googleChat,
                remoteID: name,
                title: displayName,
                subtitle: "Google Chat",
                isGroup: spaceType != "DIRECT_MESSAGE",
                lastMessageAt: Date(),
                lastMessagePreview: ""
            )
        }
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
            providerID: .googleChat,
            remoteID: "gc-\(UUID().uuidString)",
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
            providerID: .googleChat,
            conversationID: conversation.id,
            peerName: conversation.title,
            mediaKind: mediaKind,
            state: .dialing,
            externalLaunchURL: URL(string: "https://meet.google.com/new")
        )
    }

    public func disconnect(account: Account) async {}
}
