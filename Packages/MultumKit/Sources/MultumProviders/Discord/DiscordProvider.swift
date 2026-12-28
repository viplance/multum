import Foundation
import MultumCore
import os

private let discordLogger = Logger(subsystem: "enotix.MultumChat", category: "DiscordProvider")

public extension ProviderID {
    static let discord = ProviderID(rawValue: "discord")
}

/// Direct Discord API v10 provider for personal user accounts.
///
/// Uses the standard Discord REST API (`https://discord.com/api/v10`) and
/// Gateway WebSocket (`wss://gateway.discord.gg/?v=10&encoding=json`) directly
/// from the client device with per-account Keychain tokens.
public struct DiscordProvider: LocalClientProvider, DirectConversationOpening {
    public let client: DiscordClient

    public let descriptor = ProviderDescriptor(
        id: .discord,
        displayName: "Discord",
        shortName: "DC",
        brandColorHex: "#5865F2",
        sfSymbolName: "gamecontroller.fill",
        assetIconName: "DiscordIcon",
        authStrategy: .webSession,
        authFields: [
            AuthFieldDescriptor(
                key: "token",
                label: "User Token",
                placeholder: "Paste Discord user token",
                isSecret: true,
                isRequired: true
            ),
            AuthFieldDescriptor(
                key: "include_guilds",
                label: "Include Server Channels (true/false)",
                placeholder: "true",
                isSecret: false,
                isRequired: false
            )
        ],
        capabilities: [.directMessages, .groupChats, .audioCalls, .videoCalls, .reactions, .attachments],
        unofficialProtocolNote: "Uses your personal Discord user token directly against Discord API v10. Note: automating personal user accounts may violate Discord Terms of Service.",
        webLoginURL: URL(string: "https://discord.com/login")
    )

    public init(client: DiscordClient = DiscordClient()) {
        self.client = client
    }

    // MARK: - Authentication

    public func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        let token = try requiredToken(from: credentials)
        let user = try await client.currentUser(token: token)
        var secrets = credentials.secrets
        secrets["user_id"] = user.id
        secrets["username"] = user.username
        secrets["display_name"] = user.displayName
        discordLogger.notice("Authenticated Discord account userID=\(user.id, privacy: .private)")
        return AuthResult(
            isAuthenticated: true,
            accountIdentifier: user.id,
            updatedSecrets: secrets
        )
    }

    // MARK: - Conversations

    public func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        let token = try requiredToken(from: credentials)
        let dms = try await client.dmChannels(token: token)
        var conversations = dms.compactMap { channel -> Conversation? in
            guard channel.isTextReadable else { return nil }
            return mapConversation(channel: channel, accountID: account.id, guildName: nil)
        }

        let includeGuilds = (credentials.secrets["include_guilds"] ?? "true").lowercased() != "false"
        if includeGuilds {
            if let guilds = try? await client.guilds(token: token) {
                for guild in guilds.prefix(15) {
                    guard let channels = try? await client.guildChannels(guildID: guild.id, token: token) else {
                        continue
                    }
                    let textChannels = channels
                        .filter { $0.type == DiscordChannelType.guildText.rawValue || $0.type == DiscordChannelType.guildAnnouncement.rawValue }
                        .sorted { ($0.position ?? 0) < ($1.position ?? 0) }
                    for channel in textChannels {
                        conversations.append(mapConversation(channel: channel, accountID: account.id, guildName: guild.name))
                    }
                }
            }
        }

        return conversations.sorted { $0.lastMessageAt > $1.lastMessageAt }
    }

    // MARK: - Messages

    public func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] {
        let token = try requiredToken(from: credentials)
        let ownUserID = credentials.secrets["user_id"] ?? account.accountIdentifier
        let rawMessages = try await client.messages(channelID: conversation.remoteID, limit: 50, token: token)
        return rawMessages
            .map { mapMessage($0, conversationID: conversation.id, accountID: account.id, ownUserID: ownUserID) }
            .sorted { $0.timestamp < $1.timestamp }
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
        let ownUserID = credentials.secrets["user_id"] ?? account.accountIdentifier
        let sent = try await client.sendMessage(
            channelID: conversation.remoteID,
            content: body,
            replyToMessageID: replyTo?.remoteID,
            token: token
        )
        return mapMessage(sent, conversationID: conversation.id, accountID: account.id, ownUserID: ownUserID)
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
        let token = try requiredToken(from: credentials)
        let ownUserID = credentials.secrets["user_id"] ?? account.accountIdentifier
        let sent = try await client.uploadAttachment(
            channelID: conversation.remoteID,
            fileURL: fileURL,
            caption: caption,
            replyToMessageID: replyTo?.remoteID,
            token: token
        )
        return mapMessage(sent, conversationID: conversation.id, accountID: account.id, ownUserID: ownUserID)
    }

    public func editMessage(
        account: Account,
        conversation: Conversation,
        message: Message,
        newBody: String,
        credentials: AccountCredentials
    ) async throws {
        let token = try requiredToken(from: credentials)
        _ = try await client.editMessage(
            channelID: conversation.remoteID,
            messageID: message.remoteID,
            content: newBody,
            token: token
        )
    }

    public func deleteMessage(
        account: Account,
        conversation: Conversation,
        message: Message,
        credentials: AccountCredentials
    ) async throws {
        let token = try requiredToken(from: credentials)
        try await client.deleteMessage(
            channelID: conversation.remoteID,
            messageID: message.remoteID,
            token: token
        )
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

    public func markConversationRead(
        account: Account,
        conversation: Conversation,
        messages: [Message],
        credentials: AccountCredentials
    ) async throws {
        guard let token = credentials.secrets["token"], !token.isEmpty else { return }
        guard let latestID = messages
            .compactMap({ msg -> (UInt64, String)? in
                guard let value = UInt64(msg.remoteID) else { return nil }
                return (value, msg.remoteID)
            })
            .max(by: { $0.0 < $1.0 })?.1 else {
            return
        }
        try? await client.acknowledgeMessage(channelID: conversation.remoteID, messageID: latestID, token: token)
    }

    // MARK: - DirectConversationOpening

    public func openDirectConversation(
        account: Account,
        participant: Message,
        credentials: AccountCredentials
    ) async throws -> Conversation {
        let token = try requiredToken(from: credentials)
        let recipientID = participant.senderID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !recipientID.isEmpty else {
            throw ProviderError.missingCredentials("Discord user ID is required to open a direct conversation.")
        }
        let channel = try await client.openDM(recipientID: recipientID, token: token)
        return mapConversation(channel: channel, accountID: account.id, guildName: nil)
    }

    // MARK: - Calls & Disconnect

    public func initiateCall(
        account: Account,
        conversation: Conversation,
        mediaKind: CallMediaKind,
        credentials: AccountCredentials
    ) async throws -> CallSession {
        let guildSegment = "@me"
        let url = URL(string: "discord://discord.com/channels/\(guildSegment)/\(conversation.remoteID)")
        return CallSession(
            accountID: account.id,
            providerID: .discord,
            conversationID: conversation.id,
            peerName: conversation.title,
            mediaKind: mediaKind,
            state: .dialing,
            externalLaunchURL: url
        )
    }

    public func disconnect(account: Account) async {
        discordLogger.notice("Disconnected Discord account id=\(account.id.uuidString, privacy: .public)")
    }

    /// Creates a real-time Discord Gateway v10 WebSocket client for this account's credentials.
    public func makeGateway(credentials: AccountCredentials, session: URLSession = .shared) throws -> DiscordGateway {
        let token = try requiredToken(from: credentials)
        return DiscordGateway(token: token, session: session)
    }

    // MARK: - Mapping Helpers

    private func requiredToken(from credentials: AccountCredentials) throws -> String {
        guard let token = credentials.secrets["token"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            throw ProviderError.missingCredentials("Discord user token is required.")
        }
        return token
    }

    private func mapConversation(channel: DiscordChannel, accountID: UUID, guildName: String?) -> Conversation {
        let lastMessageDate = channel.lastMessageID.flatMap(DiscordSnowflake.date(from:)) ?? Date()
        let participantCount: Int
        if channel.isDM {
            participantCount = 2
        } else if channel.isGroupDM {
            participantCount = (channel.recipients?.count ?? 0) + 1
        } else {
            participantCount = 0
        }
        return Conversation(
            accountID: accountID,
            providerID: .discord,
            remoteID: channel.id,
            title: channel.resolvedTitle(guildName: guildName),
            isGroup: !channel.isDM,
            unreadCount: 0,
            lastMessageAt: lastMessageDate,
            lastMessagePreview: channel.topic ?? "",
            avatarURL: channel.avatarURL?.absoluteString,
            participantCount: participantCount
        )
    }

    private func mapMessage(
        _ msg: DiscordMessage,
        conversationID: UUID,
        accountID: UUID,
        ownUserID: String
    ) -> Message {
        let senderID = msg.author?.id ?? "unknown"
        let isOutgoing = senderID == ownUserID
        let senderName = isOutgoing ? "You" : (msg.author?.displayName ?? senderID)
        let attachments = (msg.attachments ?? []).map { $0.toMessageAttachment() }
        let resolved = resolveMentions(in: msg.content, mentions: msg.mentions ?? [])

        return Message(
            conversationID: conversationID,
            accountID: accountID,
            providerID: .discord,
            remoteID: msg.id,
            senderID: senderID,
            senderName: senderName,
            body: resolved.text,
            timestamp: msg.parsedTimestamp,
            isOutgoing: isOutgoing,
            deliveryStatus: isOutgoing ? .sent : .delivered,
            replyToMessageID: msg.messageReference?.messageID,
            attachments: attachments,
            mentions: resolved.mentions.isEmpty ? nil : resolved.mentions
        )
    }

    private func resolveMentions(in content: String, mentions: [DiscordUser]) -> (text: String, mentions: [MessageMention]) {
        var result = content
        var tokens: [MessageMention] = []
        for user in mentions {
            let replacement = "@\(user.displayName)"
            for pattern in ["<@\(user.id)>", "<@!\(user.id)>"] {
                while let range = result.range(of: pattern) {
                    let utf16Offset = result.utf16.distance(from: result.utf16.startIndex, to: range.lowerBound)
                    result.replaceSubrange(range, with: replacement)
                    tokens.append(
                        MessageMention(
                            kind: .person,
                            participantID: user.id,
                            displayName: user.displayName,
                            offset: utf16Offset,
                            length: replacement.utf16.count
                        )
                    )
                }
            }
        }
        return (result, tokens)
    }
}
