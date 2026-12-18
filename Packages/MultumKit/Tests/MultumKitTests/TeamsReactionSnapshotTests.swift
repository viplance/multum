import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

@Suite("Teams reaction snapshot authority")
struct TeamsReactionSnapshotTests {
    func snapshot(account: Account, conversation: Conversation, emotions: Any? = nil) throws -> Message {
        var properties: [String: Any] = [:]
        if let emotions { properties["emotions"] = emotions }
        let data = try JSONSerialization.data(withJSONObject: ["messages": [[
            "id": "100", "from": "8:orgid:peer", "content": "наш",
            "originalarrivaltime": "2026-12-18T10:00:00.000Z", "properties": properties
        ]]])
        return try #require(TeamsChatServiceClient.parseMessagesJSON(data, conversation: conversation,
            account: account, selfMRI: "8:orgid:me").first)
    }

    var like: [[String: Any]] { [["key": "like", "users": [["mri": "8:orgid:peer"]]]] }

    @Test("Alternating inbox/history writes never erase a like when emotions are omitted; explicit empty clears it")
    func alternatingWrites() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("reactions.sqlite").path
        let writer = try SQLiteStore(path: path)
        let reader = try SQLiteStore(path: path, readOnly: true)
        let account = Account(providerID: .teams, displayName: "Test", accountIdentifier: "me")
        let conversation = Conversation(accountID: account.id, providerID: .teams, remoteID: "chat", title: "Chat")
        try await writer.upsertAccount(account)
        try await writer.upsertConversation(conversation)
        let full = try snapshot(account: account, conversation: conversation, emotions: like)
        let partial = try snapshot(account: account, conversation: conversation)
        #expect(full.reactionsAreAuthoritative == true)
        #expect(partial.reactionsAreAuthoritative == false)
        try await writer.upsertMessages([full])
        let id = try #require(await reader.fetchMessages(conversationID: conversation.id).first?.id)
        for _ in 0..<5 {
            for update in [partial, full] {
                try await writer.upsertMessages([update])
                let saved = try #require(await reader.fetchMessages(conversationID: conversation.id).first)
                #expect(saved.id == id)
                #expect(saved.reactions.map(\.emoji) == ["👍"])
            }
        }
        // Invalid or null fields are also partial; they are not deletion events.
        for emotions: Any in [NSNull(), "invalid"] {
            try await writer.upsertMessages([snapshot(account: account, conversation: conversation, emotions: emotions)])
            #expect(try await reader.fetchMessages(conversationID: conversation.id).first?.reactions.count == 1)
        }
        let removed = try snapshot(account: account, conversation: conversation, emotions: [])
        #expect(removed.reactionsAreAuthoritative == true)
        try await writer.upsertMessages([removed])
        #expect(try await reader.fetchMessages(conversationID: conversation.id).first?.reactions.isEmpty == true)
    }

    @Test("Concurrent partial snapshots cannot undo a complete reaction update")
    func concurrentSnapshots() async throws {
        let store = try SQLiteStore()
        let account = Account(providerID: .teams, displayName: "Test", accountIdentifier: "me")
        let conversation = Conversation(accountID: account.id, providerID: .teams, remoteID: "chat", title: "Chat")
        try await store.upsertAccount(account)
        try await store.upsertConversation(conversation)
        let full = try snapshot(account: account, conversation: conversation, emotions: like)
        let partial = try snapshot(account: account, conversation: conversation)
        try await withThrowingTaskGroup(of: Void.self) { tasks in
            for index in 0..<20 {
                tasks.addTask { try await store.upsertMessages([index == 10 ? full : partial]) }
            }
            try await tasks.waitForAll()
        }
        #expect(try await store.fetchMessages(conversationID: conversation.id).first?.reactions.map(\.emoji) == ["👍"])
    }

    @Test("Repeated reactions without a server timestamp have stable identity")
    func stableTimestamp() throws {
        let account = Account(providerID: .teams, displayName: "Test", accountIdentifier: "me")
        let conversation = Conversation(accountID: account.id, providerID: .teams, remoteID: "chat", title: "Chat")
        let first = try snapshot(account: account, conversation: conversation, emotions: like)
        let encoded = String(decoding: try JSONSerialization.data(withJSONObject: like), as: UTF8.self)
        let second = try snapshot(account: account, conversation: conversation, emotions: encoded)
        #expect(first.reactions == second.reactions)
        #expect(second.reactionsAreAuthoritative == true)
        // Old serialized messages remain decodable after adding optional transport metadata.
        let data = try JSONEncoder().encode(first)
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "reactionsAreAuthoritative")
        let oldData = try JSONSerialization.data(withJSONObject: json)
        #expect(try JSONDecoder().decode(Message.self, from: oldData).reactionsAreAuthoritative == nil)
    }
}
