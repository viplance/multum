import Testing
import Foundation
@testable import MultumCore

@Suite("SQLiteStore Multi-Account & FTS5")
struct SQLiteStoreTests {

    @Test("A quote expands the recent window through its target and keeps the latest messages")
    func expandsRecentWindow() async throws {
        let store = try SQLiteStore()
        let account = Account(providerID: .teams, displayName: "Test", accountIdentifier: "me")
        let chat = Conversation(accountID: account.id, providerID: .teams, remoteID: "chat", title: "Chat")
        try await store.upsertAccount(account)
        try await store.upsertConversation(chat)
        let messages = (0..<240).map { index in
            Message(conversationID: chat.id, accountID: account.id, providerID: .teams,
                    remoteID: "message-\(index)", senderID: "peer", senderName: "Peer", body: "Message \(index)",
                    timestamp: Date(timeIntervalSince1970: Double(index)))
        }
        try await store.upsertMessages(messages)
        let initial = try await store.fetchMessages(conversationID: chat.id, limit: 20)
        #expect(!initial.contains(where: { $0.id == messages[100].id }))
        let expanded = try #require(await store.fetchMessagesIncluding(remoteID: "message-100", conversationID: chat.id))
        #expect(expanded.first?.id == messages[90].id)
        #expect(expanded.last?.id == messages.last?.id)
        #expect(expanded.count == 150)
        #expect(Set(expanded.map(\.id)).count == expanded.count)
        // Regular recent-window refresh keeps the target after the jump.
        let refreshed = try await store.fetchMessages(conversationID: chat.id, limit: expanded.count)
        #expect(refreshed.contains(where: { $0.id == messages[100].id }))
        let byLocalID = try #require(await store.fetchMessagesIncluding(remoteID: messages[100].id.uuidString, conversationID: chat.id))
        #expect(byLocalID.map(\.id) == expanded.map(\.id))
    }

    @Test("Missing or other-account references never navigate to an unrelated message")
    func conversationScope() async throws {
        let store = try SQLiteStore()
        var chats: [Conversation] = []
        for label in ["One", "Two"] {
            let account = Account(providerID: .telegram, displayName: label, accountIdentifier: label)
            let chat = Conversation(accountID: account.id, providerID: .telegram, remoteID: "same-chat", title: label)
            try await store.upsertAccount(account)
            try await store.upsertConversation(chat)
            chats.append(chat)
        }
        let original = Message(conversationID: chats[0].id, accountID: chats[0].accountID, providerID: .telegram,
                               remoteID: "original", senderID: "peer", senderName: "Peer", body: "Quoted text")
        try await store.upsertMessages([original])
        #expect(try await store.fetchMessagesIncluding(remoteID: "original", conversationID: chats[1].id) == nil)
        #expect(try await store.fetchMessagesIncluding(remoteID: original.id.uuidString, conversationID: chats[1].id) == nil)
        #expect(try await store.fetchMessagesIncluding(remoteID: "missing", conversationID: chats[0].id) == nil)
    }


    @Test("Sender lookup ignores groups, duplicate display names and other accounts")
    func stableIdentity() async throws {
        let store = try SQLiteStore()
        let first = Account(providerID: .teams, displayName: "First", accountIdentifier: "one")
        let other = Account(providerID: .teams, displayName: "Other", accountIdentifier: "two")
        for account in [first, other] { try await store.upsertAccount(account) }
        let correct = Conversation(accountID: first.id, providerID: .teams, remoteID: "dm-a", title: "Alex")
        let sameName = Conversation(accountID: first.id, providerID: .teams, remoteID: "dm-b", title: "Alex")
        let group = Conversation(accountID: first.id, providerID: .teams, remoteID: "group", title: "Group", isGroup: true)
        let otherAccount = Conversation(accountID: other.id, providerID: .teams, remoteID: "dm-a", title: "Alex")
        for (chat, sender) in [(correct, "peer-a"), (sameName, "peer-b"), (group, "peer-a"), (otherAccount, "peer-a")] {
            try await store.upsertConversation(chat)
            try await store.upsertMessages([Message(conversationID: chat.id, accountID: chat.accountID, providerID: .teams,
                remoteID: "message-" + chat.remoteID, senderID: sender, senderName: "Alex", body: "Hello")])
        }
        #expect(try await store.fetchConversations(accountID: first.id, directParticipantID: "peer-a").first?.id == correct.id)
        #expect(try await store.fetchConversations(accountID: other.id, directParticipantID: "peer-a").first?.id == otherAccount.id)
        #expect(try await store.fetchConversations(accountID: first.id, directParticipantID: "Alex").isEmpty)
        #expect(try await store.fetchConversations(accountID: first.id, providerID: .teams, remoteID: correct.remoteID, directParticipantID: "peer-a").first?.id == correct.id)
        #expect(try await store.fetchConversations(accountID: first.id, remoteID: sameName.remoteID, directParticipantID: "peer-a").isEmpty)
    }



    @Test("Summary date-range query reads the whole period beyond the chat page limit")
    func summaryDateRangeQuery() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let account = Account(providerID: .telegram, displayName: "TG", accountIdentifier: "test")
        try await store.upsertAccount(account)
        let chat = Conversation(accountID: account.id, providerID: .telegram, remoteID: "summary", title: "Summary")
        try await store.upsertConversation(chat)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let messages = (-1...301).map { index in
            Message(conversationID: chat.id, accountID: account.id, providerID: .telegram,
                    remoteID: String(index), senderID: "peer", senderName: "Peer", body: "Message \(index)",
                    timestamp: start.addingTimeInterval(Double(index)))
        }
        try await store.upsertMessages(messages)
        let period = try await store.fetchMessages(conversationID: chat.id, limit: -1,
                                                  beforeTimestamp: start.addingTimeInterval(300), sinceTimestamp: start)
        #expect(period.count == 300)
        #expect(period.first?.remoteID == "0")
        #expect(period.last?.remoteID == "299")
        #expect(try await store.fetchMessages(conversationID: chat.id).count == 250)
    }

    @Test("Provider aliases merge messages and search into the saved contact within one account")
    func mergeContactAliases() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let account = Account(providerID: .whatsapp, displayName: "WA", accountIdentifier: "test")
        let second = Account(providerID: .whatsapp, displayName: "Other", accountIdentifier: "other")
        try await store.upsertAccount(account)
        try await store.upsertAccount(second)
        let saved = Conversation(accountID: account.id, providerID: .whatsapp, remoteID: "123@s.whatsapp.net", title: "Saved contact", unreadCount: 1)
        let duplicate = Conversation(accountID: account.id, providerID: .whatsapp, remoteID: "456@lid", title: "Business name", unreadCount: 2, isPinned: true)
        let otherAccount = Conversation(accountID: second.id, providerID: .whatsapp, remoteID: "456@lid", title: "Other account")
        for chat in [saved, duplicate, otherAccount] { try await store.upsertConversation(chat) }
        let attachment = MessageAttachment(filename: "image.jpg", mimeType: "image/jpeg", localPath: "/tmp/alias-test.jpg")
        let message = Message(conversationID: duplicate.id, accountID: account.id, providerID: .whatsapp,
                              remoteID: "incoming", senderID: "456@lid", senderName: "Business name", body: "aliassearchtoken", attachments: [attachment])
        try await store.upsertMessages([message])
        let result = try await store.mergeConversationAliases(accountID: account.id, canonicalRemoteID: saved.remoteID, aliases: [duplicate.remoteID])
        #expect(result == saved.id)
        let chats = try await store.fetchConversations(accountID: account.id)
        #expect(chats.count == 1)
        #expect(chats[0].title == "Saved contact")
        #expect(chats[0].isPinned)
        #expect(chats[0].unreadCount == 3)
        let messages = try await store.fetchMessages(conversationID: saved.id)
        #expect(messages.count == 1)
        #expect(messages[0].id == message.id)
        #expect(messages[0].attachments == message.attachments)
        #expect(try await store.searchConversationIDs(query: "aliassearchtoken") == [saved.id])
        #expect(try await store.fetchConversations(accountID: second.id).count == 1)
        try await store.mergeConversationAliases(accountID: account.id, canonicalRemoteID: saved.remoteID, aliases: [duplicate.remoteID])
        #expect(try await store.fetchMessages(conversationID: saved.id).count == 1)
    }

    @Test("A lone alias is renamed without losing its chat or message IDs")
    func renameLoneContactAlias() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let account = Account(providerID: .whatsapp, displayName: "WA", accountIdentifier: "test")
        try await store.upsertAccount(account)
        let chat = Conversation(accountID: account.id, providerID: .whatsapp, remoteID: "456@lid", title: "Contact")
        try await store.upsertConversation(chat)
        let result = try await store.mergeConversationAliases(accountID: account.id, canonicalRemoteID: "123@s.whatsapp.net", aliases: [chat.remoteID])
        #expect(result == chat.id)
        #expect(try await store.fetchConversations(accountID: account.id).first?.remoteID == "123@s.whatsapp.net")
    }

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
        func snapshot(payload: String = "video-1", attachments: Bool = true, size: Int64 = 3) -> Message {
            Message(conversationID: chat.id, accountID: account.id, providerID: account.providerID,
                    remoteID: "message", senderID: "peer", senderName: "Peer", body: "",
                    attachments: attachments ? [MessageAttachment(filename: "clip.mp4", mimeType: "video/mp4", byteSize: size, remotePayload: payload)] : [])
        }
        let original = snapshot()
        try await store.upsertMessages([original])
        let attachment = original.attachments[0].updatingLocalPath(file.path, thumbnailPath: file.path)
        try await store.updateMessageAttachments(messageID: original.id, attachments: [attachment])
        for size: Int64 in [3, 0, 3] {
            try await store.upsertMessages([snapshot(size: size)])
            let saved = try #require(try await store.fetchMessages(conversationID: chat.id).first)
            #expect(saved.attachments[0].id == attachment.id)
            #expect(saved.attachments[0].localPath == file.path)
            #expect(saved.attachments[0].thumbnailPath == file.path)
            #expect(saved.attachments[0].byteSize == 3)
        }
        let unknownSize = MessageAttachment(filename: attachment.filename, mimeType: attachment.mimeType, remotePayload: attachment.remotePayload)
        #expect(unknownSize.matchesRemoteMedia(attachment))
        #expect(!attachment.matchesRemoteMedia(snapshot(size: 4).attachments[0]))
        #expect(!attachment.matchesRemoteMedia(snapshot(payload: "video-2").attachments[0]))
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

        // A partial page may surround a missing reply and race newer arrivals.
        let incompleteCount = try await store.reconcileMessagesInRange(
            conversationID: conv.id, keepingRemoteIDs: ["m1"],
            minTimestamp: t1, maxTimestamp: t2
        )
        #expect(incompleteCount == 0)
        #expect(try await store.fetchMessages(conversationID: conv.id).count == 5)

        let deletedCount = try await store.reconcileMessagesInRange(
            conversationID: conv.id,
            keepingRemoteIDs: ["m1"],
            minTimestamp: t1,
            maxTimestamp: t2,
            includeNewerThanMax: true,
            isCompleteSnapshot: true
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

    @Test("Stable contact, group and forum names survive partial sync updates")
    func stableConversationNames() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let account = Account(providerID: ProviderID(rawValue: "custom"), displayName: "Work", accountIdentifier: "me")
        try await store.upsertAccount(account)
        for (remoteID, name, group) in [("contact", "Alex", false), ("group", "Project Team", true), ("forum", "Forum", true)] {
            let initial = Conversation(accountID: account.id, providerID: account.providerID,
                                       remoteID: remoteID, title: name, isGroup: group)
            try await store.upsertConversation(initial)
            for replacement in ["Message sender", "Microsoft Teams", "", remoteID] {
                let update = Conversation(accountID: account.id, providerID: account.providerID,
                                          remoteID: remoteID, title: replacement, isGroup: group,
                                          lastMessagePreview: "New message")
                try await store.upsertConversation(update)
                let saved = try #require(try await store.fetchConversations(accountID: account.id).first { $0.remoteID == remoteID })
                #expect(saved.title == name)
                #expect(saved.id == initial.id)
                #expect(saved.lastMessagePreview == "New message")
            }
        }
    }

    @Test("A technical chat name can be resolved once, but never replaced by a service label")
    func resolvesPlaceholderName() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let account = Account(providerID: .teams, displayName: "Work", accountIdentifier: "me")
        try await store.upsertAccount(account)
        let placeholder = Conversation(accountID: account.id, providerID: .teams, remoteID: "thread", title: "thread")
        try await store.upsertConversation(placeholder)
        var update = placeholder
        update.title = "Microsoft Teams"
        update.subtitle = "Microsoft Teams"
        try await store.upsertConversation(update)
        #expect(try await store.fetchConversations().first?.title == "thread")
        update.title = "Engineering"
        try await store.upsertConversation(update)
        #expect(try await store.fetchConversations().first?.title == "Engineering")
        update.title = "A participant"
        try await store.upsertConversation(update)
        #expect(try await store.fetchConversations().first?.title == "Engineering")
    }

    @Test("Refreshing one account clears its messages and FTS while preserving all chat and account settings")
    func clearsOnlyAccountHistory() async throws {
        let store = try SQLiteStore(path: ":memory:")
        var accounts: [Account] = []
        var chats: [Conversation] = []
        for label in ["Personal", "Work"] {
            let account = Account(providerID: .teams, displayName: label, accountIdentifier: label, notificationsEnabled: false)
            try await store.upsertAccount(account)
            let chat = Conversation(accountID: account.id, providerID: .teams, remoteID: "same-remote",
                                    title: label, unreadCount: 3, lastMessagePreview: "Needle",
                                    isPinned: true, isArchived: true)
            try await store.upsertConversation(chat)
            try await store.upsertMessages([Message(conversationID: chat.id, accountID: account.id, providerID: .teams,
                                                    remoteID: "message-" + label, senderID: "peer", senderName: "Peer", body: "Needle")])
            accounts.append(account)
            chats.append(chat)
        }
        let accountsBeforeRefresh = try await store.fetchAccounts()
        try await store.clearAccountHistory(accountID: accounts[0].id)
        #expect(try await store.fetchMessages(conversationID: chats[0].id).isEmpty)
        #expect(try await store.fetchMessages(conversationID: chats[1].id).count == 1)
        #expect(try await store.searchConversationIDs(query: "Needle") == Set([chats[1].id]))
        #expect(Set(try await store.fetchAccounts()) == Set(accountsBeforeRefresh))
        let refreshed = try #require(try await store.fetchConversations(accountID: accounts[0].id).first)
        #expect(refreshed.id == chats[0].id)
        #expect(refreshed.title == chats[0].title)
        #expect(refreshed.isPinned && refreshed.isArchived)
        #expect(refreshed.lastMessagePreview.isEmpty && refreshed.unreadCount == 0)
        // Importing a new message after the reset rebuilds search for this account.
        try await store.upsertMessages([Message(conversationID: refreshed.id, accountID: accounts[0].id, providerID: .teams,
                                                remoteID: "new", senderID: "peer", senderName: "Peer", body: "Reloaded")])
        #expect(try await store.searchConversationIDs(query: "Reloaded") == Set([refreshed.id]))
    }

    @Test("Editing a message persists updated body and isEdited flag across upserts")
    func updateMessageBodyAndIsEditedPersistence() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let account = Account(providerID: .telegram, displayName: "TG", accountIdentifier: "tg1")
        try await store.upsertAccount(account)
        let chat = Conversation(accountID: account.id, providerID: .telegram, remoteID: "chat-1", title: "Peer")
        try await store.upsertConversation(chat)

        let original = Message(
            conversationID: chat.id,
            accountID: account.id,
            providerID: .telegram,
            remoteID: "tg-42",
            senderID: "me",
            senderName: "You",
            body: "Original text",
            isOutgoing: true
        )
        try await store.upsertMessages([original])

        let fetchedBefore = try #require(try await store.fetchMessages(conversationID: chat.id).first)
        #expect(fetchedBefore.body == "Original text")
        #expect(fetchedBefore.isEdited == false)

        try await store.updateMessageBody(
            accountID: account.id,
            remoteID: "tg-42",
            body: "Edited text",
            isEdited: true
        )

        let fetchedAfter = try #require(try await store.fetchMessages(conversationID: chat.id).first)
        #expect(fetchedAfter.body == "Edited text")
        #expect(fetchedAfter.isEdited == true)

        // Subsequent upsert without isEdited=true should preserve isEdited=true
        try await store.upsertMessages([original.updatingBody("Edited text", isEdited: false)])
        let fetchedAfterUpsert = try #require(try await store.fetchMessages(conversationID: chat.id).first)
        #expect(fetchedAfterUpsert.isEdited == true)
    }

    @Test("Updating conversation presence persists across fetches")
    func updateConversationPresencePersists() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let account = Account(providerID: .telegram, displayName: "TG", accountIdentifier: "tg1")
        try await store.upsertAccount(account)
        let chat = Conversation(
            accountID: account.id,
            providerID: .telegram,
            remoteID: "tg-peer:123",
            title: "Denis",
            presence: .online
        )
        try await store.upsertConversation(chat)

        try await store.updateConversationPresence(accountID: account.id, remoteID: "tg-peer:123", presence: .away)
        let awayConv = try #require(try await store.fetchConversations(accountID: account.id).first)
        #expect(awayConv.presence == .away)

        try await store.updateConversationPresence(accountID: account.id, remoteID: "tg-peer:123", presence: .offline)
        let offlineConv = try #require(try await store.fetchConversations(accountID: account.id).first)
        #expect(offlineConv.presence == .offline)
    }

    @Test("fetchMessages returns latest page in chronological order and paginates older messages via beforeTimestamp")
    func fetchMessagesPaginatesLatestFirst() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let account = Account(providerID: .telegram, displayName: "TG", accountIdentifier: "tg1")
        try await store.upsertAccount(account)
        let chat = Conversation(accountID: account.id, providerID: .telegram, remoteID: "chat-page", title: "Peer")
        try await store.upsertConversation(chat)

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let batch = (1...5).map { idx in
            Message(
                conversationID: chat.id,
                accountID: account.id,
                providerID: .telegram,
                remoteID: "msg-\(idx)",
                senderID: "peer",
                senderName: "Peer",
                body: "Message \(idx)",
                timestamp: base.addingTimeInterval(Double(idx * 10))
            )
        }
        try await store.upsertMessages(batch)

        let latestPage = try await store.fetchMessages(conversationID: chat.id, limit: 2)
        #expect(latestPage.map(\.body) == ["Message 4", "Message 5"])

        let olderPage = try await store.fetchMessages(
            conversationID: chat.id,
            limit: 2,
            beforeTimestamp: latestPage.first?.timestamp
        )
        #expect(olderPage.map(\.body) == ["Message 2", "Message 3"])

        let oldestPage = try await store.fetchMessages(
            conversationID: chat.id,
            limit: 2,
            beforeTimestamp: olderPage.first?.timestamp
        )
        #expect(oldestPage.map(\.body) == ["Message 1"])
    }

}
