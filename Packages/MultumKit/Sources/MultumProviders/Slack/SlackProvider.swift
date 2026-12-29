import Foundation
import MultumCore
import os

private let slackLogger = Logger(subsystem: "enotix.MultumChat", category: "SlackProvider")

public extension ProviderID {
    static let slack = ProviderID(rawValue: "slack")
}

/// Direct Slack Web API provider using per-account Keychain tokens (`xoxp-` / `xoxb-`).
public struct SlackProvider: LocalClientProvider, DirectConversationOpening {
    public let descriptor = ProviderDescriptor(
        id: .slack,
        displayName: "Slack",
        shortName: "SL",
        brandColorHex: "#4A154B",
        sfSymbolName: "number.square.fill",
        assetIconName: "SlackIcon",
        authStrategy: .oauthPKCE,
        authFields: [
            AuthFieldDescriptor(key: "workspace", label: "Workspace URL", placeholder: "acme.slack.com", isSecret: false, isRequired: false),
            AuthFieldDescriptor(key: "token", label: "User/Bot Token (xoxp-/xoxb-)", placeholder: "xoxp-...", isSecret: true, isRequired: true)
        ],
        capabilities: [.directMessages, .groupChats, .audioCalls, .videoCalls, .reactions, .attachments],
        unofficialProtocolNote: nil,
        webLoginURL: URL(string: "https://slack.com/signin")
    )

    public init() {}

    public func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        let token = try requiredToken(from: credentials)
        let cd = cookieD(from: credentials)
        let json = try await apiRequest(method: "POST", path: "auth.test", token: token, cookieD: cd)
        guard (json["ok"] as? Bool) == true else {
            let err = (json["error"] as? String) ?? "invalid_auth"
            throw ProviderError.authenticationFailed("Slack authentication failed: \(err)")
        }
        let userID = (json["user_id"] as? String) ?? account.accountIdentifier
        var secrets = credentials.secrets
        secrets["user_id"] = userID
        if let team = json["team"] as? String {
            secrets["team"] = team
        }
        return AuthResult(isAuthenticated: true, accountIdentifier: userID, updatedSecrets: secrets)
    }

    public func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        let token = try requiredToken(from: credentials)
        let cd = cookieD(from: credentials)
        slackLogger.notice("syncConversations called hasToken=true hasCookieD=\((cd?.isEmpty == false), privacy: .public) secretsCount=\(credentials.secrets.count, privacy: .public) cookiesCount=\(credentials.cookies.count, privacy: .public)")
        let users = await fetchUsers(token: token, cookieD: cd)
        let json = try await apiRequest(
            method: "GET",
            path: "conversations.list",
            query: [
                URLQueryItem(name: "types", value: "public_channel,private_channel,mpim,im"),
                URLQueryItem(name: "exclude_archived", value: "true"),
                URLQueryItem(name: "limit", value: "100")
            ],
            token: token,
            cookieD: cd
        )
        guard (json["ok"] as? Bool) == true else {
            let err = (json["error"] as? String) ?? "unknown_error"
            throw ProviderError.networkFailure("Slack conversations.list failed: \(err)")
        }
        let channels = (json["channels"] as? [[String: Any]]) ?? []
        return channels.compactMap { ch -> Conversation? in
            guard let id = ch["id"] as? String else { return nil }
            let isIM = (ch["is_im"] as? Bool) ?? false
            let isMPIM = (ch["is_mpim"] as? Bool) ?? false
            let isGroup = !isIM || isMPIM
            let peerID = ch["user"] as? String
            let peerInfo = peerID.flatMap { users[$0] }
            let rawName = (ch["name"] as? String) ?? ""
            let title = isIM ? (peerInfo?.name ?? (rawName.isEmpty ? id : rawName)) : (rawName.isEmpty ? id : "#\(rawName)")
            let avatarURL = isIM ? peerInfo?.avatarURL : nil
            let updatedSeconds = (ch["updated"] as? Double).map { $0 / 1000.0 } ?? Date().timeIntervalSince1970
            let unreadCount = (ch["unread_count_display"] as? Int) ?? (ch["unread_count"] as? Int) ?? 0
            let participantCount = (ch["num_members"] as? Int) ?? 0
            return Conversation(
                accountID: account.id,
                providerID: .slack,
                remoteID: id,
                title: title,
                isGroup: isGroup,
                unreadCount: unreadCount,
                lastMessageAt: Date(timeIntervalSince1970: updatedSeconds),
                lastMessagePreview: "",
                avatarURL: avatarURL,
                participantCount: participantCount
            )
        }
    }

    public func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] {
        let token = try requiredToken(from: credentials)
        let cd = cookieD(from: credentials)
        let ownUserID = credentials.secrets["user_id"] ?? account.accountIdentifier
        let users = await fetchUsers(token: token, cookieD: cd)
        let json = try await apiRequest(
            method: "GET",
            path: "conversations.history",
            query: [
                URLQueryItem(name: "channel", value: conversation.remoteID),
                URLQueryItem(name: "limit", value: "50")
            ],
            token: token,
            cookieD: cd
        )
        guard (json["ok"] as? Bool) == true else {
            let err = (json["error"] as? String) ?? "unknown_error"
            throw ProviderError.networkFailure("Slack conversations.history failed: \(err)")
        }
        let rawMessages = (json["messages"] as? [[String: Any]]) ?? []
        return rawMessages.compactMap { item -> Message? in
            guard let tsString = item["ts"] as? String else { return nil }
            let ts = Double(tsString) ?? Date().timeIntervalSince1970
            let senderID = (item["user"] as? String) ?? (item["bot_id"] as? String) ?? "unknown"
            let isOutgoing = senderID == ownUserID
            let senderName = isOutgoing ? "You" : (users[senderID]?.name ?? senderID)
            let rawBody = (item["text"] as? String) ?? ""
            let resolved = resolveSlackText(rawBody, users: users)
            let replyTo = (item["thread_ts"] as? String).flatMap { $0 == tsString ? nil : $0 }
            return Message(
                conversationID: conversation.id,
                accountID: account.id,
                providerID: .slack,
                remoteID: tsString,
                senderID: senderID,
                senderName: senderName,
                body: resolved.text,
                timestamp: Date(timeIntervalSince1970: ts),
                isOutgoing: isOutgoing,
                deliveryStatus: isOutgoing ? .sent : .delivered,
                replyToMessageID: replyTo,
                mentions: resolved.mentions.isEmpty ? nil : resolved.mentions
            )
        }.sorted { $0.timestamp < $1.timestamp }
    }

    public func sendMessage(
        account: Account,
        conversation: Conversation,
        body: String,
        replyTo: Message?,
        subject: String?,
        credentials: AccountCredentials
    ) async throws -> Message {
        let token = try requiredToken(from: credentials)
        var payload: [String: Any] = [
            "channel": conversation.remoteID,
            "text": body
        ]
        if let threadTS = replyTo?.remoteID {
            payload["thread_ts"] = threadTS
        }
        let json = try await apiRequest(method: "POST", path: "chat.postMessage", body: payload, token: token, cookieD: credentials.secrets["cookie_d"])
        guard (json["ok"] as? Bool) == true else {
            let err = (json["error"] as? String) ?? "send_failed"
            throw ProviderError.networkFailure("Slack chat.postMessage failed: \(err)")
        }
        let tsString = (json["ts"] as? String) ?? UUID().uuidString
        let ts = Double(tsString) ?? Date().timeIntervalSince1970
        return Message(
            conversationID: conversation.id,
            accountID: account.id,
            providerID: .slack,
            remoteID: tsString,
            senderID: credentials.secrets["user_id"] ?? account.accountIdentifier,
            senderName: account.displayName,
            body: body,
            timestamp: Date(timeIntervalSince1970: ts),
            isOutgoing: true,
            deliveryStatus: .sent,
            replyToMessageID: replyTo?.remoteID
        )
    }

    public func markConversationRead(
        account: Account,
        conversation: Conversation,
        messages: [Message],
        credentials: AccountCredentials
    ) async throws {
        guard let token = credentials.secrets["token"], !token.isEmpty,
              let latestTS = messages.map(\.remoteID).max() else { return }
        _ = try? await apiRequest(
            method: "POST",
            path: "conversations.mark",
            body: ["channel": conversation.remoteID, "ts": latestTS],
            token: token,
            cookieD: credentials.secrets["cookie_d"]
        )
    }

    public func deleteMessage(
        account: Account,
        conversation: Conversation,
        message: Message,
        credentials: AccountCredentials
    ) async throws {
        let token = try requiredToken(from: credentials)
        let json = try await apiRequest(
            method: "POST",
            path: "chat.delete",
            body: ["channel": conversation.remoteID, "ts": message.remoteID],
            token: token,
            cookieD: credentials.secrets["cookie_d"]
        )
        guard (json["ok"] as? Bool) == true else {
            let err = (json["error"] as? String) ?? "delete_failed"
            throw ProviderError.networkFailure("Slack chat.delete failed: \(err)")
        }
    }

    public func deleteMessages(
        account: Account,
        conversation: Conversation,
        messages: [Message],
        credentials: AccountCredentials
    ) async throws {
        for message in messages {
            try await deleteMessage(account: account, conversation: conversation, message: message, credentials: credentials)
        }
    }

    public func editMessage(
        account: Account,
        conversation: Conversation,
        message: Message,
        newBody: String,
        credentials: AccountCredentials
    ) async throws {
        let token = try requiredToken(from: credentials)
        let json = try await apiRequest(
            method: "POST",
            path: "chat.update",
            body: ["channel": conversation.remoteID, "ts": message.remoteID, "text": newBody],
            token: token,
            cookieD: credentials.secrets["cookie_d"]
        )
        guard (json["ok"] as? Bool) == true else {
            let err = (json["error"] as? String) ?? "update_failed"
            throw ProviderError.networkFailure("Slack chat.update failed: \(err)")
        }
    }

    public func pinMessage(
        account: Account,
        conversation: Conversation,
        message: Message,
        pinned: Bool,
        credentials: AccountCredentials
    ) async throws {
        let token = try requiredToken(from: credentials)
        let path = pinned ? "pins.add" : "pins.remove"
        let json = try await apiRequest(
            method: "POST",
            path: path,
            body: ["channel": conversation.remoteID, "timestamp": message.remoteID],
            token: token,
            cookieD: credentials.secrets["cookie_d"]
        )
        guard (json["ok"] as? Bool) == true else {
            let err = (json["error"] as? String) ?? "pin_failed"
            throw ProviderError.networkFailure("Slack \(path) failed: \(err)")
        }
    }

    public func toggleReaction(
        account: Account,
        conversation: Conversation,
        message: Message,
        emoji: String,
        credentials: AccountCredentials
    ) async throws {
        let token = try requiredToken(from: credentials)
        let trimmed = emoji.trimmingCharacters(in: CharacterSet(charactersIn: ":").union(.whitespacesAndNewlines))
        let alreadyMine = message.reactions.contains { $0.isFromMe && ($0.emoji == emoji || $0.emoji == trimmed) }
        let path = (trimmed.isEmpty || alreadyMine) ? "reactions.remove" : "reactions.add"
        let name = trimmed.isEmpty ? (message.reactions.first(where: \.isFromMe)?.emoji.trimmingCharacters(in: CharacterSet(charactersIn: ":")) ?? "") : trimmed
        guard !name.isEmpty else { return }
        let json = try await apiRequest(
            method: "POST",
            path: path,
            body: ["channel": conversation.remoteID, "timestamp": message.remoteID, "name": name],
            token: token,
            cookieD: credentials.secrets["cookie_d"]
        )
        guard (json["ok"] as? Bool) == true else {
            let err = (json["error"] as? String) ?? "reaction_failed"
            throw ProviderError.networkFailure("Slack \(path) failed: \(err)")
        }
    }

    public func initiateCall(
        account: Account,
        conversation: Conversation,
        mediaKind: CallMediaKind,
        credentials: AccountCredentials
    ) async throws -> CallSession {
        CallSession(
            accountID: account.id,
            providerID: .slack,
            conversationID: conversation.id,
            peerName: conversation.title,
            mediaKind: mediaKind,
            state: .dialing,
            externalLaunchURL: URL(string: "slack://channel?id=\(conversation.remoteID)")
        )
    }

    public func openDirectConversation(
        account: Account,
        participant: Message,
        credentials: AccountCredentials
    ) async throws -> Conversation {
        let token = try requiredToken(from: credentials)
        let cd = cookieD(from: credentials)
        let userID = participant.senderID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !userID.isEmpty else {
            throw ProviderError.protocolError("Invalid Slack user ID.")
        }
        let json = try await apiRequest(
            method: "POST",
            path: "conversations.open",
            body: ["users": userID],
            token: token,
            cookieD: cd
        )
        guard (json["ok"] as? Bool) == true,
              let channel = json["channel"] as? [String: Any],
              let channelID = channel["id"] as? String, !channelID.isEmpty else {
            let err = (json["error"] as? String) ?? "open_dm_failed"
            throw ProviderError.networkFailure("Slack conversations.open failed: \(err)")
        }
        return try directConversation(account: account, participant: participant, remoteID: channelID)
    }

    public func disconnect(account: Account) async {}

    // MARK: - Helpers

    struct SlackUserInfo: Sendable {
        let name: String
        let avatarURL: String?
    }

    /// Resolves Slack mrkdwn mentions (`<@U123>`, `<@U123|name>`), channel refs (`<#C123|general>`),
    /// and links (`<https://...|label>`) into human-readable text plus clickable `MessageMention` ranges.
    private func resolveSlackText(_ raw: String, users: [String: SlackUserInfo]) -> (text: String, mentions: [MessageMention]) {
        guard raw.contains("<") else { return (raw, []) }
        var result = raw
        var mentions: [MessageMention] = []

        // Channels: <#C...|name>
        if let regex = try? NSRegularExpression(pattern: "<#[A-Z0-9]+\\|([^>]+)>") {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed()
            for match in matches {
                guard let fullRange = Range(match.range, in: result),
                      let nameRange = Range(match.range(at: 1), in: result) else { continue }
                result.replaceSubrange(fullRange, with: "#\(result[nameRange])")
            }
        }

        // Links: <https://...|label> or <https://...>
        if let regex = try? NSRegularExpression(pattern: "<(https?://[^|>]+)(?:\\|([^>]+))?>") {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed()
            for match in matches {
                guard let fullRange = Range(match.range, in: result),
                      let urlRange = Range(match.range(at: 1), in: result) else { continue }
                let url = String(result[urlRange])
                let label = match.range(at: 2).location != NSNotFound
                    ? Range(match.range(at: 2), in: result).map { String(result[$0]) }
                    : nil
                result.replaceSubrange(fullRange, with: label ?? url)
            }
        }

        // Mentions: <@U...> or <@U...|fallback> (forward pass so UTF-16 offsets stay exact)
        if let regex = try? NSRegularExpression(pattern: "<@([A-Z0-9]+)(?:\\|([^>]+))?>") {
            var rebuilt = ""
            var lastEnd = result.startIndex
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result))
            for match in matches {
                guard let fullRange = Range(match.range, in: result),
                      let idRange = Range(match.range(at: 1), in: result) else { continue }
                rebuilt += result[lastEnd..<fullRange.lowerBound]
                let id = String(result[idRange])
                let fallback = match.range(at: 2).location != NSNotFound
                    ? Range(match.range(at: 2), in: result).map { String(result[$0]) }
                    : nil
                let display = users[id]?.name ?? fallback ?? id
                let replacement = "@\(display)"
                let offset = rebuilt.utf16.count
                rebuilt += replacement
                mentions.append(MessageMention(
                    kind: .person,
                    participantID: id,
                    displayName: display,
                    offset: offset,
                    length: replacement.utf16.count
                ))
                lastEnd = fullRange.upperBound
            }
            rebuilt += result[lastEnd...]
            result = rebuilt
        }

        return (result, mentions)
    }

    private func requiredToken(from credentials: AccountCredentials) throws -> String {
        for raw in [credentials.secrets["token"], credentials.cookies["token"]] {
            if let token = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
                return token
            }
        }
        throw ProviderError.missingCredentials("Slack token is required.")
    }

    private func cookieD(from credentials: AccountCredentials) -> String? {
        for raw in [credentials.secrets["cookie_d"], credentials.cookies["cookie_d"], credentials.secrets["d"], credentials.cookies["d"]] {
            if let v = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
                return v
            }
        }
        return nil
    }

    private func fetchUsers(token: String, cookieD: String? = nil) async -> [String: SlackUserInfo] {
        if let cached = await SlackUserCache.shared.get(token: token) {
            return cached
        }
        guard let json = try? await apiRequest(
            method: "GET",
            path: "users.list",
            query: [URLQueryItem(name: "limit", value: "200")],
            token: token,
            cookieD: cookieD
        ),
        (json["ok"] as? Bool) == true,
        let members = json["members"] as? [[String: Any]] else {
            return [:]
        }
        var map: [String: SlackUserInfo] = [:]
        for member in members {
            guard let id = member["id"] as? String else { continue }
            let profile = member["profile"] as? [String: Any]
            let display = (profile?["display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let real = (profile?["real_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = (member["name"] as? String) ?? id
            let name = (display?.isEmpty == false ? display : (real?.isEmpty == false ? real : fallback)) ?? id
            let avatar = (profile?["image_192"] as? String) ?? (profile?["image_72"] as? String)
            map[id] = SlackUserInfo(name: name, avatarURL: avatar)
        }
        await SlackUserCache.shared.set(map, for: token)
        return map
    }

    func apiRequest(
        method: String,
        path: String,
        query: [URLQueryItem] = [],
        body: [String: Any]? = nil,
        token: String,
        cookieD: String? = nil
    ) async throws -> [String: Any] {
        var components = URLComponents(string: "https://slack.com/api/\(path)")!
        if !query.isEmpty {
            components.queryItems = query
        }
        guard let url = components.url else {
            throw ProviderError.networkFailure("Invalid Slack API URL.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let cookieD, !cookieD.isEmpty {
            request.setValue("d=\(cookieD)", forHTTPHeaderField: "Cookie")
        }
        if let body {
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ProviderError.networkFailure("Invalid HTTP response from Slack.")
        }
        if http.statusCode == 401 {
            throw ProviderError.authenticationFailed("Slack token rejected (HTTP 401).")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ProviderError.networkFailure("Slack API HTTP \(http.statusCode).")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            slackLogger.error("Slack \(path, privacy: .public): malformed JSON (HTTP \(http.statusCode))")
            throw ProviderError.networkFailure("Malformed JSON response from Slack.")
        }
        let ok = (json["ok"] as? Bool) ?? false
        if !ok {
            let err = (json["error"] as? String) ?? "unknown"
            slackLogger.error("Slack \(path, privacy: .public) ok=false error=\(err, privacy: .public) hasCookieD=\((cookieD?.isEmpty == false), privacy: .public)")
        } else {
            slackLogger.notice("Slack \(path, privacy: .public) ok=true HTTP=\(http.statusCode)")
        }
        return json
    }
}

private actor SlackUserCache {
    static let shared = SlackUserCache()
    private static let ttl: TimeInterval = 300
    private struct Entry {
        let users: [String: SlackProvider.SlackUserInfo]
        let fetchedAt: Date
    }
    private var entries: [String: Entry] = [:]

    func get(token: String) -> [String: SlackProvider.SlackUserInfo]? {
        guard let entry = entries[token], Date().timeIntervalSince(entry.fetchedAt) < Self.ttl else {
            return nil
        }
        return entry.users
    }

    func set(_ users: [String: SlackProvider.SlackUserInfo], for token: String) {
        entries[token] = Entry(users: users, fetchedAt: Date())
    }
}
