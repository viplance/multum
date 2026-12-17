import Foundation
import Testing
@testable import MultumCore

@Suite("Live conversation previews")
struct ConversationPreviewTests {
    @Test("New messages immediately update sidebar previews across providers",
          arguments: [ProviderID.teams, .telegram, .whatsapp, .googleChat, .linkedin, .facebook, .email, .zoom])
    func newMessage(provider: ProviderID) async throws {
        let store = try SQLiteStore()
        let account = Account(providerID: provider, displayName: "Test", accountIdentifier: "me")
        try await store.upsertAccount(account)
        var conversation = Conversation(accountID: account.id, providerID: provider, remoteID: "chat", title: "Test",
                                        lastMessageAt: Date(timeIntervalSince1970: 100), lastMessagePreview: "Old")
        try await store.upsertConversation(conversation)
        let message = Message(conversationID: conversation.id, accountID: account.id, providerID: provider,
                              remoteID: "new", senderID: "sender", senderName: "Alex", body: "New message",
                              timestamp: Date(timeIntervalSince1970: 200))
        try await store.upsertMessages([message])
        var saved = try #require(await store.fetchConversations().first)
        #expect(saved.lastMessagePreview == "New message")
        #expect(saved.lastMessageAt == message.timestamp)
        // An older history page must not replace the current preview.
        let older = Message(conversationID: conversation.id, accountID: account.id, providerID: provider,
                            remoteID: "older", senderID: "sender", senderName: "Alex", body: "History",
                            timestamp: Date(timeIntervalSince1970: 50))
        try await store.upsertMessages([older])
        // A stale conversation response can even use a new local UUID and the same timestamp.
        conversation = Conversation(accountID: account.id, providerID: provider, remoteID: "chat", title: "Test",
                                    lastMessageAt: message.timestamp, lastMessagePreview: "Stale list snippet")
        try await store.upsertConversation(conversation)
        saved = try #require(await store.fetchConversations().first)
        #expect(saved.id == message.conversationID)
        #expect(saved.lastMessagePreview == "New message")
        // A newer remote preview must survive a partially loaded local history.
        conversation.lastMessageAt = Date(timeIntervalSince1970: 300)
        conversation.lastMessagePreview = "Not loaded yet"
        try await store.upsertConversation(conversation)
        try await store.upsertMessages([older])
        saved = try #require(await store.fetchConversations().first)
        #expect(saved.lastMessagePreview == "Not loaded yet")
        #expect(saved.lastMessageAt == conversation.lastMessageAt)
    }

    @Test("Group previews retain sender labels and attachments get readable descriptions")
    func groupMediaPreview() async throws {
        let store = try SQLiteStore()
        let account = Account(providerID: .teams, displayName: "Test", accountIdentifier: "me")
        try await store.upsertAccount(account)
        let conversation = Conversation(accountID: account.id, providerID: .teams, remoteID: "group", title: "Group",
                                        isGroup: true, lastMessageAt: .distantPast)
        try await store.upsertConversation(conversation)
        let message = Message(conversationID: conversation.id, accountID: account.id, providerID: .teams,
                              remoteID: "image", senderID: "sender", senderName: "Alex", body: "",
                              timestamp: Date(timeIntervalSince1970: 200),
                              attachments: [MessageAttachment(filename: "photo.jpg", mimeType: "image/jpeg")])
        try await store.upsertMessages([message])
        let saved = try #require(await store.fetchConversations().first)
        #expect(saved.lastMessagePreview.hasPrefix("Alex: "))
        #expect(saved.lastMessagePreview.count > "Alex: ".count)
        try await store.upsertMessages([message.updatingBody("Edited caption")])
        #expect(try await store.fetchConversations().first?.lastMessagePreview == "Alex: Edited caption")
    }
}
