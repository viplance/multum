import Foundation
import UniformTypeIdentifiers
import MultumCore

/// Google Chat provider supporting Workspace OAuth2 REST API (`chat.googleapis.com`)
/// and local `chat.google.com` isolated web sessions for personal Gmail accounts.
public struct GoogleChatProvider: LocalClientProvider, MessageReceiptRefreshing, AuthoritativeConversationPreviewProviding {
    public let descriptor = ProviderDescriptor(
        id: .googleChat,
        displayName: "Google Chat",
        shortName: "GC",
        brandColorHex: "#00832D",
        sfSymbolName: "bubble.left.and.bubble.right.fill",
        assetIconName: "GoogleChatIcon",
        authStrategy: .webSession,
        authFields: [
            AuthFieldDescriptor(key: "email", label: "Google / Gmail Address", placeholder: "you@gmail.com", isSecret: false, isRequired: false, isPrimaryIdentifier: true),
            AuthFieldDescriptor(key: "accessToken", label: "Workspace OAuth Token (REST API)", placeholder: "ya29... (Workspace only, leave empty for Gmail)", isSecret: true, isRequired: false),
            AuthFieldDescriptor(key: "refreshToken", label: "OAuth Refresh Token (optional)", placeholder: "For automatic API token renewal", isSecret: true, isRequired: false),
            AuthFieldDescriptor(key: "clientID", label: "OAuth Client ID (optional)", placeholder: "Client that issued the refresh token", isSecret: true, isRequired: false),
            AuthFieldDescriptor(key: "clientSecret", label: "OAuth Client Secret (if required)", placeholder: "OAuth client secret", isSecret: true, isRequired: false)
        ],
        capabilities: [.directMessages, .groupChats, .audioCalls, .videoCalls, .reactions],
        unofficialProtocolNote: "Uses Google Chat Dynamite protocol directly from Google sign-in cookies (Personal Gmail & Workspace), or optional Workspace REST API accessToken.",
        webLoginURL: URL(string: "https://chat.google.com/"),
        accountLabelPlaceholder: "Account Label (e.g. Google Chat Personal)",
        identifierFieldLabel: "Google / Gmail Address (e.g. you@gmail.com)",
        identifierRequired: false,
        attachmentLimits: ProviderAttachmentLimits(
            maxFileSizeBytes: 200_000_000,
            maxImageSizeBytes: 20_000_000,
            maxFilesPerBatch: 10,
            maxBatchTotalBytes: 200_000_000
        ),
        supportedReactions: [
            "👍", "❤️", "😂", "😮", "😢", "🙏",
            "🔥", "🎉", "👏", "💯", "👎", "😍",
            "🥳", "🤔", "🤯", "😡", "👌", "👀",
            "🤝", "🚀", "🙌", "😊", "🤩", "😎"
        ]
    )

    private let oauth: OAuthSession
    private let keychain: KeychainStore?

    public init(keychain: KeychainStore? = nil) {
        self.keychain = keychain
        oauth = OAuthSession(configuration: .google, keychain: keychain)
    }

    public func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        let cookies: [String: String]
        if Self.trimmedToken(from: credentials) == nil {
            cookies = try await GoogleChatNativeAPI.shared.validateSignIn(account: account, cookies: credentials.cookies)
        } else { cookies = credentials.cookies }
        return AuthResult(
            isAuthenticated: true,
            accountIdentifier: account.accountIdentifier,
            updatedSecrets: credentials.secrets,
            updatedCookies: cookies
        )
    }

    public func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        guard Self.trimmedToken(from: credentials) != nil else {
            var cookies = credentials.cookies
            if cookies["_google_api_verified"] != "1" {
                let verified = try await GoogleChatNativeAPI.shared.validateSignIn(account: account, cookies: cookies)
                if let keychain {
                    let updated = try keychain.update(for: account.id) { current in
                        guard current.cookies == credentials.cookies else { throw CancellationError() }
                        current.cookies = verified
                    }
                    cookies = updated.cookies
                } else { cookies = verified }
            }
            return try await GoogleChatNativeAPI.shared.conversations(account: account, cookies: cookies)
        }
        let spacesURL = URL(string: "https://chat.googleapis.com/v1/spaces?pageSize=50")!
        let json = try await requestJSON(url: spacesURL, method: "GET", account: account, credentials: credentials)
        guard let spaces = json["spaces"] as? [[String: Any]] else {
            return []
        }

        let limitedSpaces = Array(spaces.prefix(25))
        var results: [Conversation] = []
        results.reserveCapacity(limitedSpaces.count)

        for sp in limitedSpaces {
            guard let name = sp["name"] as? String, !name.isEmpty else { continue }
            let rawDisplayName = (sp["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let spaceType = (sp["spaceType"] as? String) ?? "SPACE"
            let spaceActiveAt = Self.parseISO8601(sp["lastActiveTime"] as? String)

            var preview = ""
            var latestAt = spaceActiveAt ?? Date()
            var dmSenderTitle = ""

            if let latestURL = URL(string: "https://chat.googleapis.com/v1/\(name)/messages?pageSize=1&orderBy=createTime%20desc"),
               let msgJSON = try? await requestJSON(url: latestURL, method: "GET", account: account, credentials: credentials),
               let msgs = msgJSON["messages"] as? [[String: Any]],
               let firstMsg = msgs.first {
                preview = Self.extractMessageText(firstMsg)
                if let created = Self.parseISO8601(firstMsg["createTime"] as? String) {
                    latestAt = created
                }
                if let sender = firstMsg["sender"] as? [String: Any],
                   let senderName = (sender["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !senderName.isEmpty {
                    dmSenderTitle = senderName
                }
            }

            let title: String
            if !rawDisplayName.isEmpty {
                title = rawDisplayName
            } else if !dmSenderTitle.isEmpty {
                title = dmSenderTitle
            } else {
                title = spaceType == "DIRECT_MESSAGE" ? "Direct Message" : "Google Chat Space"
            }

            results.append(Conversation(
                accountID: account.id,
                providerID: .googleChat,
                remoteID: name,
                title: title,
                subtitle: "Google Chat (API)",
                isGroup: spaceType != "DIRECT_MESSAGE",
                lastMessageAt: latestAt,
                lastMessagePreview: preview,
                participantCount: (sp["membershipCount"] as? [String: Any])?["joinedDirectHumanUserCount"] as? Int
            ))
        }

        return results.sorted { $0.lastMessageAt > $1.lastMessageAt }
    }

    public func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] {
        guard Self.trimmedToken(from: credentials) != nil else {
            return try await GoogleChatNativeAPI.shared.messages(account: account, conversation: conversation, cookies: credentials.cookies)
        }
        let space = Self.spacePath(from: conversation.remoteID)
        guard space.hasPrefix("spaces/"),
              let url = URL(string: "https://chat.googleapis.com/v1/\(space)/messages?pageSize=50&orderBy=createTime%20desc") else {
            return []
        }

        let json = try await requestJSON(url: url, method: "GET", account: account, credentials: credentials)
        guard let rawMessages = json["messages"] as? [[String: Any]] else {
            return []
        }

        let parsed: [Message] = rawMessages.compactMap { dict in
            let remoteID = (dict["name"] as? String) ?? "gc-\(UUID().uuidString)"
            let body = Self.extractMessageText(dict)
            guard !body.isEmpty else { return nil }

            let sender = dict["sender"] as? [String: Any]
            let senderID = (sender?["name"] as? String) ?? ""
            let rawSenderName = (sender?["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let senderName = rawSenderName.isEmpty ? conversation.title : rawSenderName
            let timestamp = Self.parseISO8601(dict["createTime"] as? String) ?? Date()

            let isOutgoing: Bool = {
                if !account.displayName.isEmpty,
                   senderName.caseInsensitiveCompare(account.displayName) == .orderedSame {
                    return true
                }
                if !account.accountIdentifier.isEmpty,
                   senderName.caseInsensitiveCompare(account.accountIdentifier) == .orderedSame {
                    return true
                }
                return false
            }()

            return Message(
                conversationID: conversation.id,
                accountID: account.id,
                providerID: .googleChat,
                remoteID: remoteID,
                senderID: senderID.isEmpty ? senderName : senderID,
                senderName: isOutgoing ? "You" : senderName,
                body: body,
                timestamp: timestamp,
                isOutgoing: isOutgoing,
                deliveryStatus: isOutgoing ? .sent : .read
            )
        }

        return parsed.sorted { $0.timestamp < $1.timestamp }
    }

    public func refreshMessageReceipts(account: Account, conversation: Conversation, messages: [Message], credentials: AccountCredentials) async throws -> [Message] {
        guard Self.trimmedToken(from: credentials) == nil else { return [] }
        return try await GoogleChatNativeAPI.shared.messages(account: account, conversation: conversation, cookies: credentials.cookies)
    }

    public func openDirectConversation(account: Account, participant: Message, credentials: AccountCredentials) async throws -> Conversation {
        if account.isDemo {
            return try directConversation(account: account, participant: participant, remoteID: "gchat:dm/\(participant.senderID)")
        }
        guard Self.trimmedToken(from: credentials) != nil else {
            return try await GoogleChatNativeAPI.shared.openDirectConversation(account: account, participant: participant, cookies: credentials.cookies)
        }
        let user = participant.senderID.hasPrefix("users/") ? participant.senderID : "users/\(participant.senderID)"
        let created = try await requestJSON(url: URL(string: "https://chat.googleapis.com/v1/spaces:setup")!, method: "POST",
            account: account, credentials: credentials,
            body: ["space": ["spaceType": "DIRECT_MESSAGE"], "memberships": [["member": ["name": user, "type": "HUMAN"]]]])
        guard let id = created["name"] as? String, id.hasPrefix("spaces/") else {
            throw ProviderError.protocolError("Google Chat did not return the personal chat identifier.")
        }
        return try directConversation(account: account, participant: participant, remoteID: id)
    }

    public func sendMessage(
        account: Account,
        conversation: Conversation,
        body: String,
        replyTo: Message?,
        subject: String?,
        credentials: AccountCredentials
    ) async throws -> Message {
        guard Self.trimmedToken(from: credentials) != nil else {
            return try await GoogleChatNativeAPI.shared.send(account: account, conversation: conversation, text: body, replyTo: replyTo, cookies: credentials.cookies)
        }
        guard let url = URL(string: "https://chat.googleapis.com/v1/\(conversation.remoteID)/messages") else { throw URLError(.badURL) }

        let created = try await requestJSON(
            url: url,
            method: "POST",
            account: account, credentials: credentials,
            body: ["text": body]
        )

        let remoteID = (created["name"] as? String) ?? "gc-\(UUID().uuidString)"
        let serverTime = Self.parseISO8601(created["createTime"] as? String) ?? Date()
        return Message(
            conversationID: conversation.id,
            accountID: account.id,
            providerID: .googleChat,
            remoteID: remoteID,
            senderID: account.accountIdentifier,
            senderName: "You",
            body: body,
            timestamp: serverTime,
            isOutgoing: true,
            deliveryStatus: .sent,
            replyToMessageID: replyTo?.remoteID
        )
    }

    public func editMessage(
        account: Account,
        conversation: Conversation,
        message: Message,
        newBody: String,
        credentials: AccountCredentials
    ) async throws {
        guard Self.trimmedToken(from: credentials) != nil else {
            try await GoogleChatNativeAPI.shared.editMessage(
                account: account,
                conversation: conversation,
                message: message,
                newBody: newBody,
                cookies: credentials.cookies
            )
            return
        }
        guard let url = URL(string: "https://chat.googleapis.com/v1/\(message.remoteID)?updateMask=text") else {
            throw URLError(.badURL)
        }
        _ = try await requestJSON(
            url: url,
            method: "PATCH",
            account: account,
            credentials: credentials,
            body: ["text": newBody]
        )
    }

    private static func trimmedToken(from credentials: AccountCredentials) -> String? {
        guard let raw = credentials.secrets["accessToken"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    private static func spacePath(from remoteID: String) -> String {
        let stripped = remoteID.hasPrefix("gchat:") ? String(remoteID.dropFirst(6)) : remoteID
        return stripped.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func extractMessageText(_ dict: [String: Any]) -> String {
        let text = (dict["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !text.isEmpty { return text }
        return (dict["formattedText"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private nonisolated(unsafe) static let isoFractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private nonisolated(unsafe) static let isoPlainFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static func parseISO8601(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if let d = isoFractionalFormatter.date(from: raw) { return d }
        return isoPlainFormatter.date(from: raw)
    }

    private func requestJSON(
        url: URL,
        method: String,
        account: Account,
        credentials: AccountCredentials,
        body: [String: Any]? = nil
    ) async throws -> [String: Any] {
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let body {
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let (data, response) = try await oauth.request(req, account: account, credentials: credentials)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]

        if status >= 400 {
            let apiMsg = ((json["error"] as? [String: Any])?["message"] as? String)
                ?? "Google Chat API HTTP \(status)"
            throw NSError(
                domain: "GoogleChatProvider",
                code: status,
                userInfo: [NSLocalizedDescriptionKey: apiMsg]
            )
        }
        return json
    }

    public func sendAttachment(account: Account, conversation: Conversation, fileURL: URL, caption: String, replyTo: Message?, subject: String?, credentials: AccountCredentials) async throws -> Message {
        guard Self.trimmedToken(from: credentials) != nil else {
            return try await GoogleChatNativeAPI.shared.sendAttachment(account: account, conversation: conversation, fileURL: fileURL, caption: caption, replyTo: replyTo, cookies: credentials.cookies)
        }
        let space = Self.spacePath(from: conversation.remoteID)
        guard space.hasPrefix("spaces/"),
              let url = URL(string: "https://chat.googleapis.com/upload/v1/\(space)/attachments:upload?uploadType=multipart") else { throw URLError(.badURL) }
        let resource = try fileURL.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
        guard let size = resource.fileSize, size > 0, size <= 200_000_000 else { throw ProviderError.protocolError("Google Chat attachment must be between 1 byte and 200 MB.") }
        let mime = resource.contentType?.preferredMIMEType ?? "application/octet-stream"
        let boundary = "multum-" + UUID().uuidString
        var body = Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8)
        body += try JSONSerialization.data(withJSONObject: ["filename": fileURL.lastPathComponent])
        body += Data("\r\n--\(boundary)\r\nContent-Type: \(mime)\r\n\r\n".utf8)
        body += try Data(contentsOf: fileURL, options: .mappedIfSafe)
        body += Data("\r\n--\(boundary)--\r\n".utf8)
        var upload = URLRequest(url: url)
        upload.httpMethod = "POST"
        upload.timeoutInterval = 120
        upload.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        upload.httpBody = body
        let (data, response) = try await oauth.request(upload, account: account, credentials: credentials)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let uploaded = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              uploaded["attachmentDataRef"] is [String: Any] else {
            throw ProviderError.networkFailure("Google Chat attachment upload failed (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)).")
        }
        var messageBody: [String: Any] = ["text": caption, "attachment": [uploaded]]
        if let thread = replyTo?.threadID { messageBody["thread"] = ["name": thread] }
        let created = try await requestJSON(url: URL(string: "https://chat.googleapis.com/v1/\(space)/messages")!, method: "POST", account: account, credentials: credentials, body: messageBody)
        guard let remoteID = created["name"] as? String, !remoteID.isEmpty else { throw ProviderError.protocolError("Google Chat did not confirm the attachment message.") }
        return Message(conversationID: conversation.id, accountID: account.id, providerID: .googleChat, remoteID: remoteID, senderID: account.accountIdentifier, senderName: "You", body: caption, timestamp: Self.parseISO8601(created["createTime"] as? String) ?? Date(), isOutgoing: true, deliveryStatus: .sent)
    }

    public func markConversationRead(account: Account, conversation: Conversation, messages: [Message], credentials: AccountCredentials) async throws {
        guard Self.trimmedToken(from: credentials) == nil else { return }
        try await GoogleChatNativeAPI.shared.markRead(account: account, conversation: conversation, messages: messages, cookies: credentials.cookies)
    }

    public func deleteMessages(
        account: Account,
        conversation: Conversation,
        messages: [Message],
        credentials: AccountCredentials
    ) async throws {
        guard Self.trimmedToken(from: credentials) != nil else {
            throw ProviderError.unsupportedCapability("Deleting Google Chat messages requires OAuth REST API access.")
        }
        for message in messages {
            let messagePath = Self.spacePath(from: message.remoteID)
            guard !messagePath.isEmpty,
                  let deleteURL = URL(string: "https://chat.googleapis.com/v1/\(messagePath)") else {
                throw ProviderError.protocolError("Invalid Google Chat REST message identifier for deletion.")
            }
            _ = try await requestJSON(url: deleteURL, method: "DELETE", account: account, credentials: credentials)
        }
    }

    public func toggleReaction(
        account: Account,
        conversation: Conversation,
        message: Message,
        emoji: String,
        credentials: AccountCredentials
    ) async throws {
        guard Self.trimmedToken(from: credentials) != nil else {
            try await GoogleChatNativeAPI.shared.updateReaction(
                account: account,
                conversation: conversation,
                message: message,
                emoji: emoji,
                cookies: credentials.cookies
            )
            return
        }

        let trimmedEmoji = emoji.trimmingCharacters(in: .whitespacesAndNewlines)
        let messagePath = Self.spacePath(from: message.remoteID)
        guard !messagePath.isEmpty else {
            throw ProviderError.protocolError("Invalid Google Chat REST message identifier for reaction.")
        }

        if trimmedEmoji.isEmpty {
            guard let listURL = URL(string: "https://chat.googleapis.com/v1/\(messagePath)/reactions") else {
                throw URLError(.badURL)
            }
            let list = try await requestJSON(url: listURL, method: "GET", account: account, credentials: credentials)
            let reactions = (list["reactions"] as? [[String: Any]]) ?? []
            let previousEmoji = message.reactions.first(where: \.isFromMe)?.emoji ?? ""
            if let match = reactions.first(where: { entry in
                let unicode = (entry["emoji"] as? [String: Any])?["unicode"] as? String
                return previousEmoji.isEmpty || unicode == previousEmoji
            }), let reactionName = match["name"] as? String,
               let deleteURL = URL(string: "https://chat.googleapis.com/v1/\(reactionName)") {
                _ = try await requestJSON(url: deleteURL, method: "DELETE", account: account, credentials: credentials)
            }
        } else {
            guard let createURL = URL(string: "https://chat.googleapis.com/v1/\(messagePath)/reactions") else {
                throw URLError(.badURL)
            }
            _ = try await requestJSON(
                url: createURL,
                method: "POST",
                account: account,
                credentials: credentials,
                body: ["emoji": ["unicode": trimmedEmoji]]
            )
        }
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
