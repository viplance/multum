import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

private final class DiscordMockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [DiscordMockURLProtocol.self]
    return URLSession(configuration: config)
}

@Suite("DiscordProvider", .serialized)
struct DiscordProviderTests {
    @Test func snowflakeTimestampDecoding() {
        // Known Discord epoch snowflake "0" -> 2015-01-01T00:00:00.000Z
        let epochDate = DiscordSnowflake.date(from: "0")
        #expect(epochDate?.timeIntervalSince1970 == 1_420_070_400.0)

        let generated = DiscordSnowflake.nonce(now: Date(timeIntervalSince1970: 1_700_000_000.0))
        let decoded = DiscordSnowflake.date(from: generated)
        #expect(decoded != nil)
        #expect(abs((decoded?.timeIntervalSince1970 ?? 0) - 1_700_000_000.0) < 1.0)
    }

    @Test func superPropertiesHeaderIsValidBase64JSON() throws {
        let header = DiscordClient.superPropertiesHeader()
        let data = try #require(Data(base64Encoded: header))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["browser"] as? String == "Chrome")
        #expect(json["release_channel"] as? String == "stable")
    }

    @Test func registeredInProviderRegistry() {
        let registry = ProviderRegistry()
        ProviderBootstrap.registerAll(into: registry)
        let provider = registry.provider(for: .discord)
        #expect(provider != nil)
        #expect(provider?.descriptor.displayName == "Discord")
        #expect(provider?.descriptor.brandColorHex == "#5865F2")
    }

    @Test func authenticateAndSyncConversationsAndMessages() async throws {
        let session = makeMockSession()
        let client = DiscordClient(session: session, maxRateLimitRetries: 1)
        let provider = DiscordProvider(client: client)

        let account = Account(
            id: UUID(),
            providerID: .discord,
            displayName: "Discord Personal",
            accountIdentifier: ""
        )
        let credentials = AccountCredentials(secrets: ["token": "user-token-123", "include_guilds": "false"])

        DiscordMockURLProtocol.handler = { req in
            #expect(req.value(forHTTPHeaderField: "Authorization") == "user-token-123")
            let url = req.url!.absoluteString
            let body: String
            if url.hasSuffix("/users/@me") {
                body = #"{"id":"100","username":"alice","global_name":"Alice"}"#
            } else if url.hasSuffix("/users/@me/channels") {
                body = #"[{"id":"200","type":1,"last_message_id":"300","recipients":[{"id":"101","username":"bob","global_name":"Bob"}]}]"#
            } else if url.contains("/channels/200/messages") && req.httpMethod == "GET" {
                body = #"[{"id":"300","channel_id":"200","author":{"id":"101","username":"bob","global_name":"Bob"},"content":"Hello <@100>!","timestamp":"2026-01-01T12:00:00.000Z","mentions":[{"id":"100","username":"alice","global_name":"Alice"}],"attachments":[{"id":"400","filename":"pic.png","content_type":"image/png","size":1234,"url":"https://cdn.discordapp.com/attachments/200/400/pic.png"}]}]"#
            } else if url.contains("/channels/200/messages") && req.httpMethod == "POST" {
                body = #"{"id":"301","channel_id":"200","author":{"id":"100","username":"alice","global_name":"Alice"},"content":"Reply!","timestamp":"2026-01-01T12:01:00.000Z","message_reference":{"message_id":"300"}}"#
            } else {
                body = "{}"
            }
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data(body.utf8))
        }

        let auth = try await provider.authenticate(account: account, credentials: credentials)
        #expect(auth.isAuthenticated)
        #expect(auth.accountIdentifier == "100")

        let conversations = try await provider.syncConversations(account: account, credentials: credentials)
        #expect(conversations.count == 1)
        #expect(conversations[0].title == "Bob")
        #expect(conversations[0].isGroup == false)

        let messages = try await provider.syncMessages(account: account, conversation: conversations[0], credentials: AccountCredentials(secrets: auth.updatedSecrets))
        #expect(messages.count == 1)
        #expect(messages[0].body == "Hello @Alice!")
        #expect(messages[0].attachments.count == 1)
        #expect(messages[0].attachments[0].mimeType == "image/png")

        let sent = try await provider.sendMessage(
            account: account,
            conversation: conversations[0],
            body: "Reply!",
            replyTo: messages[0],
            subject: nil,
            credentials: AccountCredentials(secrets: auth.updatedSecrets)
        )
        #expect(sent.isOutgoing)
        #expect(sent.remoteID == "301")
        #expect(sent.replyToMessageID == "300")
    }

    @Test func gatewayDispatchEventParsing() {
        let messageDict: [String: Any] = [
            "id": "500",
            "channel_id": "200",
            "author": ["id": "101", "username": "bob", "global_name": "Bob"],
            "content": "Live message",
            "timestamp": "2026-01-01T12:05:00.000Z"
        ]
        let event = DiscordGateway.parseDispatchEvent(name: "MESSAGE_CREATE", data: messageDict)
        if case let .messageCreate(msg) = event {
            #expect(msg.id == "500")
            #expect(msg.content == "Live message")
        } else {
            Issue.record("Expected messageCreate event")
        }
    }
}
