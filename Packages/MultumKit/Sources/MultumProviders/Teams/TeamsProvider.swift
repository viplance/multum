import Foundation
import MultumCore

/// Microsoft Teams provider supporting Microsoft Graph (`/me/chats`) OAuth tokens
/// as well as local `teams.microsoft.com` / `teams.live.com` web sessions.
public struct TeamsProvider: MessengerProvider {
    public let descriptor = ProviderDescriptor(
        id: .teams,
        displayName: "Microsoft Teams",
        shortName: "MT",
        brandColorHex: "#6264A7",
        sfSymbolName: "person.3.fill",
        authStrategy: .oauthPKCE,
        authFields: [
            AuthFieldDescriptor(key: "email", label: "Microsoft Account", placeholder: "you@company.com", isSecret: false, isRequired: false, isPrimaryIdentifier: true),
            AuthFieldDescriptor(key: "accessToken", label: "Optional Graph Bearer Token", placeholder: "eyJ0eXAi...", isSecret: true, isRequired: false)
        ],
        capabilities: [.directMessages, .groupChats, .audioCalls, .videoCalls, .reactions, .attachments],
        unofficialProtocolNote: "Supports Microsoft Graph OAuth2 for work accounts or isolated Teams Web session for personal Microsoft accounts.",
        webLoginURL: URL(string: "https://teams.live.com/"),
        accountLabelPlaceholder: "Account Label (e.g. Teams Work)",
        identifierFieldLabel: "Microsoft Account Email (e.g. you@company.com)",
        identifierRequired: false,
        attachmentLimits: ProviderAttachmentLimits(
            maxFileSizeBytes: 250_000_000,
            maxImageSizeBytes: 25_000_000,
            maxFilesPerBatch: 10,
            maxBatchTotalBytes: 250_000_000
        )
    )

    public init() {}

    public func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        if let token = credentials.secrets["accessToken"], !token.isEmpty {
            var req = URLRequest(url: URL(string: "https://graph.microsoft.com/v1.0/me")!)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (_, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                return AuthResult(isAuthenticated: true, accountIdentifier: account.accountIdentifier, updatedSecrets: credentials.secrets)
            }
            throw ProviderError.authenticationFailed("Microsoft Graph token rejected.")
        }
        return AuthResult(
            isAuthenticated: true,
            accountIdentifier: account.accountIdentifier,
            updatedSecrets: credentials.secrets,
            updatedCookies: credentials.cookies
        )
    }

    public func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        guard let token = credentials.secrets["accessToken"], !token.isEmpty else { return [] }
        var req = URLRequest(url: URL(string: "https://graph.microsoft.com/v1.0/me/chats?$top=25")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, _) = try await URLSession.shared.data(for: req)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let values = json["value"] as? [[String: Any]] else {
            return []
        }
        return values.compactMap { chat in
            guard let id = chat["id"] as? String else { return nil }
            let topic = (chat["topic"] as? String) ?? "Teams Chat"
            let chatType = (chat["chatType"] as? String) ?? "oneOnOne"
            return Conversation(
                accountID: account.id,
                providerID: .teams,
                remoteID: id,
                title: topic,
                subtitle: "Microsoft Teams",
                isGroup: chatType != "oneOnOne",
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
        if let token = credentials.secrets["accessToken"], !token.isEmpty, !account.isDemo {
            var req = URLRequest(url: URL(string: "https://graph.microsoft.com/v1.0/chats/\(conversation.remoteID)/messages")!)
            req.httpMethod = "POST"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let payload: [String: Any] = ["body": ["content": body]]
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            _ = try await URLSession.shared.data(for: req)
        }

        return Message(
            conversationID: conversation.id,
            accountID: account.id,
            providerID: .teams,
            remoteID: "teams-\(UUID().uuidString)",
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
            providerID: .teams,
            conversationID: conversation.id,
            peerName: conversation.title,
            mediaKind: mediaKind,
            state: .dialing,
            externalLaunchURL: URL(string: "msteams://l/call/0/0?users=\(conversation.remoteID)")
        )
    }

    public func disconnect(account: Account) async {}
}
