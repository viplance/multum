import Foundation
import MultumCore

/// Microsoft Teams provider supporting Microsoft Graph (`/me/chats`) OAuth tokens
/// as well as local `teams.cloud.microsoft` / `teams.microsoft.com` / `teams.live.com` web sessions.
public struct TeamsProvider: MessengerProvider, LiveMessageReceiving {
    public let descriptor = ProviderDescriptor(
        id: .teams,
        displayName: "Microsoft Teams",
        shortName: "MT",
        brandColorHex: "#5B5FC7",
        sfSymbolName: "t.square.fill",
        assetIconName: "TeamsIcon",
        authStrategy: .oauthPKCE,
        authFields: [
            AuthFieldDescriptor(key: "email", label: "Microsoft Account", placeholder: "you@company.com", isSecret: false, isRequired: false, isPrimaryIdentifier: true),
            AuthFieldDescriptor(key: "accessToken", label: "Optional Graph Bearer Token", placeholder: "eyJ0eXAi...", isSecret: true, isRequired: false)
        ],
        capabilities: [.directMessages, .groupChats, .audioCalls, .videoCalls, .reactions, .attachments],
        unofficialProtocolNote: "Uses direct Microsoft Teams chatsvc protocol (via skypetoken captured on sign-in) or optional Microsoft Graph OAuth2 Bearer token.",
        webLoginURL: URL(string: "https://teams.cloud.microsoft/"),
        accountLabelPlaceholder: "Account Label (e.g. Teams Work)",
        identifierFieldLabel: "Microsoft Account Email (e.g. you@company.com)",
        identifierRequired: false,
        attachmentLimits: ProviderAttachmentLimits(
            maxFileSizeBytes: 250_000_000,
            maxImageSizeBytes: 25_000_000,
            maxFilesPerBatch: 10,
            maxBatchTotalBytes: 250_000_000
        ),
        supportedReactions: ["👍", "❤️", "😂", "😮", "😢", "😡"]
    )

    public typealias CredentialResolver = @Sendable (Account, AccountCredentials, Bool) async throws -> AccountCredentials
    private let credentialResolver: CredentialResolver?

    public init(credentialResolver: CredentialResolver? = nil) {
        self.credentialResolver = credentialResolver
    }

    private func resolved(_ account: Account, _ credentials: AccountCredentials) async throws -> AccountCredentials {
        try await credentialResolver?(account, credentials, false) ?? credentials
    }

    func readWithRenewal<T: Sendable>(account: Account, credentials: AccountCredentials,
        operation: @Sendable (AccountCredentials) async throws -> T) async throws -> T {
        let current = try await resolved(account, credentials)
        do { return try await operation(current) }
        catch ProviderError.authenticationFailed(let reason) where reason.contains("HTTP 401") {
            guard let credentialResolver else { throw ProviderError.authenticationFailed(reason) }
            let renewed = try await credentialResolver(account, current, true)
            return try await operation(renewed)
        }
    }

    public func startReceivingMessages(account: Account, credentials: AccountCredentials, store: SQLiteStore,
                                       onMessagesSaved: @escaping @Sendable (UUID, [Message]) -> Void) async throws {
        guard TeamsChatServiceClient.hasNativeToken(credentials) else { return }
        let receiver = TeamsBackgroundSync(account: account, store: store, fetchHistory: { conversation in
            try await readWithRenewal(account: account, credentials: credentials) { current in
                try await TeamsChatServiceClient.syncMessages(account: account, conversation: conversation, credentials: current)
            }
        }, onSaved: onMessagesSaved)
        await receiver.run(fetchInbox: {
            try await readWithRenewal(account: account, credentials: credentials) { current in
                let snapshot = try await TeamsChatServiceClient.fetchInbox(account: account, credentials: current)
                return (snapshot, TeamsChatServiceClient.selfMRI(from: current))
            }
        }, fetchPresences: { peers in
            (try? await readWithRenewal(account: account, credentials: credentials) { current in
                await TeamsChatServiceClient.fetchPresences(mris: peers,
                    skypeToken: TeamsChatServiceClient.skypeToken(from: current) ?? "",
                    mtToken: TeamsChatServiceClient.mtToken(from: current),
                    graphToken: TeamsChatServiceClient.graphToken(from: current),
                    presenceToken: TeamsChatServiceClient.presenceToken(from: current),
                    cookieHeader: TeamsChatServiceClient.cookieHeader(from: current))
            }) ?? [:]
        }, credentials: { try await resolved(account, credentials) })
    }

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

    public func openDirectConversation(account: Account, participant: Message, credentials: AccountCredentials) async throws -> Conversation {
        if account.isDemo {
            return try directConversation(account: account, participant: participant, remoteID: "teams:dm:\(participant.senderID)")
        }
        return try await readWithRenewal(account: account, credentials: credentials) { current in
            if TeamsChatServiceClient.hasNativeToken(current) {
                return try await TeamsChatServiceClient.openDirectConversation(account: account, participant: participant, credentials: current)
            }
            guard let token = TeamsChatServiceClient.graphToken(from: current) else {
                throw ProviderError.missingCredentials("Sign in to Teams to open a personal chat.")
            }
            func graph(_ path: String, body: [String: Any]? = nil) async throws -> [String: Any] {
                var request = URLRequest(url: URL(string: "https://graph.microsoft.com/v1.0/" + path)!)
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                if let body {
                    request.httpMethod = "POST"
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.httpBody = try JSONSerialization.data(withJSONObject: body)
                }
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard (200..<300).contains(status) else { throw ProviderError.networkFailure("Teams personal chat HTTP \(status)") }
                return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            }
            guard let own = try await graph("me?$select=id")["id"] as? String else {
                throw ProviderError.protocolError("Teams returned no current user identity.")
            }
            let other = participant.senderID.replacingOccurrences(of: "8:orgid:", with: "")
            let members = [own, other].map { id in
                ["@odata.type": "#microsoft.graph.aadUserConversationMember", "roles": ["owner"],
                 "user@odata.bind": "https://graph.microsoft.com/v1.0/users('\(id)')"] as [String: Any]
            }
            let created = try await graph("chats", body: ["chatType": "oneOnOne", "members": members])
            guard let id = created["id"] as? String, !id.isEmpty else {
                throw ProviderError.protocolError("Teams did not return the personal chat identifier.")
            }
            return try directConversation(account: account, participant: participant, remoteID: id)
        }
    }

    public func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        if TeamsChatServiceClient.hasNativeToken(credentials) {
            return try await readWithRenewal(account: account, credentials: credentials) { current in
                try await TeamsChatServiceClient.syncConversations(account: account, credentials: current)
            }
        }
        guard let token = credentials.secrets["accessToken"], !token.isEmpty else { return [] }
        var req = URLRequest(url: URL(string: "https://graph.microsoft.com/v1.0/me/chats?$top=25&$expand=members")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, _) = try await URLSession.shared.data(for: req)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let values = json["value"] as? [[String: Any]] else {
            return []
        }
        return values.compactMap { chat in
            guard let id = chat["id"] as? String else { return nil }
            let topic = (chat["topic"] as? String) ?? ""
            let ownID = TeamsChatServiceClient.selfMRI(from: credentials)?.components(separatedBy: ":").last
            let members = ((chat["members"] as? [[String: Any]]) ?? []).filter { member in
                if let ownID, member["userId"] as? String == ownID { return false }
                if let email = member["email"] as? String,
                   email.caseInsensitiveCompare(account.accountIdentifier) == .orderedSame { return false }
                return true
            }
            let chatType = (chat["chatType"] as? String) ?? "oneOnOne"
            return Conversation(
                accountID: account.id,
                providerID: .teams,
                remoteID: id,
                title: TeamsChatServiceClient.conversationTitle(
                    topic: topic, remoteID: id, isGroup: chatType != "oneOnOne",
                    members: members, selfMRI: TeamsChatServiceClient.selfMRI(from: credentials)
                ),
                subtitle: "Microsoft Teams",
                isGroup: chatType != "oneOnOne",
                lastMessageAt: Date(),
                lastMessagePreview: "",
                participantCount: (chat["members"] as? [[String: Any]]).flatMap { $0.isEmpty ? nil : $0.count }
            )
        }
    }

    public func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] {
        if TeamsChatServiceClient.hasNativeToken(credentials) {
            return try await readWithRenewal(account: account, credentials: credentials) { current in
                try await TeamsChatServiceClient.syncMessages(account: account, conversation: conversation, credentials: current)
            }
        }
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
        let credentials = try await resolved(account, credentials)
        if TeamsChatServiceClient.hasNativeToken(credentials), !account.isDemo {
            return try await TeamsChatServiceClient.sendMessage(
                account: account,
                conversation: conversation,
                body: body,
                replyTo: replyTo,
                credentials: credentials
            )
        }
        var remoteID = "teams-demo-\(UUID().uuidString)"
        if !account.isDemo {
            guard let token = credentials.secrets["accessToken"], !token.isEmpty else {
                throw ProviderError.missingCredentials("Microsoft Teams session is missing. Reconnect the account in Settings.")
            }
            var req = URLRequest(url: URL(string: "https://graph.microsoft.com/v1.0/chats/\(conversation.remoteID)/messages")!)
            req.httpMethod = "POST"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["body": ["content": body]])
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
                throw ProviderError.networkFailure("Microsoft Teams rejected the message.")
            }
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            remoteID = try TeamsChatServiceClient.sentMessageID(json, arrivalMillis: nil)
        }

        return Message(
            conversationID: conversation.id,
            accountID: account.id,
            providerID: .teams,
            remoteID: remoteID,
            senderID: account.accountIdentifier,
            senderName: "You",
            body: body,
            timestamp: Date(),
            isOutgoing: true,
            replyToMessageID: replyTo?.remoteID
        )
    }

    public func sendAttachment(
        account: Account,
        conversation: Conversation,
        fileURL: URL,
        caption: String,
        replyTo: Message?,
        subject: String?,
        credentials: AccountCredentials
    ) async throws -> Message {
        if account.isDemo {
            let filename = fileURL.lastPathComponent.isEmpty ? "Attachment" : fileURL.lastPathComponent
            let attachment = MessageAttachment(
                filename: filename,
                mimeType: "application/octet-stream",
                byteSize: 0,
                localPath: fileURL.path
            )
            return Message(
                conversationID: conversation.id,
                accountID: account.id,
                providerID: .teams,
                remoteID: "teams-demo-\(UUID().uuidString)",
                senderID: account.accountIdentifier,
                senderName: "You",
                body: caption,
                timestamp: Date(),
                isOutgoing: true,
                replyToMessageID: replyTo?.remoteID,
                attachments: [attachment]
            )
        }
        throw ProviderError.protocolError("Sending attachments in Microsoft Teams is not supported yet.")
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

    public func toggleReaction(
        account: Account,
        conversation: Conversation,
        message: Message,
        emoji: String,
        credentials: AccountCredentials
    ) async throws {
        let credentials = try await resolved(account, credentials)
        guard !account.isDemo else { return }
        guard TeamsChatServiceClient.hasNativeToken(credentials) else {
            throw ProviderError.missingCredentials("Microsoft Teams session token is missing. Reconnect the account in Settings.")
        }
        try await TeamsChatServiceClient.toggleReaction(
            emoji: emoji,
            on: message,
            in: conversation,
            credentials: credentials
        )
    }

    public func deleteMessages(
        account: Account,
        conversation: Conversation,
        messages: [Message],
        credentials: AccountCredentials
    ) async throws {
        let credentials = try await resolved(account, credentials)
        guard !account.isDemo, TeamsChatServiceClient.hasNativeToken(credentials) else { return }
        for message in messages {
            try await TeamsChatServiceClient.deleteMessage(
                message,
                in: conversation,
                credentials: credentials
            )
        }
    }

    public func editMessage(
        account: Account,
        conversation: Conversation,
        message: Message,
        newBody: String,
        credentials: AccountCredentials
    ) async throws {
        let credentials = try await resolved(account, credentials)
        guard !account.isDemo, TeamsChatServiceClient.hasNativeToken(credentials) else { return }
        try await TeamsChatServiceClient.editMessage(
            message,
            in: conversation,
            newBody: newBody,
            credentials: credentials
        )
    }

    public func markConversationRead(
        account: Account,
        conversation: Conversation,
        messages: [Message],
        credentials: AccountCredentials
    ) async throws {
        let credentials = try await resolved(account, credentials)
        guard !account.isDemo, TeamsChatServiceClient.hasNativeToken(credentials) else { return }
        try await TeamsChatServiceClient.markConversationRead(
            account: account,
            conversation: conversation,
            messages: messages,
            credentials: credentials
        )
    }

    public func pinMessage(
        account: Account,
        conversation: Conversation,
        message: Message,
        pinned: Bool,
        credentials: AccountCredentials
    ) async throws {
        let credentials = try await resolved(account, credentials)
        guard !account.isDemo, TeamsChatServiceClient.hasNativeToken(credentials) else { return }
        try await TeamsChatServiceClient.pinMessage(
            message,
            pinned: pinned,
            in: conversation,
            credentials: credentials
        )
    }

    public func disconnect(account: Account) async {}
}
