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

private actor RecentTeamsHistory {
    var count = 0
    var reaction = true
    func load(_ conversation: Conversation, account: Account) throws -> [Message] {
        count += 1
        let emotions: [[String: Any]] = reaction ? [["key": "like", "users": [["mri": "8:orgid:peer"]]]] : []
        let rows: [[String: Any]] = [
            ["id": "99", "from": "8:orgid:me", "content": "Earlier message", "originalarrivaltime": "2026-12-15T09:59:00.000Z", "properties": ["emotions": emotions]],
            ["id": "100", "from": "8:orgid:peer", "content": "Hello", "originalarrivaltime": "2026-12-15T10:00:00.000Z", "properties": ["emotions": []]]
        ]
        return TeamsChatServiceClient.parseMessagesJSON(try JSONSerialization.data(withJSONObject: ["messages": rows]), conversation: conversation, account: account, selfMRI: "8:orgid:me")
    }
    func removeReaction() { reaction = false }
}

private actor PausedTeamsHistory {
    private var started = false
    private var released = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var finishWaiter: CheckedContinuation<Void, Never>?
    var count = 0
    func load() async -> [Message] {
        count += 1
        started = true
        startWaiter?.resume(); startWaiter = nil
        if !released { await withCheckedContinuation { finishWaiter = $0 } }
        return []
    }
    func waitUntilStarted() async {
        if !started { await withCheckedContinuation { startWaiter = $0 } }
    }
    func release() {
        released = true
        finishWaiter?.resume(); finishWaiter = nil
    }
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

    @Test("An unread signal preloads reactions on older messages while the latest preview stays unchanged")
    func preloadsUnreadHistory() async throws {
        let store = try SQLiteStore()
        let account = Account(providerID: .teams, displayName: "Work", accountIdentifier: "me")
        try await store.upsertAccount(account)
        let history = RecentTeamsHistory(), events = SavedEvents()
        let receiver = TeamsBackgroundSync(account: account, store: store, fetchHistory: { conversation in
            try await history.load(conversation, account: account)
        }, onSaved: { events.record($0, $1) })
        let initial = try inbox(account)
        try await receiver.apply(initial, selfMRI: "8:orgid:me")
        var conversation = try #require(await store.fetchConversations(accountID: account.id).first)
        // Older history is present before the reaction arrives.
        let old = try await history.load(conversation, account: account)
        try await store.upsertMessages(old.map { $0.updatingReactions([]) })
        let before = await history.count
        conversation.unreadCount = 1
        let unread = TeamsInboxSnapshot(conversations: [conversation], lastMessages: initial.lastMessages, peerMRIs: [:], activities: initial.activities)
        try await receiver.apply(unread, selfMRI: "8:orgid:me")
        await receiver.waitForHistoryUpdates()
        let loaded = try await store.fetchMessages(conversationID: conversation.id)
        #expect(loaded.first(where: { $0.remoteID == "99" })?.reactions.map(\.emoji) == ["👍"])
        #expect(loaded.last?.remoteID == "100")
        #expect(await history.count == before + 1)
        let fresh = events.freshCount
        try await receiver.apply(unread, selfMRI: "8:orgid:me")
        await receiver.waitForHistoryUpdates()
        #expect(await history.count == before + 1)
        // A targeted push also handles a removal without a new message or unread transition.
        await history.removeReaction()
        await receiver.refreshConversations(remoteIDs: [conversation.remoteID, "19:unknown@thread.v2"])
        await receiver.waitForHistoryUpdates()
        #expect(await history.count == before + 2)
        #expect(try await store.fetchMessages(conversationID: conversation.id).first(where: { $0.remoteID == "99" })?.reactions.isEmpty == true)
        #expect(events.freshCount == fresh)
    }

    @Test("A push burst coalesces per chat and keeps a follow-up for events received during a request")
    func coalescesPushBurst() async throws {
        let store = try SQLiteStore()
        let account = Account(providerID: .teams, displayName: "Work", accountIdentifier: "me")
        try await store.upsertAccount(account)
        let paused = PausedTeamsHistory()
        let receiver = TeamsBackgroundSync(account: account, store: store, fetchHistory: { _ in await paused.load() }, onSaved: { _, _ in })
        try await receiver.apply(inbox(account), selfMRI: "8:orgid:me")
        let conversation = try #require(await store.fetchConversations(accountID: account.id).first)
        await receiver.refreshConversations(remoteIDs: [conversation.remoteID])
        await paused.waitUntilStarted()
        for _ in 0..<10 { await receiver.refreshConversations(remoteIDs: [conversation.remoteID]) }
        #expect(await paused.count == 1)
        await paused.release()
        await receiver.waitForHistoryUpdates()
        #expect(await paused.count == 2)
    }

    @Test("Push hints locate only structured conversation IDs, including encoded resource links")
    func pushConversationHints() throws {
        let payload: [String: Any] = ["resource": ["conversationLink": "https://host/v1/users/ME/conversations/19%3Achat%40thread.v2/messages/99", "sender": "8:orgid:peer"]]
        let data = try JSONSerialization.data(withJSONObject: ["id": 42, "method": "POST", "body": String(decoding: JSONSerialization.data(withJSONObject: payload), as: UTF8.self)])
        let packet = "3:::" + String(decoding: data, as: UTF8.self)
        #expect(TeamsTrouter.changedConversationIDs(packet) == ["19:chat@thread.v2"])
        #expect(TeamsTrouter.changedConversationIDs("3:::{\"body\":{\"conversationId\":\"19:group@thread.v2\"}}") == ["19:group@thread.v2"])
        #expect(TeamsTrouter.changedConversationIDs("3:::{\"body\":\"opaque\"}").isEmpty)
        #expect(TeamsTrouter.changedConversationIDs("2::").isEmpty)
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
