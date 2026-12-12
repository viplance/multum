import Testing
import Foundation
@testable import MultumCore

@Suite("SQLiteStore Multi-Account & FTS5")
struct SQLiteStoreTests {

    @Test("Supports multiple accounts of same messenger and per-account notification toggle")
    func multiAccountAndNotificationToggle() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let wa1 = Account(providerID: .whatsapp, displayName: "WhatsApp Personal", accountIdentifier: "+10001", notificationsEnabled: true)
        let wa2 = Account(providerID: .whatsapp, displayName: "WhatsApp Work", accountIdentifier: "+10002", notificationsEnabled: false)

        try await store.upsertAccount(wa1)
        try await store.upsertAccount(wa2)

        var accounts = try await store.fetchAccounts()
        #expect(accounts.count == 2)
        #expect(accounts[0].notificationsEnabled == true)
        #expect(accounts[1].notificationsEnabled == false)

        try await store.setNotificationsEnabled(accountID: wa1.id, enabled: false)
        try await store.setNotificationsEnabled(accountID: wa2.id, enabled: true)

        accounts = try await store.fetchAccounts()
        let updated1 = accounts.first { $0.id == wa1.id }
        let updated2 = accounts.first { $0.id == wa2.id }
        #expect(updated1?.notificationsEnabled == false)
        #expect(updated2?.notificationsEnabled == true)
    }

    @Test("Full-text search via FTS5 finds conversations across providers")
    func ftsSearch() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let acc = Account(providerID: .telegram, displayName: "TG", accountIdentifier: "@alex")
        try await store.upsertAccount(acc)

        let conv = Conversation(accountID: acc.id, providerID: .telegram, remoteID: "c1", title: "Core Team", isGroup: true)
        try await store.upsertConversation(conv)

        let msg = Message(
            conversationID: conv.id, accountID: acc.id, providerID: .telegram, remoteID: "m1",
            senderID: "kira", senderName: "Kira", body: "Neural Engine summarization is blazing fast"
        )
        try await store.upsertMessages([msg])

        let hits = try await store.searchConversationIDs(query: "Neural")
        #expect(hits.contains(conv.id))
    }
}
