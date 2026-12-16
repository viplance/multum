import Foundation
import MultumCore

/// Google Chat provider supporting Workspace OAuth2 REST API (`chat.googleapis.com`)
/// and local `chat.google.com` isolated web sessions for personal Gmail accounts.
public struct GoogleChatProvider: MessengerProvider, MessageReceiptRefreshing {
    public let descriptor = ProviderDescriptor(
        id: .googleChat,
        displayName: "Google Chat",
        shortName: "GC",
        brandColorHex: "#00AC47",
        sfSymbolName: "ellipsis.message.fill",
        authStrategy: .webSession,
        authFields: [
            AuthFieldDescriptor(key: "email", label: "Google / Gmail Address", placeholder: "you@gmail.com", isSecret: false, isRequired: false, isPrimaryIdentifier: true),
            AuthFieldDescriptor(key: "accessToken", label: "Workspace OAuth Token (REST API)", placeholder: "ya29... (Workspace only, leave empty for Gmail)", isSecret: true, isRequired: false)
        ],
        capabilities: [.directMessages, .groupChats, .audioCalls, .videoCalls, .reactions, .attachments],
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
        guard let token = Self.trimmedToken(from: credentials) else {
            return []
        }
        let spacesURL = URL(string: "https://chat.googleapis.com/v1/spaces?pageSize=50")!
        let json = try await Self.requestJSON(url: spacesURL, method: "GET", token: token)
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
               let msgJSON = try? await Self.requestJSON(url: latestURL, method: "GET", token: token),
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
                lastMessagePreview: preview
            ))
        }

        return results.sorted { $0.lastMessageAt > $1.lastMessageAt }
    }

    public func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] {
        guard let token = Self.trimmedToken(from: credentials) else {
            return []
        }
        let space = Self.spacePath(from: conversation.remoteID)
        guard space.hasPrefix("spaces/"),
              let url = URL(string: "https://chat.googleapis.com/v1/\(space)/messages?pageSize=50&orderBy=createTime%20desc") else {
            return []
        }

        let json = try await Self.requestJSON(url: url, method: "GET", token: token)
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
        try await GoogleChatDynamiteClient.refreshReadReceipts(account: account, conversation: conversation,
                                                              messages: messages, cookies: credentials.cookies)
    }

    public func sendMessage(
        account: Account,
        conversation: Conversation,
        body: String,
        replyTo: Message?,
        subject: String?,
        credentials: AccountCredentials
    ) async throws -> Message {
        guard let token = Self.trimmedToken(from: credentials) else {
            // Handled by WebSessionBridge when no Workspace REST token is configured.
            return Message(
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

        let space = Self.spacePath(from: conversation.remoteID)
        guard space.hasPrefix("spaces/"),
              let url = URL(string: "https://chat.googleapis.com/v1/\(space)/messages") else {
            throw NSError(
                domain: "GoogleChatProvider",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Google Chat space identifier: \(conversation.remoteID)"]
            )
        }

        let created = try await Self.requestJSON(
            url: url,
            method: "POST",
            token: token,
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

    private static func parseISO8601(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = frac.date(from: raw) { return d }

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    private static func requestJSON(
        url: URL,
        method: String,
        token: String,
        body: [String: Any]? = nil
    ) async throws -> [String: Any] {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let (data, response) = try await URLSession.shared.data(for: req)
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
