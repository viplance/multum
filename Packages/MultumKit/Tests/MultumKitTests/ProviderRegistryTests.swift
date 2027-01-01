import Testing
import Foundation
@testable import MultumCore
@testable import MultumProviders

private extension ProviderID {
    static let slackMock = ProviderID(rawValue: "slack_mock")
}

private struct MockSlackProvider: MessengerProvider {
    let descriptor = ProviderDescriptor(
        id: .slackMock,
        displayName: "Slack",
        shortName: "SL",
        brandColorHex: "#4A154B",
        sfSymbolName: "number.square.fill",
        authStrategy: .oauthPKCE,
        authFields: [],
        capabilities: [.directMessages, .groupChats, .audioCalls, .videoCalls]
    )

    func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        AuthResult(isAuthenticated: true, accountIdentifier: account.accountIdentifier)
    }
    func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] { [] }
    func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] { [] }
    func sendMessage(account: Account, conversation: Conversation, body: String, replyTo: Message?, subject: String?, credentials: AccountCredentials) async throws -> Message {
        Message(conversationID: conversation.id, accountID: account.id, providerID: .slackMock, remoteID: "1", senderID: "me", senderName: "You", body: body, isOutgoing: true)
    }
    func initiateCall(account: Account, conversation: Conversation, mediaKind: CallMediaKind, credentials: AccountCredentials) async throws -> CallSession {
        CallSession(accountID: account.id, providerID: .slackMock, conversationID: conversation.id, peerName: conversation.title, mediaKind: mediaKind)
    }
    func disconnect(account: Account) async {}
}

@Suite("Provider Registry & Modular Extensibility")
struct ProviderRegistryTests {

    @Test("Registers all 13 built-in providers and supports adding Slack mock cleanly")
    func bootstrapAndExtensibility() {
        let registry = ProviderRegistry()
        ProviderBootstrap.registerAll(into: registry)

        let expected: [ProviderID] = [.email, .telegram, .whatsapp, .facebook, .linkedin, .teams, .zoom, .googleChat, .slack, .discord, .imessage, .bip, .bipNative]
        for id in expected {
            #expect(registry.provider(for: id) != nil)
        }
        #expect(registry.allDescriptors().count == 13)

        // Plug in Slack mock without modifying MultumCore
        registry.register(MockSlackProvider())
        #expect(registry.allDescriptors().count == 14)
        #expect(registry.descriptor(for: .slackMock)?.displayName == "Slack")
    }

    @Test("Core 8 built-in providers expose tailored account label and identifier prompts")
    func serviceSpecificIdentityPrompts() {
        let registry = ProviderRegistry()
        ProviderBootstrap.registerAll(into: registry)

        let coreIDs: [ProviderID] = [.email, .telegram, .whatsapp, .facebook, .linkedin, .teams, .zoom, .googleChat]
        let descriptors = coreIDs.compactMap { registry.descriptor(for: $0) }
        #expect(descriptors.count == 8)
        for desc in descriptors {
            #expect(desc.accountLabelPlaceholder != "Account Label")
            #expect(desc.identifierFieldLabel != "Account Identifier")
            let hasPrimary = desc.authFields.contains { $0.isPrimaryIdentifier }
            #expect(hasPrimary)
        }

        let uniqueIdentifierLabels = Set(descriptors.map(\.identifierFieldLabel))
        #expect(uniqueIdentifierLabels.count == 8)

        #expect(registry.descriptor(for: .email)?.identifierRequired == true)
        let autoDetectedProviders: [ProviderID] = [
            .telegram, .whatsapp, .facebook, .linkedin, .teams, .zoom, .googleChat
        ]
        for providerID in autoDetectedProviders {
            #expect(registry.descriptor(for: providerID)?.identifierRequired == false)
        }

        #expect(registry.descriptor(for: .whatsapp)?.authStrategy == .qrOrPhone)
        #expect(registry.descriptor(for: .whatsapp)?.webLoginURL == nil)
        #expect(registry.descriptor(for: .telegram)?.authStrategy == .qrOrPhone)
        #expect(registry.descriptor(for: .telegram)?.webLoginURL == nil)
    }

    @Test("Decodes native protocol message batches even when attachments is null")
    func nativePayloadDecodingWithNullAttachments() {
        let json = """
        [
          {
            "remoteID": "m1",
            "conversationRemoteID": "123@s.whatsapp.net",
            "senderID": "123@s.whatsapp.net",
            "senderName": "Alice",
            "body": "Hello text only",
            "timestamp": 1765610000,
            "isOutgoing": false,
            "replyToMessageID": "",
            "attachments": null
          },
          {
            "remoteID": "m2",
            "conversationRemoteID": "123@s.whatsapp.net",
            "senderID": "me",
            "senderName": "You",
            "body": "Empty array",
            "timestamp": 1765610010,
            "isOutgoing": true,
            "replyToMessageID": "m1",
            "attachments": []
          },
          {
            "remoteID": "m3",
            "conversationRemoteID": "123@s.whatsapp.net",
            "senderID": "123@s.whatsapp.net",
            "senderName": "Alice",
            "body": "",
            "timestamp": 1765610020,
            "isOutgoing": false,
            "replyToMessageID": "",
            "attachments": [
              {
                "filename": "Contract.pdf",
                "mimeType": "application/pdf",
                "byteSize": 2048,
                "localPath": "/tmp/Contract.pdf"
              }
            ]
          }
        ]
        """

        let decoded = NativePayloadDecoder.decodeMessages(json: json)
        #expect(decoded.count == 3)
        #expect(decoded[0].body == "Hello text only")
        #expect(decoded[0].attachments.isEmpty)
        #expect(decoded[1].replyToMessageID == "m1")
        #expect(decoded[2].attachments.count == 1)
        #expect(decoded[2].attachments[0].filename == "Contract.pdf")
    }

    @Test("Decodes legacy MessageAttachment JSON without thumbnailPath/remotePayload and persists updated localPath")
    func attachmentPersistenceAndCompatibility() async throws {
        let legacyJSON = """
        [
          {
            "filename": "Dekont.pdf",
            "mimeType": "application/pdf",
            "byteSize": 52400
          }
        ]
        """
        let decodedLegacy = try JSONDecoder().decode([MessageAttachment].self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.count == 1)
        #expect(decodedLegacy[0].filename == "Dekont.pdf")
        #expect(decodedLegacy[0].localPath == nil)
        #expect(decodedLegacy[0].thumbnailPath == nil)
        #expect(decodedLegacy[0].remotePayload == nil)

        let nativeJSON = """
        [
          {
            "remoteID": "m-att",
            "conversationRemoteID": "123@s.whatsapp.net",
            "senderID": "123@s.whatsapp.net",
            "senderName": "Bob",
            "body": "",
            "timestamp": 1765610050,
            "isOutgoing": false,
            "replyToMessageID": "",
            "attachments": [
              {
                "filename": "Invoice.pdf",
                "mimeType": "application/pdf",
                "byteSize": 102400,
                "localPath": "",
                "thumbnailPath": "/tmp/thumb.jpg",
                "remotePayload": "{\\"directPath\\":\\"/v/t62/abc\\"}"
              }
            ]
          }
        ]
        """
        let accountID = UUID()
        let convID = UUID()
        let payloads = NativePayloadDecoder.decodeMessages(json: nativeJSON)
        let messages = NativeProtocolMapper.toMessages(payloads, accountID: accountID, conversationID: convID, providerID: .whatsapp)
        #expect(messages.count == 1)
        #expect(messages[0].attachments[0].localPath == nil)
        #expect(messages[0].attachments[0].thumbnailPath == "/tmp/thumb.jpg")
        #expect(messages[0].attachments[0].remotePayload?.contains("/v/t62/abc") == true)

        let store = try SQLiteStore(path: ":memory:")
        let acc = Account(id: accountID, providerID: .whatsapp, displayName: "WA", accountIdentifier: "+100")
        let conv = Conversation(id: convID, accountID: accountID, providerID: .whatsapp, remoteID: "123@s.whatsapp.net", title: "Bob")
        try await store.upsertAccount(acc)
        try await store.upsertConversation(conv)
        try await store.upsertMessages(messages)

        let updatedAtt = messages[0].attachments[0].updatingLocalPath("/tmp/Invoice.pdf")
        try await store.updateMessageAttachments(messageID: messages[0].id, attachments: [updatedAtt])

        let fetched = try await store.fetchMessages(conversationID: convID)
        #expect(fetched.count == 1)
        #expect(fetched[0].attachments.first?.localPath == "/tmp/Invoice.pdf")
        #expect(fetched[0].attachments.first?.thumbnailPath == "/tmp/thumb.jpg")
        #expect(fetched[0].attachments.first?.remotePayload?.contains("/v/t62/abc") == true)
    }

    @Test("Decodes quoted reply context, reactions, and supports applyReaction + deleteMessage in SQLiteStore")
    func quotedRepliesReactionsAndDeletion() async throws {
        let json = """
        [
          {
            "remoteID": "m-reply",
            "conversationRemoteID": "123@s.whatsapp.net",
            "senderID": "456@s.whatsapp.net",
            "senderName": "Bob",
            "body": "Looks good!",
            "timestamp": 1765610100,
            "isOutgoing": false,
            "replyToMessageID": "m-orig",
            "replyToSenderName": "Alice",
            "replyToPreview": "Please review Contract.pdf",
            "attachments": [],
            "reactions": [
              {
                "conversationRemoteID": "123@s.whatsapp.net",
                "targetMessageRemoteID": "m-reply",
                "emoji": "👍",
                "senderID": "789@s.whatsapp.net",
                "senderName": "Alice",
                "isFromMe": false,
                "timestamp": 1765610110
              }
            ]
          }
        ]
        """
        let accountID = UUID()
        let convID = UUID()
        let payloads = NativePayloadDecoder.decodeMessages(json: json)
        let messages = NativeProtocolMapper.toMessages(payloads, accountID: accountID, conversationID: convID, providerID: .whatsapp)
        #expect(messages.count == 1)
        #expect(messages[0].replyToSenderName == "Alice")
        #expect(messages[0].replyToPreview == "Please review Contract.pdf")
        #expect(messages[0].reactions.count == 1)
        #expect(messages[0].reactions[0].emoji == "👍")

        let reactionJSON = """
        {
          "conversationRemoteID": "123@s.whatsapp.net",
          "targetMessageRemoteID": "m-reply",
          "emoji": "❤️",
          "senderID": "me",
          "senderName": "You",
          "isFromMe": true,
          "timestamp": 1765610120
        }
        """
        let decodedReaction = NativePayloadDecoder.decodeReaction(json: reactionJSON)
        #expect(decodedReaction?.emoji == "❤️")

        let store = try SQLiteStore(path: ":memory:")
        let acc = Account(id: accountID, providerID: .whatsapp, displayName: "WA", accountIdentifier: "+100")
        let conv = Conversation(id: convID, accountID: accountID, providerID: .whatsapp, remoteID: "123@s.whatsapp.net", title: "Bob")
        try await store.upsertAccount(acc)
        try await store.upsertConversation(conv)
        try await store.upsertMessages(messages)

        // Add own reaction
        let ownAdd = MessageReaction(emoji: "❤️", senderID: "me", senderName: "You", isFromMe: true)
        let touchedConv = try await store.applyReaction(accountID: accountID, targetMessageRemoteID: "m-reply", reaction: ownAdd)
        #expect(touchedConv == convID)
        var loaded = try await store.fetchMessages(conversationID: convID)
        #expect(loaded[0].reactions.count == 2)
        #expect(loaded[0].reactions.contains(where: { $0.isFromMe && $0.emoji == "❤️" }))

        // Replace own reaction
        let ownReplace = MessageReaction(emoji: "🔥", senderID: "me", senderName: "You", isFromMe: true)
        _ = try await store.applyReaction(accountID: accountID, targetMessageRemoteID: "m-reply", reaction: ownReplace)
        loaded = try await store.fetchMessages(conversationID: convID)
        #expect(loaded[0].reactions.count == 2)
        #expect(loaded[0].reactions.contains(where: { $0.isFromMe && $0.emoji == "🔥" }))

        // Remove own reaction via empty emoji
        let ownRemove = MessageReaction(emoji: "", senderID: "me", senderName: "You", isFromMe: true)
        _ = try await store.applyReaction(accountID: accountID, targetMessageRemoteID: "m-reply", reaction: ownRemove)
        loaded = try await store.fetchMessages(conversationID: convID)
        #expect(loaded[0].reactions.count == 1)
        #expect(loaded[0].reactions[0].emoji == "👍")

        // Delete by remoteID
        let delConv = try await store.deleteMessage(accountID: accountID, remoteID: "m-reply")
        #expect(delConv == convID)
        loaded = try await store.fetchMessages(conversationID: convID)
        #expect(loaded.isEmpty)
    }

    @Test("Decodes receipts and tracks message delivery/read progression without downgrading")
    func deliveryAndReadReceipts() async throws {
        let receiptJSON = """
        {
          "conversationRemoteID": "123@s.whatsapp.net",
          "messageRemoteIDs": ["wa-1", "wa-2"],
          "status": "read"
        }
        """
        let decodedReceipt = NativePayloadDecoder.decodeReceipt(json: receiptJSON)
        #expect(decodedReceipt?.status == "read")
        #expect(decodedReceipt?.messageRemoteIDs == ["wa-1", "wa-2"])

        let accountID = UUID()
        let convID = UUID()
        let store = try SQLiteStore(path: ":memory:")
        let acc = Account(id: accountID, providerID: .telegram, displayName: "TG", accountIdentifier: "@me")
        let conv = Conversation(id: convID, accountID: accountID, providerID: .telegram, remoteID: "tg-peer:555", title: "Peer")
        try await store.upsertAccount(acc)
        try await store.upsertConversation(conv)

        let msgs = [
            Message(conversationID: convID, accountID: accountID, providerID: .telegram, remoteID: "tg-100", senderID: "me", senderName: "You", body: "One", isOutgoing: true, deliveryStatus: .sent),
            Message(conversationID: convID, accountID: accountID, providerID: .telegram, remoteID: "tg-105", senderID: "me", senderName: "You", body: "Two", isOutgoing: true, deliveryStatus: .sent),
            Message(conversationID: convID, accountID: accountID, providerID: .telegram, remoteID: "tg-110", senderID: "me", senderName: "You", body: "Three", isOutgoing: true, deliveryStatus: .sent)
        ]
        try await store.upsertMessages(msgs)

        // Upgrade delivered -> read, verify never downgrades read -> delivered
        let updated1 = try await store.updateDeliveryStatus(accountID: accountID, remoteIDs: ["tg-100"], status: .delivered)
        #expect(updated1.contains(convID))
        _ = try await store.updateDeliveryStatus(accountID: accountID, remoteIDs: ["tg-100"], status: .read)
        let downgradeAttempt = try await store.updateDeliveryStatus(accountID: accountID, remoteIDs: ["tg-100"], status: .delivered)
        #expect(downgradeAttempt.isEmpty)

        // Mark outgoing messages <= tg-105 as read (like Telegram ReadHistoryOutbox)
        let tgConv = try await store.markOutgoingReadUpTo(accountID: accountID, conversationRemoteID: "tg-peer:555", maxNumericMessageID: 105)
        #expect(tgConv == convID)

        let fetched = try await store.fetchMessages(conversationID: convID)
        #expect(fetched.count == 3)
        #expect(fetched[0].deliveryStatus == .read)
        #expect(fetched[1].deliveryStatus == .read)
        #expect(fetched[2].deliveryStatus == .sent)

        // Deleting newest remote message refreshes conversation preview to previous message
        let deletedConv = try await store.deleteMessage(accountID: accountID, remoteID: "tg-110")
        #expect(deletedConv == convID)
        let convs = try await store.fetchConversations(accountID: accountID)
        #expect(convs.first?.lastMessagePreview == "Two")
    }

    @Test("Persists conversation archive state across upserts and supports replaceReactions")
    func archiveAndReplaceReactionsPersistence() async throws {
        let accountID = UUID()
        let convID = UUID()
        let store = try SQLiteStore(path: ":memory:")
        let acc = Account(id: accountID, providerID: .email, displayName: "Work Email", accountIdentifier: "me@example.com")
        let conv = Conversation(id: convID, accountID: accountID, providerID: .email, remoteID: "sender@example.com", title: "Sender", lastMessagePreview: "Initial")
        try await store.upsertAccount(acc)
        try await store.upsertConversation(conv)

        try await store.setConversationArchived(conversationID: convID, archived: true)
        var fetched = try await store.fetchConversations(accountID: accountID)
        #expect(fetched.first?.isArchived == true)

        // Plain upsert (e.g. incoming live preview update) must preserve isArchived
        let updated = Conversation(id: convID, accountID: accountID, providerID: .email, remoteID: "sender@example.com", title: "Sender", lastMessagePreview: "New email")
        try await store.upsertConversation(updated)
        fetched = try await store.fetchConversations(accountID: accountID)
        #expect(fetched.first?.isArchived == true)
        #expect(fetched.first?.lastMessagePreview == "New email")

        // Unarchive by accountID + remoteID
        try await store.setConversationArchived(accountID: accountID, remoteID: "sender@example.com", archived: false)
        fetched = try await store.fetchConversations(accountID: accountID)
        #expect(fetched.first?.isArchived == false)

        // Verify decodeReactions & replaceReactions
        let msg = Message(conversationID: convID, accountID: accountID, providerID: .email, remoteID: "tg-42", senderID: "s", senderName: "Sender", body: "Hi")
        try await store.upsertMessages([msg])
        let rxJSON = """
        [
          {"conversationRemoteID":"tg-peer:1","targetMessageRemoteID":"tg-42","emoji":"👍","senderID":"u1","senderName":"Alice","isFromMe":false,"timestamp":1765610000},
          {"conversationRemoteID":"tg-peer:1","targetMessageRemoteID":"tg-42","emoji":"🔥","senderID":"me","senderName":"You","isFromMe":true,"timestamp":1765610005}
        ]
        """
        let decoded = NativePayloadDecoder.decodeReactions(json: rxJSON).map { $0.toMessageReaction() }
        try await store.replaceReactions(accountID: accountID, targetMessageRemoteID: "tg-42", reactions: decoded)
        var msgs = try await store.fetchMessages(conversationID: convID)
        #expect(msgs.first?.reactions.count == 2)

        // Empty array replaces reactions cleanly
        try await store.replaceReactions(accountID: accountID, targetMessageRemoteID: "tg-42", reactions: [])
        msgs = try await store.fetchMessages(conversationID: convID)
        #expect(msgs.first?.reactions.isEmpty == true)
    }

    @Test("Formats conversation dates cleanly across 24h, 7d, 1y, and multi-year ranges with locale")
    func conversationDateFormatting() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 13, hour: 13, minute: 15))!

        let twoHoursAgo = cal.date(byAdding: .hour, value: -2, to: now)!
        let threeDaysAgo = cal.date(byAdding: .day, value: -3, to: now)!
        let twoMonthsAgo = cal.date(from: DateComponents(year: 2026, month: 10, day: 1, hour: 10, minute: 0))!
        let overOneYearAgo = cal.date(from: DateComponents(year: 2025, month: 10, day: 1, hour: 10, minute: 0))!

        let ru = Locale(identifier: "ru_RU")
        #expect(ConversationDateFormatter.format(twoHoursAgo, now: now, locale: ru, calendar: cal) == "11:15")
        let ruWeekday = ConversationDateFormatter.format(threeDaysAgo, now: now, locale: ru, calendar: cal)
        #expect(!ruWeekday.isEmpty)
        #expect(!ruWeekday.contains(":"))
        #expect(ConversationDateFormatter.format(twoMonthsAgo, now: now, locale: ru, calendar: cal) == "01.10")
        #expect(ConversationDateFormatter.format(overOneYearAgo, now: now, locale: ru, calendar: cal) == "01.10.2025")

        let us = Locale(identifier: "en_US")
        let usToday = ConversationDateFormatter.format(twoHoursAgo, now: now, locale: us, calendar: cal)
        #expect(usToday.contains("11:15"))
        #expect(ConversationDateFormatter.format(twoMonthsAgo, now: now, locale: us, calendar: cal) == "10/01")
        #expect(ConversationDateFormatter.format(overOneYearAgo, now: now, locale: us, calendar: cal) == "10/01/2025")
        #expect(ConversationDateFormatter.format(Date(timeIntervalSince1970: 0), now: now, locale: us, calendar: cal) == "")
    }

    @Test("Partitions attachment batches by count and byte size and validates provider limits")
    func attachmentLimitsAndBatchPartitioning() {
        let registry = ProviderRegistry()
        ProviderBootstrap.registerAll(into: registry)

        let descriptors = registry.allDescriptors()
        #expect(descriptors.count == 13)
        for desc in descriptors {
            #expect(desc.attachmentLimits.maxFilesPerBatch >= 1)
            #expect(desc.attachmentLimits.maxFileSizeBytes > 0)
            #expect(desc.attachmentLimits.maxImageSizeBytes > 0)
            #expect(desc.attachmentLimits.maxBatchTotalBytes >= desc.attachmentLimits.maxFileSizeBytes)
        }

        // Verify Telegram and WhatsApp specific caps
        #expect(registry.descriptor(for: .telegram)?.attachmentLimits.maxFilesPerBatch == 10)
        #expect(registry.descriptor(for: .telegram)?.attachmentLimits.maxImageSizeBytes == 10_000_000)
        #expect(registry.descriptor(for: .whatsapp)?.attachmentLimits.maxFilesPerBatch == 30)

        // Split by maxFilesPerBatch (12 items into 10 + 2)
        let countLimits = ProviderAttachmentLimits(
            maxFileSizeBytes: 10_000_000,
            maxImageSizeBytes: 10_000_000,
            maxFilesPerBatch: 10,
            maxBatchTotalBytes: 100_000_000
        )
        let twelveItems = (0..<12).map { ($0, Int64(1_000_000)) }
        let byCount = countLimits.partitionIntoBatches(twelveItems, byteSize: { $0.1 })
        #expect(byCount.count == 2)
        #expect(byCount[0].count == 10)
        #expect(byCount[1].count == 2)

        // Split by maxBatchTotalBytes (3 x 12 MB with 25 MB batch limit -> [24 MB, 12 MB])
        let emailLimits = ProviderAttachmentLimits.default
        let threeLarge = (0..<3).map { ($0, Int64(12_000_000)) }
        let byBytes = emailLimits.partitionIntoBatches(threeLarge, byteSize: { $0.1 })
        #expect(byBytes.count == 2)
        #expect(byBytes[0].count == 2)
        #expect(byBytes[1].count == 1)
    }
}
