import Testing
import Foundation
@testable import MultumCore

@Suite("SQLiteStore Multi-Account & FTS5")
struct SQLiteStoreTests {

    @Test("Repeated media sync preserves downloaded files and attachment identity without reviving replaced media")
    func mediaCacheSurvivesSync() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let account = Account(providerID: .telegram, displayName: "TG", accountIdentifier: "test")
        try await store.upsertAccount(account)
        let chat = Conversation(accountID: account.id, providerID: account.providerID, remoteID: "chat", title: "Media")
        try await store.upsertConversation(chat)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1, 2, 3]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        func snapshot(payload: String = "video-1", attachments: Bool = true) -> Message {
            Message(conversationID: chat.id, accountID: account.id, providerID: account.providerID,
                    remoteID: "message", senderID: "peer", senderName: "Peer", body: "",
                    attachments: attachments ? [MessageAttachment(filename: "clip.mp4", mimeType: "video/mp4", byteSize: 3, remotePayload: payload)] : [])
        }
        let original = snapshot()
        try await store.upsertMessages([original])
        let attachment = original.attachments[0].updatingLocalPath(file.path, thumbnailPath: file.path)
        try await store.updateMessageAttachments(messageID: original.id, attachments: [attachment])
        for _ in 0..<3 {
            try await store.upsertMessages([snapshot()])
            let saved = try #require(try await store.fetchMessages(conversationID: chat.id).first)
            #expect(saved.attachments[0].id == attachment.id)
            #expect(saved.attachments[0].localPath == file.path)
            #expect(saved.attachments[0].thumbnailPath == file.path)
        }
        try FileManager.default.removeItem(at: file)
        try await store.upsertMessages([snapshot()])
        let evicted = try #require(try await store.fetchMessages(conversationID: chat.id).first)
        #expect(evicted.attachments[0].id == attachment.id)
        #expect(evicted.attachments[0].localPath == nil)
        let replacement = snapshot(payload: "video-2")
        try await store.upsertMessages([replacement])
        let replaced = try #require(try await store.fetchMessages(conversationID: chat.id).first)
        #expect(replaced.attachments[0].id == replacement.attachments[0].id)
        #expect(replaced.attachments[0].localPath == nil)
        try await store.upsertMessages([snapshot(attachments: false)])
        #expect(try await store.fetchMessages(conversationID: chat.id).first?.attachments.isEmpty == true)
    }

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

    @Test("Reconciles remotely deleted messages while preserving older history and local optimistic sends")
    func reconcileMessagesInRange() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let acc = Account(providerID: .telegram, displayName: "TG", accountIdentifier: "@alex")
        try await store.upsertAccount(acc)

        let conv = Conversation(accountID: acc.id, providerID: .telegram, remoteID: "c1", title: "Alex")
        try await store.upsertConversation(conv)

        let t0 = Date(timeIntervalSince1970: 1000)
        let t1 = Date(timeIntervalSince1970: 2000)
        let t2 = Date(timeIntervalSince1970: 3000)
        let t3 = Date(timeIntervalSince1970: 4000)
        let t4 = Date(timeIntervalSince1970: 5000)

        let older = Message(conversationID: conv.id, accountID: acc.id, providerID: .telegram, remoteID: "m0", senderID: "1", senderName: "Alex", body: "Older", timestamp: t0)
        let kept = Message(conversationID: conv.id, accountID: acc.id, providerID: .telegram, remoteID: "m1", senderID: "1", senderName: "Alex", body: "Kept", timestamp: t1)
        let deletedMiddle = Message(conversationID: conv.id, accountID: acc.id, providerID: .telegram, remoteID: "m2", senderID: "1", senderName: "Alex", body: "Deleted on phone", timestamp: t2)
        let deletedNewest = Message(conversationID: conv.id, accountID: acc.id, providerID: .telegram, remoteID: "m3", senderID: "1", senderName: "Alex", body: "Deleted newest", timestamp: t3)
        let localOptimistic = Message(conversationID: conv.id, accountID: acc.id, providerID: .telegram, remoteID: "local-123", senderID: "me", senderName: "You", body: "Sending", timestamp: t4, isOutgoing: true, deliveryStatus: .sending)

        try await store.upsertMessages([older, kept, deletedMiddle, deletedNewest, localOptimistic])

        let deletedCount = try await store.reconcileMessagesInRange(
            conversationID: conv.id,
            keepingRemoteIDs: ["m1"],
            minTimestamp: t1,
            maxTimestamp: t2,
            includeNewerThanMax: true
        )
        #expect(deletedCount == 2)

        let remaining = try await store.fetchMessages(conversationID: conv.id)
        let remainingIDs = remaining.map(\.remoteID)
        #expect(remainingIDs == ["m0", "m1", "local-123"])
    }

    @Test("Persists message pinned state via setMessagePinned")
    func messagePinnedPersistence() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let acc = Account(providerID: .telegram, displayName: "TG", accountIdentifier: "@alex")
        try await store.upsertAccount(acc)

        let conv = Conversation(accountID: acc.id, providerID: .telegram, remoteID: "c1", title: "Alex")
        try await store.upsertConversation(conv)

        let msg = Message(conversationID: conv.id, accountID: acc.id, providerID: .telegram, remoteID: "m1", senderID: "1", senderName: "Alex", body: "Pin me")
        try await store.upsertMessages([msg])

        try await store.setMessagePinned(id: msg.id, pinned: true)
        var fetched = try await store.fetchMessages(conversationID: conv.id)
        #expect(fetched.first?.isPinned == true)

        try await store.setMessagePinned(id: msg.id, pinned: false)
        fetched = try await store.fetchMessages(conversationID: conv.id)
        #expect(fetched.first?.isPinned == false)

        // Verify Telegram upsert overwrites pinned state with server value (e.g. unpinned on another device)
        try await store.setMessagePinned(id: msg.id, pinned: true)
        let serverUnpinned = msg.updatingPinned(false)
        try await store.upsertMessages([serverUnpinned])
        fetched = try await store.fetchMessages(conversationID: conv.id)
        #expect(fetched.first?.isPinned == false)
    }

    @Test("Persists parentRemoteID and hasSubchats across upserts")
    func nestedSubchatsPersistence() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let acc = Account(providerID: .telegram, displayName: "TG", accountIdentifier: "@dzmitry")
        try await store.upsertAccount(acc)

        let forumInitial = Conversation(
            accountID: acc.id,
            providerID: .telegram,
            remoteID: "tg-peer:-1001673115145",
            title: "Барахолка Фетхие",
            isGroup: true,
            isArchived: true,
            hasSubchats: false
        )
        try await store.upsertConversation(forumInitial)

        let forumUpdated = Conversation(
            accountID: acc.id,
            providerID: .telegram,
            remoteID: "tg-peer:-1001673115145",
            title: "Барахолка Фетхие",
            isGroup: true,
            isArchived: true,
            hasSubchats: true
        )
        try await store.upsertConversation(forumUpdated)

        let topic = Conversation(
            accountID: acc.id,
            providerID: .telegram,
            remoteID: "tg-peer:-1001673115145#topic:42",
            title: "Электроника",
            isGroup: true,
            parentRemoteID: "tg-peer:-1001673115145"
        )
        try await store.upsertConversation(topic)

        let all = try await store.fetchConversations(accountID: acc.id)
        let fetchedForum = all.first { $0.remoteID == "tg-peer:-1001673115145" }
        let fetchedTopic = all.first { $0.remoteID == "tg-peer:-1001673115145#topic:42" }
        #expect(fetchedForum?.hasSubchats == true)
        #expect(fetchedForum?.parentRemoteID == nil)
        #expect(fetchedTopic?.parentRemoteID == "tg-peer:-1001673115145")
        #expect(fetchedTopic?.hasSubchats == false)
    }
}
