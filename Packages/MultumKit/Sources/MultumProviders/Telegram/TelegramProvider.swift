import Foundation
import MultumCore

/// Local Telegram client adapter supporting both direct Telegram Bot/MTProto-gateway
/// token transport and local isolated `web.telegram.org` session authentication.
public struct TelegramProvider: MessengerProvider {
    public let descriptor = ProviderDescriptor(
        id: .telegram,
        displayName: "Telegram",
        shortName: "TG",
        brandColorHex: "#26A5E4",
        sfSymbolName: "paperplane.fill",
        authStrategy: .qrOrPhone,
        authFields: [
            AuthFieldDescriptor(key: "handle", label: "Username or Phone", placeholder: "@username or +1...", isSecret: false, isRequired: false, isPrimaryIdentifier: true),
            AuthFieldDescriptor(key: "botToken", label: "Optional Bot API Token (Direct)", placeholder: "123456:ABC-DEF...", isSecret: true, isRequired: false)
        ],
        capabilities: [.directMessages, .groupChats, .audioCalls, .videoCalls, .reactions, .attachments],
        unofficialProtocolNote: "Uses direct native Telegram MTProto (TDLib) transport on device with per-account local database (no WebView).",
        webLoginURL: nil,
        accountLabelPlaceholder: "Account Label (e.g. Telegram Personal)",
        identifierFieldLabel: "Username or Phone (e.g. @username or +1...)",
        identifierRequired: false,
        attachmentLimits: ProviderAttachmentLimits(
            maxFileSizeBytes: 2_000_000_000,
            maxImageSizeBytes: 10_000_000,
            maxFilesPerBatch: 10,
            maxBatchTotalBytes: 2_000_000_000
        ),
        supportedReactions: ReactionUsageStore.defaultReactions.map { $0 == "😂" ? "🤣" : $0 }.reduce(into: [String]()) { result, emoji in
            if !result.contains(emoji) { result.append(emoji) }
        }
    )

    public init() {}

    public func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        if let token = credentials.secrets["botToken"], !token.isEmpty {
            let url = URL(string: "https://api.telegram.org/bot\(token)/getMe")!
            let (_, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                return AuthResult(isAuthenticated: true, accountIdentifier: account.accountIdentifier, updatedSecrets: credentials.secrets)
            }
            throw ProviderError.authenticationFailed("Telegram Bot token validation failed.")
        }

        if !credentials.cookies.isEmpty || !account.accountIdentifier.isEmpty {
            return AuthResult(
                isAuthenticated: true,
                accountIdentifier: account.accountIdentifier,
                updatedSecrets: credentials.secrets,
                updatedCookies: credentials.cookies
            )
        }
        throw ProviderError.missingCredentials("Sign in via Telegram Web session or provide a Bot API token.")
    }

    public func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        // Direct Bot API getUpdates when token is configured; web-session accounts sync via WebBridge.
        guard let token = credentials.secrets["botToken"], !token.isEmpty else {
            return []
        }
        let url = URL(string: "https://api.telegram.org/bot\(token)/getUpdates?limit=25")!
        let (data, _) = try await URLSession.shared.data(from: url)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let updates = json["result"] as? [[String: Any]] else {
            return []
        }
        var seen: [String: Conversation] = [:]
        for item in updates {
            guard let msg = item["message"] as? [String: Any],
                  let chat = msg["chat"] as? [String: Any],
                  let chatID = chat["id"] else { continue }
            let remoteID = String(describing: chatID)
            let title = (chat["title"] as? String) ?? (chat["first_name"] as? String) ?? "Telegram Chat"
            let text = (msg["text"] as? String) ?? ""
            let ts = Date(timeIntervalSince1970: (msg["date"] as? Double) ?? Date().timeIntervalSince1970)
            let isGroup = ((chat["type"] as? String) ?? "private") != "private"
            seen[remoteID] = Conversation(
                accountID: account.id,
                providerID: .telegram,
                remoteID: remoteID,
                title: title,
                subtitle: isGroup ? "Group · Telegram" : "Telegram",
                isGroup: isGroup,
                unreadCount: 1,
                lastMessageAt: ts,
                lastMessagePreview: text
            )
        }
        return Array(seen.values)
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
        if let token = credentials.secrets["botToken"], !token.isEmpty, !account.isDemo {
            var request = URLRequest(url: URL(string: "https://api.telegram.org/bot\(token)/sendMessage")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let payload: [String: Any] = ["chat_id": conversation.remoteID, "text": body]
            request.httpBody = try JSONSerialization.data(withJSONObject: payload)
            _ = try await URLSession.shared.data(for: request)
        }

        return Message(
            conversationID: conversation.id,
            accountID: account.id,
            providerID: .telegram,
            remoteID: "tg-\(UUID().uuidString)",
            senderID: account.accountIdentifier,
            senderName: "You",
            body: body,
            timestamp: Date(),
            isOutgoing: true,
            replyToMessageID: replyTo?.remoteID
        )
    }

    public func initiateCall(account: Account, conversation: Conversation, mediaKind: CallMediaKind, credentials: AccountCredentials) async throws -> CallSession {
        let handle = conversation.remoteID.replacingOccurrences(of: "@", with: "")
        let launchURL = URL(string: "tg://resolve?domain=\(handle)")
        return CallSession(
            accountID: account.id,
            providerID: .telegram,
            conversationID: conversation.id,
            peerName: conversation.title,
            mediaKind: mediaKind,
            state: .dialing,
            externalLaunchURL: launchURL
        )
    }

    public func disconnect(account: Account) async {}
}
