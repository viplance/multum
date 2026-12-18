import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

private final class SavedEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [(UUID, [Message])] = []
    func record(_ id: UUID, _ messages: [Message]) { lock.withLock { events.append((id, messages)) } }
    var count: Int { lock.withLock { events.count } }
    var freshCount: Int { lock.withLock { events.reduce(0) { $0 + $1.1.count } } }
}

@Suite("Teams background updates")
struct TeamsBackgroundSyncTests {
    func inbox(_ account: Account, body: String = "Hello", reaction: Bool = false) throws -> TeamsInboxSnapshot {
        let properties: [String: Any] = reaction
            ? ["emotions": [["key": "like", "users": [["mri": "8:orgid:peer", "time": 1734250150000.0]]]]] : ["emotions": []]
        let data = try JSONSerialization.data(withJSONObject: ["conversations": [[
            "id": "19:chat@thread.v2", "threadProperties": ["topic": "Team"],
            "lastMessage": ["id": "100", "from": "8:orgid:peer", "content": body,
                            "originalarrivaltime": "2026-12-15T10:00:00.000Z", "properties": properties]
        ]]])
        return try TeamsChatServiceClient.parseInbox(data, accountID: account.id, selfMRI: "8:orgid:me")
    }

    @Test("Unopened chats receive messages, reaction changes and removals without duplicate notifications")
    func unopenedChat() async throws {
        let store = try SQLiteStore()
        let account = Account(providerID: .teams, displayName: "Work", accountIdentifier: "me")
        try await store.upsertAccount(account)
        let events = SavedEvents()
        let receiver = TeamsBackgroundSync(account: account, store: store, onSaved: { events.record($0, $1) })
        try await receiver.apply(inbox(account), selfMRI: "8:orgid:me")
        let conversation = try #require(await store.fetchConversations(accountID: account.id).first)
        #expect(conversation.lastMessagePreview.contains("Hello"))
        #expect(events.freshCount == 1)
        let message = try #require(await store.fetchMessages(conversationID: conversation.id).last)
        try await receiver.apply(inbox(account, reaction: true), selfMRI: "8:orgid:me")
        let reacted = try #require(await store.fetchMessages(conversationID: conversation.id).last)
        #expect(reacted.id == message.id)
        #expect(reacted.reactions.map(\.emoji) == ["👍"])
        #expect(events.freshCount == 1)
        let changedCount = events.count
        try await receiver.apply(inbox(account, reaction: true), selfMRI: "8:orgid:me")
        #expect(events.count == changedCount)
        try await receiver.apply(inbox(account), selfMRI: "8:orgid:me")
        #expect(try await store.fetchMessages(conversationID: conversation.id).last?.reactions.isEmpty == true)
        #expect(events.count > changedCount)
    }

    @Test("Presence changes keep account boundaries and do not require a selected conversation")
    func presenceIsolation() async throws {
        let store = try SQLiteStore()
        let first = Account(providerID: .teams, displayName: "Work", accountIdentifier: "first")
        let second = Account(providerID: .teams, displayName: "Personal", accountIdentifier: "second")
        for account in [first, second] {
            try await store.upsertAccount(account)
            try await store.upsertConversation(Conversation(accountID: account.id, providerID: .teams, remoteID: "same", title: "Peer"))
        }
        let events = SavedEvents()
        let receiver = TeamsBackgroundSync(account: first, store: store, onSaved: { events.record($0, $1) })
        let snapshot = TeamsInboxSnapshot(conversations: [], lastMessages: [:], peerMRIs: ["same": "8:orgid:peer"])
        try await receiver.apply(snapshot, selfMRI: nil)
        try await receiver.applyPresences(["8:ORGID:PEER": .busy])
        #expect(try await store.fetchConversations(accountID: first.id).first?.presence == .busy)
        #expect(try await store.fetchConversations(accountID: second.id).first?.presence == .unknown)
        #expect(events.count == 1)
        try await receiver.applyPresences([:])
        #expect(try await store.fetchConversations(accountID: first.id).first?.presence == .busy)
    }

    @Test("Trouter acknowledges requests before synchronization and restricts token destinations")
    func pushProtocol() throws {
        let packet = "3:::{\"id\":42,\"method\":\"POST\",\"headers\":{\"ms-cv\":\"cv\",\"trouter-request\":\"trace\"},\"body\":\"opaque\"}"
        let response = try TeamsTrouter.acknowledgement(packet)
        let ack = try #require(response)
        let body = try #require(JSONSerialization.jsonObject(with: Data(ack.dropFirst(4).utf8)) as? [String: Any])
        #expect(body["status"] as? Int == 200)
        #expect((body["headers"] as? [String: String])?["MS-CV"] == "cv.0")
        #expect(try TeamsTrouter.acknowledgement("3:::{\"status\":200}") == nil)
        #expect(TeamsTrouter.trusted(URL(string: "wss://host.trouter.teams.microsoft.com/")!))
        #expect(!TeamsTrouter.trusted(URL(string: "wss://trouter.teams.microsoft.com.example.org/")!))
    }
}
