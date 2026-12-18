import Foundation
import Testing
import SQLite3
@testable import MultumCore

@Suite("Local message reader")
struct MessageReaderTests {
    @Test("The first page reads the committed tail while another connection is writing")
    func committedTailDuringWrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("messages.sqlite").path
        let writer = try SQLiteStore(path: path)
        let account = Account(providerID: .teams, displayName: "Test", accountIdentifier: "me")
        try await writer.upsertAccount(account)
        let conversation = Conversation(accountID: account.id, providerID: .teams, remoteID: "chat", title: "Chat")
        try await writer.upsertConversation(conversation)
        let history = (0..<100).map { index in
            Message(conversationID: conversation.id, accountID: account.id, providerID: .teams,
                    remoteID: "\(index)", senderID: "sender", senderName: "Sender", body: "Message \(index)",
                    timestamp: Date(timeIntervalSince1970: Double(index)))
        }
        try await writer.upsertMessages(history)
        let reader = try SQLiteStore(path: path, readOnly: true)

        var transaction: OpaquePointer?
        #expect(sqlite3_open(path, &transaction) == SQLITE_OK)
        defer { sqlite3_close(transaction) }
        #expect(sqlite3_exec(transaction, "BEGIN IMMEDIATE; UPDATE messages SET body = 'Uncommitted';", nil, nil, nil) == SQLITE_OK)
        let page = try await reader.fetchMessages(conversationID: conversation.id, limit: 20)
        #expect(page.map(\.id) == history.suffix(20).map(\.id))
        #expect(page.last?.body == "Message 99")
        #expect(sqlite3_exec(transaction, "ROLLBACK;", nil, nil, nil) == SQLITE_OK)

        let latest = Message(conversationID: conversation.id, accountID: account.id, providerID: .teams,
                             remoteID: "latest", senderID: "sender", senderName: "Sender", body: "Just arrived",
                             timestamp: Date(timeIntervalSince1970: 101))
        try await writer.upsertMessages([latest])
        let refreshed = try await reader.fetchMessages(conversationID: conversation.id, limit: 20)
        #expect(refreshed.count == 20)
        #expect(refreshed.last?.id == latest.id)
        await #expect(throws: SQLiteStoreError.self) {
            try await reader.upsertAccount(account)
        }
    }
}
