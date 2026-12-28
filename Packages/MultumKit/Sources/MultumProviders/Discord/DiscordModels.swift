import Foundation
import MultumCore

/// Utilities for Discord Snowflake IDs (64-bit integers with millisecond epoch 2015-01-01T00:00:00.000Z).
public enum DiscordSnowflake {
    /// Discord epoch in milliseconds since Unix epoch (January 1, 2015 00:00:00 UTC).
    public static let epochMilliseconds: UInt64 = 1_420_070_400_000

    /// Extracts the creation timestamp from a Discord snowflake string.
    public static func date(from snowflake: String) -> Date? {
        guard let value = UInt64(snowflake) else { return nil }
        let timestampMs = (value >> 22) &+ epochMilliseconds
        return Date(timeIntervalSince1970: TimeInterval(timestampMs) / 1000.0)
    }

    /// Generates a client-side snowflake string suitable for Discord `nonce` fields.
    public static func nonce(now: Date = Date()) -> String {
        let ms = UInt64(max(0, now.timeIntervalSince1970 * 1000.0))
        let delta = ms >= epochMilliseconds ? (ms - epochMilliseconds) : 0
        let random = UInt64.random(in: 0..<(1 << 22))
        return String((delta << 22) | random)
    }
}

/// Discord channel types from API v10 specification.
public enum DiscordChannelType: Int, Codable, Sendable {
    case guildText = 0
    case dm = 1
    case guildVoice = 2
    case groupDM = 3
    case guildCategory = 4
    case guildAnnouncement = 5
    case announcementThread = 10
    case publicThread = 11
    case privateThread = 12
    case guildStageVoice = 13
    case guildDirectory = 14
    case guildForum = 15
    case guildMedia = 16
}

public struct DiscordUser: Codable, Sendable, Equatable {
    public let id: String
    public let username: String
    public let globalName: String?
    public let discriminator: String?
    public let avatar: String?
    public let bot: Bool?

    enum CodingKeys: String, CodingKey {
        case id
        case username
        case globalName = "global_name"
        case discriminator
        case avatar
        case bot
    }

    public var displayName: String {
        if let globalName, !globalName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return globalName
        }
        return username
    }

    public var avatarURL: URL? {
        guard let avatar, !avatar.isEmpty else { return nil }
        let ext = avatar.hasPrefix("a_") ? "gif" : "png"
        return URL(string: "https://cdn.discordapp.com/avatars/\(id)/\(avatar).\(ext)?size=128")
    }
}

public struct DiscordChannel: Codable, Sendable, Equatable {
    public let id: String
    public let type: Int
    public let guildID: String?
    public let name: String?
    public let topic: String?
    public let lastMessageID: String?
    public let icon: String?
    public let recipients: [DiscordUser]?
    public let position: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case type
        case guildID = "guild_id"
        case name
        case topic
        case lastMessageID = "last_message_id"
        case icon
        case recipients
        case position
    }

    public var channelType: DiscordChannelType? {
        DiscordChannelType(rawValue: type)
    }

    public var isDM: Bool {
        type == DiscordChannelType.dm.rawValue
    }

    public var isGroupDM: Bool {
        type == DiscordChannelType.groupDM.rawValue
    }

    public var isTextReadable: Bool {
        switch type {
        case DiscordChannelType.dm.rawValue,
             DiscordChannelType.groupDM.rawValue,
             DiscordChannelType.guildText.rawValue,
             DiscordChannelType.guildAnnouncement.rawValue,
             DiscordChannelType.publicThread.rawValue,
             DiscordChannelType.privateThread.rawValue,
             DiscordChannelType.announcementThread.rawValue:
            return true
        default:
            return false
        }
    }

    public func resolvedTitle(guildName: String? = nil) -> String {
        if isDM {
            return recipients?.first?.displayName ?? name ?? id
        }
        if isGroupDM {
            if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return name
            }
            let names = (recipients ?? []).map(\.displayName)
            return names.isEmpty ? "Group DM" : names.joined(separator: ", ")
        }
        let base = (name?.isEmpty == false) ? "#\(name!)" : id
        if let guildName, !guildName.isEmpty {
            return "\(guildName) · \(base)"
        }
        return base
    }

    public var avatarURL: URL? {
        if isDM {
            return recipients?.first?.avatarURL
        }
        if isGroupDM, let icon, !icon.isEmpty {
            return URL(string: "https://cdn.discordapp.com/channel-icons/\(id)/\(icon).png?size=128")
        }
        return nil
    }
}

public struct DiscordGuild: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let icon: String?
}

public struct DiscordAttachment: Codable, Sendable, Equatable {
    public let id: String
    public let filename: String
    public let contentType: String?
    public let size: Int?
    public let url: String
    public let proxyURL: String?

    enum CodingKeys: String, CodingKey {
        case id
        case filename
        case contentType = "content_type"
        case size
        case url
        case proxyURL = "proxy_url"
    }

    public func toMessageAttachment() -> MessageAttachment {
        MessageAttachment(
            filename: filename,
            mimeType: contentType ?? "application/octet-stream",
            byteSize: Int64(size ?? 0),
            remotePayload: url
        )
    }
}

public struct DiscordMessageReference: Codable, Sendable, Equatable {
    public let messageID: String?
    public let channelID: String?
    public let guildID: String?

    enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case channelID = "channel_id"
        case guildID = "guild_id"
    }
}

public struct DiscordMessage: Codable, Sendable, Equatable {
    public let id: String
    public let channelID: String
    public let author: DiscordUser?
    public let content: String
    public let timestamp: String
    public let editedTimestamp: String?
    public let mentions: [DiscordUser]?
    public let attachments: [DiscordAttachment]?
    public let messageReference: DiscordMessageReference?
    public let type: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case channelID = "channel_id"
        case author
        case content
        case timestamp
        case editedTimestamp = "edited_timestamp"
        case mentions
        case attachments
        case messageReference = "message_reference"
        case type
    }

    public var parsedTimestamp: Date {
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(timestamp) {
            return date
        }
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(timestamp) {
            return date
        }
        return DiscordSnowflake.date(from: id) ?? Date()
    }
}

public struct DiscordAPIErrorBody: Codable, Sendable {
    public let message: String?
    public let code: Int?
    public let retryAfter: Double?

    enum CodingKeys: String, CodingKey {
        case message
        case code
        case retryAfter = "retry_after"
    }
}

/// Discord Gateway v10 opcodes.
public enum DiscordGatewayOpcode: Int, Sendable {
    case dispatch = 0
    case heartbeat = 1
    case identify = 2
    case presenceUpdate = 3
    case voiceStateUpdate = 4
    case resume = 6
    case reconnect = 7
    case requestGuildMembers = 8
    case invalidSession = 9
    case hello = 10
    case heartbeatAck = 11
}

/// Represents a decoded incoming Gateway event.
public enum DiscordGatewayEvent: Sendable {
    case ready(user: DiscordUser, sessionID: String, resumeURL: String?, privateChannels: [DiscordChannel])
    case messageCreate(DiscordMessage)
    case messageUpdate(channelID: String, messageID: String, content: String?)
    case messageDelete(channelID: String, messageID: String)
    case channelCreate(DiscordChannel)
    case channelUpdate(DiscordChannel)
    case channelDelete(channelID: String)
    case typingStart(channelID: String, userID: String)
    case reconnecting
    case disconnected(code: Int?, reason: String?)
}
