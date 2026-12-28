import Foundation
import MultumCore

/// Direct HTTP REST client for Discord API v10 (`https://discord.com/api/v10`).
///
/// Designed for personal user accounts using the same REST contract and headers
/// as the Discord web client, with automatic HTTP 429 rate-limit backoff.
public struct DiscordClient: Sendable {
    public static let defaultBaseURL = URL(string: "https://discord.com/api/v10")!
    public static let defaultUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    public let baseURL: URL
    public let session: URLSession
    public let maxRateLimitRetries: Int

    public init(
        baseURL: URL = DiscordClient.defaultBaseURL,
        session: URLSession = .shared,
        maxRateLimitRetries: Int = 2
    ) {
        self.baseURL = baseURL
        self.session = session
        self.maxRateLimitRetries = maxRateLimitRetries
    }

    // MARK: - User & Channels

    public func currentUser(token: String) async throws -> DiscordUser {
        let data = try await request(method: "GET", path: "users/@me", token: token)
        return try decode(DiscordUser.self, from: data)
    }

    public func dmChannels(token: String) async throws -> [DiscordChannel] {
        let data = try await request(method: "GET", path: "users/@me/channels", token: token)
        return try decode([DiscordChannel].self, from: data)
    }

    public func guilds(token: String) async throws -> [DiscordGuild] {
        let data = try await request(method: "GET", path: "users/@me/guilds", token: token)
        return try decode([DiscordGuild].self, from: data)
    }

    public func guildChannels(guildID: String, token: String) async throws -> [DiscordChannel] {
        let data = try await request(method: "GET", path: "guilds/\(guildID)/channels", token: token)
        return try decode([DiscordChannel].self, from: data)
    }

    public func openDM(recipientID: String, token: String) async throws -> DiscordChannel {
        let body = try JSONSerialization.data(withJSONObject: ["recipient_id": recipientID])
        let data = try await request(method: "POST", path: "users/@me/channels", body: body, token: token)
        return try decode(DiscordChannel.self, from: data)
    }

    // MARK: - Messages

    public func messages(
        channelID: String,
        limit: Int = 50,
        before: String? = nil,
        after: String? = nil,
        token: String
    ) async throws -> [DiscordMessage] {
        var query = [URLQueryItem(name: "limit", value: String(min(max(limit, 1), 100)))]
        if let before, !before.isEmpty {
            query.append(URLQueryItem(name: "before", value: before))
        }
        if let after, !after.isEmpty {
            query.append(URLQueryItem(name: "after", value: after))
        }
        let data = try await request(
            method: "GET",
            path: "channels/\(channelID)/messages",
            query: query,
            token: token
        )
        return try decode([DiscordMessage].self, from: data)
    }

    public func sendMessage(
        channelID: String,
        content: String,
        replyToMessageID: String? = nil,
        token: String
    ) async throws -> DiscordMessage {
        var payload: [String: Any] = [
            "content": content,
            "nonce": DiscordSnowflake.nonce(),
            "tts": false
        ]
        if let replyToMessageID, !replyToMessageID.isEmpty {
            payload["message_reference"] = [
                "channel_id": channelID,
                "message_id": replyToMessageID
            ]
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let data = try await request(
            method: "POST",
            path: "channels/\(channelID)/messages",
            body: body,
            token: token
        )
        return try decode(DiscordMessage.self, from: data)
    }

    public func uploadAttachment(
        channelID: String,
        fileURL: URL,
        caption: String,
        replyToMessageID: String? = nil,
        token: String
    ) async throws -> DiscordMessage {
        let fileData = try Data(contentsOf: fileURL)
        let fileName = fileURL.lastPathComponent
        let boundary = "MultumDiscordBoundary-\(UUID().uuidString)"
        var body = Data()

        var payload: [String: Any] = [
            "content": caption,
            "nonce": DiscordSnowflake.nonce()
        ]
        if let replyToMessageID, !replyToMessageID.isEmpty {
            payload["message_reference"] = [
                "channel_id": channelID,
                "message_id": replyToMessageID
            ]
        }
        let jsonData = try JSONSerialization.data(withJSONObject: payload)

        func appendString(_ string: String) {
            if let data = string.data(using: .utf8) {
                body.append(data)
            }
        }

        appendString("--\(boundary)\r\n")
        appendString("Content-Disposition: form-data; name=\"payload_json\"\r\n")
        appendString("Content-Type: application/json\r\n\r\n")
        body.append(jsonData)
        appendString("\r\n")

        appendString("--\(boundary)\r\n")
        appendString("Content-Disposition: form-data; name=\"files[0]\"; filename=\"\(fileName)\"\r\n")
        appendString("Content-Type: application/octet-stream\r\n\r\n")
        body.append(fileData)
        appendString("\r\n--\(boundary)--\r\n")

        let data = try await request(
            method: "POST",
            path: "channels/\(channelID)/messages",
            body: body,
            contentType: "multipart/form-data; boundary=\(boundary)",
            token: token
        )
        return try decode(DiscordMessage.self, from: data)
    }

    public func editMessage(
        channelID: String,
        messageID: String,
        content: String,
        token: String
    ) async throws -> DiscordMessage {
        let body = try JSONSerialization.data(withJSONObject: ["content": content])
        let data = try await request(
            method: "PATCH",
            path: "channels/\(channelID)/messages/\(messageID)",
            body: body,
            token: token
        )
        return try decode(DiscordMessage.self, from: data)
    }

    public func deleteMessage(
        channelID: String,
        messageID: String,
        token: String
    ) async throws {
        _ = try await request(
            method: "DELETE",
            path: "channels/\(channelID)/messages/\(messageID)",
            token: token
        )
    }

    // MARK: - Read State, Typing & Reactions

    public func acknowledgeMessage(
        channelID: String,
        messageID: String,
        token: String
    ) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["manual": false])
        _ = try await request(
            method: "POST",
            path: "channels/\(channelID)/messages/\(messageID)/ack",
            body: body,
            token: token
        )
    }

    public func sendTyping(channelID: String, token: String) async throws {
        _ = try await request(
            method: "POST",
            path: "channels/\(channelID)/typing",
            token: token
        )
    }

    public func addReaction(
        channelID: String,
        messageID: String,
        emoji: String,
        token: String
    ) async throws {
        let encoded = emoji.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? emoji
        _ = try await request(
            method: "PUT",
            path: "channels/\(channelID)/messages/\(messageID)/reactions/\(encoded)/@me",
            token: token
        )
    }

    public func removeReaction(
        channelID: String,
        messageID: String,
        emoji: String,
        token: String
    ) async throws {
        let encoded = emoji.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? emoji
        _ = try await request(
            method: "DELETE",
            path: "channels/\(channelID)/messages/\(messageID)/reactions/\(encoded)/@me",
            token: token
        )
    }

    // MARK: - Client Properties Header

    /// Encodes the standard Discord web client `X-Super-Properties` header.
    public static func superPropertiesHeader() -> String {
        let props: [String: Any] = [
            "os": "Mac OS X",
            "browser": "Chrome",
            "device": "",
            "system_locale": Locale.current.identifier.replacingOccurrences(of: "_", with: "-"),
            "browser_user_agent": defaultUserAgent,
            "browser_version": "131.0.0.0",
            "os_version": "10.15.7",
            "release_channel": "stable",
            "client_build_number": 350_000
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: props) else {
            return ""
        }
        return data.base64EncodedString()
    }

    // MARK: - Internal Request Handling

    private func request(
        method: String,
        path: String,
        query: [URLQueryItem] = [],
        body: Data? = nil,
        contentType: String = "application/json",
        token: String,
        attempt: Int = 0
    ) async throws -> Data {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if !query.isEmpty {
            components?.queryItems = query
        }
        guard let url = components?.url else {
            throw ProviderError.networkFailure("Invalid Discord API URL for path: \(path)")
        }

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(token, forHTTPHeaderField: "Authorization")
        req.setValue(Self.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(Self.superPropertiesHeader(), forHTTPHeaderField: "X-Super-Properties")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.httpBody = body
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw ProviderError.networkFailure("Discord API returned a non-HTTP response.")
        }

        switch http.statusCode {
        case 200...299:
            return data
        case 401:
            throw ProviderError.authenticationFailed("Discord token is invalid or expired (HTTP 401).")
        case 403:
            let message = parseErrorMessage(from: data) ?? "Access forbidden"
            throw ProviderError.authenticationFailed("Discord API forbidden (HTTP 403): \(message)")
        case 429:
            let retryAfter = parseRetryAfter(data: data, response: http)
            if attempt < maxRateLimitRetries {
                let clamped = min(max(retryAfter, 0.2), 10.0)
                try await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
                return try await request(
                    method: method,
                    path: path,
                    query: query,
                    body: body,
                    contentType: contentType,
                    token: token,
                    attempt: attempt + 1
                )
            }
            throw ProviderError.networkFailure("Discord API rate limited (HTTP 429). Retry after \(String(format: "%.1f", retryAfter))s.")
        default:
            let message = parseErrorMessage(from: data) ?? "HTTP \(http.statusCode)"
            throw ProviderError.networkFailure("Discord API error (\(http.statusCode)): \(message)")
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw ProviderError.networkFailure("Failed to decode Discord response: \(error.localizedDescription)")
        }
    }

    private func parseErrorMessage(from data: Data) -> String? {
        try? JSONDecoder().decode(DiscordAPIErrorBody.self, from: data).message
    }

    private func parseRetryAfter(data: Data, response: HTTPURLResponse) -> TimeInterval {
        if let body = try? JSONDecoder().decode(DiscordAPIErrorBody.self, from: data),
           let retry = body.retryAfter {
            return retry
        }
        if let header = response.value(forHTTPHeaderField: "Retry-After"),
           let value = Double(header) {
            return value
        }
        return 1.0
    }
}
