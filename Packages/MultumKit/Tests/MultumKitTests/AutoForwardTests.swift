import XCTest
@testable import MultumCore

final class AutoForwardTests: XCTestCase {
    func testAutoForwardRuleCRUDAndIdempotency() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let account = Account(
            providerID: .telegram,
            displayName: "TG",
            accountIdentifier: "tg1",
            status: .connected
        )
        try await store.upsertAccount(account)

        let conv = Conversation(
            accountID: account.id,
            providerID: .telegram,
            remoteID: "src-1",
            title: "Source",
            lastMessageAt: Date()
        )
        try await store.upsertConversations([conv])

        let rule = AutoForwardRule(
            fromProvider: .telegram,
            fromID: "src-1",
            toProvider: .whatsapp,
            toID: "dst-1"
        )
        try await store.upsertAutoForwardRule(rule)
        // Duplicate upsert must be ignored (UNIQUE constraint).
        try await store.upsertAutoForwardRule(rule)

        let rules = try await store.fetchAutoForwardRules(fromProvider: .telegram, fromID: "src-1")
        XCTAssertEqual(rules.count, 1)
        XCTAssertEqual(rules[0].toProvider, .whatsapp)
        XCTAssertEqual(rules[0].toID, "dst-1")

        // Forward log idempotency.
        let msg = Message(
            conversationID: conv.id,
            accountID: account.id,
            providerID: .telegram,
            remoteID: "m-1",
            senderID: "u-1",
            senderName: "Alice",
            body: "Hello",
            timestamp: Date(),
            isOutgoing: false
        )
        try await store.upsertMessages([msg])
        let initialLogs = try await store.fetchForwardLogs(messageID: msg.id)
        XCTAssertTrue(initialLogs.isEmpty)

        try await store.appendForwardLog(messageID: msg.id, targetKey: rule.targetKey)
        try await store.appendForwardLog(messageID: msg.id, targetKey: rule.targetKey)
        let updatedLogs = try await store.fetchForwardLogs(messageID: msg.id)
        XCTAssertEqual(updatedLogs, [rule.targetKey])

        // Delete rule.
        try await store.deleteAutoForwardRule(
            fromProvider: .telegram,
            fromID: "src-1",
            toProvider: .whatsapp,
            toID: "dst-1"
        )
        let afterDelete = try await store.fetchAutoForwardRules(fromProvider: .telegram, fromID: "src-1")
        XCTAssertTrue(afterDelete.isEmpty)
    }
}
