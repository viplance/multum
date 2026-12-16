import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

private final class LiveSaveRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [Int] = []
    func saved(_ count: Int) { lock.lock(); defer { lock.unlock() }; counts.append(count) }
    func values() -> [Int] { lock.lock(); defer { lock.unlock() }; return counts }
}

@Suite("Messenger live message persistence")
struct FacebookIncomingMessagesTests {
    private let chatJSON = #"{"remoteID":"fb:999","title":"Peer","isGroup":false,"unreadCount":1,"lastMessageTimestamp":1700000000,"lastMessagePreview":"New message","avatarURL":""}"#
    private let messageJSON = #"[{"remoteID":"new-message","conversationRemoteID":"fb:999","senderID":"456","senderName":"Peer","body":"New message","timestamp":1700000000,"isOutgoing":false,"deliveryStatus":"sent","attachments":[]}]"#

    @Test("New messages are committed without selecting a chat or providing history keys")
    func immediatePersistenceAndDeduplication() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let account = Account(providerID: .facebook, displayName: "Personal", accountIdentifier: "me")
        try await store.upsertAccount(account)
        let existing = Conversation(accountID: account.id, providerID: .facebook, remoteID: "fb:999", title: "Original Contact", isPinned: true, isArchived: true)
        try await store.upsertConversation(existing)
        let recorder = LiveSaveRecorder()
        let incoming = FacebookIncomingMessageStore(account: account, store: store) { _, fresh in recorder.saved(fresh.count) }
        try await incoming.save(conversationJSON: chatJSON, messageJSON: messageJSON)
        try await incoming.save(conversationJSON: chatJSON, messageJSON: messageJSON)
        let messages = try await store.fetchMessages(conversationID: existing.id)
        #expect(messages.count == 1)
        #expect(messages.first?.body == "New message")
        #expect(messages.first?.accountID == account.id)
        #expect(recorder.values() == [1, 0])
        let saved = try #require(try await store.fetchConversations(accountID: account.id, remoteID: "fb:999").first)
        #expect(saved.id == existing.id && saved.title == existing.title)
        #expect(saved.isPinned && saved.isArchived)
        #expect(try await store.searchConversationIDs(query: "New") == Set([existing.id]))
    }

    @Test("Incoming content remains available through a new database connection")
    func persistsAcrossRestart() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite").path
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        let store = try SQLiteStore(path: path)
        let account = Account(providerID: .facebook, displayName: "Personal", accountIdentifier: "me")
        try await store.upsertAccount(account)
        let incoming = FacebookIncomingMessageStore(account: account, store: store) { _, _ in }
        try await incoming.save(conversationJSON: chatJSON, messageJSON: messageJSON)
        let reopened = try SQLiteStore(path: path)
        let chat = try #require(try await reopened.fetchConversations(accountID: account.id, remoteID: "fb:999").first)
        #expect(try await reopened.fetchMessages(conversationID: chat.id).first?.body == "New message")
    }

    @Test("Same remote thread and message IDs remain isolated between accounts")
    func accountIsolation() async throws {
        let store = try SQLiteStore(path: ":memory:")
        for label in ["Personal", "Work"] {
            let account = Account(providerID: .facebook, displayName: label, accountIdentifier: label)
            try await store.upsertAccount(account)
            let incoming = FacebookIncomingMessageStore(account: account, store: store) { _, _ in }
            try await incoming.save(conversationJSON: chatJSON, messageJSON: messageJSON)
            let chat = try #require(try await store.fetchConversations(accountID: account.id, providerID: .facebook, remoteID: "fb:999").first)
            #expect(try await store.fetchMessages(conversationID: chat.id).first?.accountID == account.id)
        }
        #expect(try await store.statsSummary().messages == 2)
    }

    @Test("A message from a different thread cannot create a phantom chat")
    func rejectsWrongThread() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let account = Account(providerID: .facebook, displayName: "Personal", accountIdentifier: "me")
        try await store.upsertAccount(account)
        let incoming = FacebookIncomingMessageStore(account: account, store: store) { _, _ in Issue.record("Invalid message was published") }
        do {
            try await incoming.save(conversationJSON: chatJSON, messageJSON: messageJSON.replacingOccurrences(of: "fb:999", with: "fb:888"))
            Issue.record("A different thread was accepted")
        } catch ProviderError.protocolError { }
        #expect(try await store.fetchConversations().isEmpty)
    }
}
