import Foundation
import Testing
import CryptoKit
import MultumCore
@testable import MultumProviders

@Suite("BiP native protocol")
struct BiPNativeTests {
    private let own = "905551234567@tims.turkcell.com.tr"
    private let peer = "905559876543@tims.turkcell.com.tr"

    private var account: Account {
        Account(providerID: .bipNative, displayName: "BiP test", accountIdentifier: "905551234567")
    }

    @Test func registeredSeparatelyFromWeb() {
        let registry = ProviderRegistry()
        ProviderBootstrap.registerAll(into: registry)
        #expect(registry.provider(for: .bipNative) is any LocalClientProvider)
        #expect(!(registry.provider(for: .bip) is any LocalClientProvider))
        let descriptor = BiPNativeProvider().descriptor
        #expect(!descriptor.capabilities.contains(.attachments))
        #expect(!descriptor.capabilities.contains(.audioCalls))
    }

    @Test func stanzaRoundTripAndNamespaces() throws {
        let original = BiPXML(name: "message", attributes: ["xmlns": BiPWire.client, "id": "a<&\""],
            children: [BiPXML(name: "body", text: "Привет <hello> & 'world'"),
                BiPXML(name: "received", attributes: ["xmlns": BiPWire.receipts, "id": "1"])])
        let parsed = try BiPXML.parse(original.xml)
        #expect(parsed.attributes["id"] == "a<&\"")
        #expect(parsed.child("body")?.text == "Привет <hello> & 'world'")
        #expect(parsed.child("received", namespace: BiPWire.receipts)?.attributes["id"] == "1")
        let prefixed = try BiPXML.parse("<stream:features xmlns:stream='http://etherx.jabber.org/streams'><bind xmlns='urn:ietf:params:xml:ns:xmpp-bind'/></stream:features>")
        #expect(prefixed.name == "features")
        #expect(prefixed.child("bind") != nil)
    }

    @Test func rejectsMalformedAndExternalEntityXML() {
        for xml in ["<message>", "<!DOCTYPE message [<!ENTITY e SYSTEM 'file:///etc/passwd'>]><message>&e;</message>",
                    String(repeating: "<x>", count: 65) + String(repeating: "</x>", count: 65)] {
            #expect(throws: (any Error).self) { try BiPXML.parse(xml) }
        }
    }

    @Test(arguments: [false, true]) func tunnelInteroperatesWithIndependentNodeCryptoVector(ticker: Bool) throws {
        // Fixed synthetic identities. Expected bytes were generated with Node's OpenSSL APIs,
        // independently of the Swift implementation; these are not real account credentials.
        var cipher = try BiPTunnelCipher(identityPrivateKey: Data(repeating: 1, count: 32),
            ephemeralPrivateKey: Data(repeating: 2, count: 32))
        try cipher.establish(username: "905551234567",
            mobileIdentity: Data(base64Encoded: "Xf7dO2vUf2+ijuFdlp1bsOpTd01Ii9r53xxuASSz7yI=")!,
            mobileEphemeral: Data(base64Encoded: "rAGyIJ6GNU+4UyN7XeD0+rE8f8v0M6YcAZNpYX/s8Qs=")!, ticker: ticker)
        let plain = Data("Multum interoperability test".utf8)
        let sealed = try cipher.seal(plain, nonce: ticker ? Data(repeating: 5, count: 32) : nil)
        let expectedData = ticker
            ? "BQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQV2FiFghgdSnhck2PgTNtrBfwMItkZ5DAgTzzNuLI4uRQ=="
            : "gBbM1N3ORJD8JhLrWRQHslyssGvd3aS4enQ+8l581cU="
        let expectedTag = ticker ? "9AwN+uxDCcOXxEswBinvyqhLm6YXKgTilogaqhFFVcI=" : "062rZlUqElB0j/ziq/OHhD0/gxmWPimxvXTgc9pzzBM="
        #expect(sealed.data == expectedData)
        #expect(sealed.signature == expectedTag)
        #expect(try cipher.open(data: expectedData, signature: expectedTag) == plain)
        #expect(throws: (any Error).self) {
            try cipher.open(data: expectedData, signature: Data(repeating: 0, count: 32).base64EncodedString())
        }
    }

    @Test func tunnelRequiresAuthenticatedHandshake() throws {
        let cipher = try BiPTunnelCipher(identityPrivateKey: Data(repeating: 1, count: 32))
        #expect(throws: (any Error).self) { try cipher.seal(Data("hello".utf8)) }
        #expect(throws: (any Error).self) { try cipher.open(data: "", signature: "") }
    }

    @Test func nativeCredentialsRejectLegacySnapshotsAndForeignEndpoints() throws {
        #expect(throws: (any Error).self) { try BiPNativeCredentials(credentials: .empty) }
        let identity = Curve25519.KeyAgreement.PrivateKey()
        let sample: [String: Any] = ["version": 1, "token": "test-token", "username": "905551234567",
            "fingerprint": "test-fingerprint", "identityPrivateKey": identity.rawRepresentation.base64EncodedString(),
            "identityPublicKey": identity.publicKey.rawRepresentation.base64EncodedString(),
            "mobileIdentityKey": identity.publicKey.rawRepresentation.base64EncodedString(),
            "socketURL": "wss://web.bip.com/web/ws/", "tickerEncryption": true]
        func credentials(_ fields: [String: Any]) throws -> AccountCredentials {
            AccountCredentials(cookies: [BiPNativeSignIn.snapshotKey: String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)])
        }
        #expect(try BiPNativeCredentials(credentials: credentials(sample)).jid == own)
        for endpoint in ["ws://web.bip.com/web/ws/", "wss://example.com/web/ws/", "wss://web.bip.com:8443/web/ws/", "wss://web.bip.com/other"] {
            var fields = sample
            fields["socketURL"] = endpoint
            #expect(throws: (any Error).self) { try BiPNativeCredentials(credentials: credentials(fields)) }
        }
    }

    @Test func parsesChatPagesAndBase64History() throws {
        let account = account
        let xml = "<message xmlns='jabber:client' id='incoming-1' from='\(peer)' to='\(own)' type='chat'><body>Hello &amp; Привет</body><sentTime xmlns='\(BiPWire.extensions)'>1700000000000</sentTime></message>"
        let encoded = Data(xml.utf8).base64EncodedString()
        let list: [String: Any] = ["list": [["jid": peer, "subject": "Friend", "badge": "2", "message": encoded]],
            "pinnedList": [["jid": peer, "subject": "Friend", "badge": 2, "pinnedTime": "1", "message": encoded]],
            "hasmore": true, "timestamp_down": 1700000000000]
        let page = try BiPNativeModels.chatPage(JSONSerialization.data(withJSONObject: list), account: account, ownJID: own)
        #expect(page.conversations.count == 1)
        let chat = try #require(page.conversations.first)
        #expect(chat.isPinned)
        #expect(chat.unreadCount == 2)
        #expect(chat.lastMessagePreview == "Hello & Привет")
        #expect(page.cursor == "1700000000000")
        let history: [String: Any] = ["jid": peer, "messages": Data("<messages>\(xml)</messages>".utf8).base64EncodedString()]
        let messages = try BiPNativeModels.history(JSONSerialization.data(withJSONObject: history), account: account, conversation: chat, ownJID: own)
        #expect(messages.count == 1)
        #expect(messages.first?.remoteID == "incoming-1")
        #expect(messages.first?.isOutgoing == false)
        #expect(messages.first?.body == "Hello & Привет")
    }

    @Test func rejectsCrossChatHistoryAndMalformedPayloads() throws {
        let account = account
        let conversation = Conversation(accountID: account.id, providerID: .bipNative, remoteID: peer, title: "Peer")
        for response: [String: Any] in [["jid": "other@example.com", "messages": ""], ["jid": peer, "messages": "not-base64"],
                                       ["error": ["errorcode": "123"]], ["jid": peer]] {
            let data = try JSONSerialization.data(withJSONObject: response)
            #expect(throws: (any Error).self) {
                try BiPNativeModels.history(data, account: account, conversation: conversation, ownJID: own)
            }
        }
    }

    @Test func outgoingMessageEscapesTextAndValidatesReplies() throws {
        let account = account
        let conversation = Conversation(accountID: account.id, providerID: .bipNative, remoteID: peer, title: "Peer")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let xml = try BiPNativeModels.outgoing(id: "out-1", ownJID: own, conversation: conversation,
            text: "<hello> & world", replyTo: nil, date: date)
        let decoded = try BiPXML.parse(xml.xml)
        #expect(decoded.child("body")?.text == "<hello> & world")
        #expect(decoded.child("request", namespace: BiPWire.receipts) != nil)
        let message = try BiPNativeModels.message(decoded, account: account, conversation: conversation, ownJID: own)
        #expect(message.isOutgoing)
        #expect(message.timestamp == date)
        let other = Conversation(accountID: UUID(), providerID: .bipNative, remoteID: peer, title: "Other")
        let reply = Message(conversationID: other.id, accountID: other.accountID, providerID: .bipNative,
            remoteID: "foreign", senderID: peer, senderName: "Other", body: "text", timestamp: date, isOutgoing: false)
        #expect(throws: (any Error).self) {
            try BiPNativeModels.outgoing(id: "out-2", ownJID: own, conversation: conversation, text: "reply", replyTo: reply, date: date)
        }
    }

    @Test func socketWaitersCancelAndCloseWithoutHanging() async throws {
        let socket = BiPWebSocket(session: URLSession(configuration: .ephemeral))
        let waiting = Task { try await socket.receive(timeout: .seconds(5)) { $0.name == "message" } }
        waiting.cancel()
        do { _ = try await waiting.value; Issue.record("Cancelled receive returned a stanza") } catch is CancellationError {} catch { Issue.record("Unexpected cancellation error: \(error)") }
        let closing = Task { try await socket.receive(timeout: .seconds(5)) { $0.name == "message" } }
        await socket.close()
        do { _ = try await closing.value; Issue.record("Closed socket returned a stanza") } catch {}
    }
}
