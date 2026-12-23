import Foundation
import Testing
@testable import MultumCore

@Suite("Optimistic message mutations")
struct MessageMutationTests {
    private func fixture(providerID: ProviderID = .teams) async throws -> (SQLiteStore, Message) {
        let store = try SQLiteStore()
        let account = Account(providerID: providerID, displayName: "Test", accountIdentifier: "test")
        try await store.upsertAccount(account)
        let conversation = Conversation(accountID: account.id, providerID: providerID, remoteID: "chat", title: "Test")
        try await store.upsertConversation(conversation)
        let message = Message(conversationID: conversation.id, accountID: account.id, providerID: providerID,
                              remoteID: "message", senderID: "sender", senderName: "Sender", body: "originalword",
                              timestamp: Date(timeIntervalSince1970: 1_000_000))
        try await store.upsertMessages([message])
        return (store, message)
    }

    @Test("Delete hides immediately, ignores stale sync and restores the original on failure",
          arguments: [ProviderID.teams, .telegram, .whatsapp, .linkedin, .googleChat, .facebook, .email, .zoom])
    func deleteRollback(providerID: ProviderID) async throws {
        let (store, original) = try await fixture(providerID: providerID)
        let id = UUID()
        try await store.beginMessageMutation(message: original, mutation: .delete, operationID: id)
        #expect(try await store.fetchMessages(conversationID: original.conversationID).isEmpty)
        try await store.upsertMessages([original])
        #expect(try await store.fetchMessages(conversationID: original.conversationID).isEmpty)
        try await store.finishMessageMutation(message: original, mutation: .delete, operationID: id, rollback: true)
        #expect(try await store.fetchMessages(conversationID: original.conversationID) == [original])
        #expect(try await store.searchConversationIDs(query: "originalword").contains(original.conversationID))
    }

    @Test("All source messages in a media gallery stay hidden together and roll back together")
    func galleryDeletion() async throws {
        let (store, original) = try await fixture(providerID: .telegram)
        let media = (0..<3).map { index in
            Message(conversationID: original.conversationID, accountID: original.accountID, providerID: .telegram,
                    remoteID: "photo-\(index)", senderID: "sender", senderName: "Sender", body: "",
                    timestamp: original.timestamp.addingTimeInterval(Double(index + 1)),
                    attachments: [MessageAttachment(filename: "photo-\(index).jpg", mimeType: "image/jpeg")])
        }
        try await store.upsertMessages(media)
        let group = try #require(MediaGalleryGrouper.groupMessages(media).first)
        #expect(group.messages.count == 3)
        #expect(group.galleryItems.count == 3)
        let operation = UUID()
        for message in group.messages {
            try await store.beginMessageMutation(message: message, mutation: .delete, operationID: operation)
        }
        try await store.upsertMessages(media)
        #expect(try await store.fetchMessages(conversationID: original.conversationID).map(\.id) == [original.id])
        for message in group.messages {
            try await store.finishMessageMutation(message: message, mutation: .delete, operationID: operation, rollback: true)
        }
        #expect(try await store.fetchMessages(conversationID: original.conversationID).count == 4)
        let retry = UUID()
        for message in group.messages {
            try await store.beginMessageMutation(message: message, mutation: .delete, operationID: retry)
            try await store.finishMessageMutation(message: message, mutation: .delete, operationID: retry)
        }
        try await store.upsertMessages(media)
        #expect(try await store.fetchMessages(conversationID: original.conversationID).map(\.id) == [original.id])
    }

    @Test("Confirmed deletion cannot be resurrected by an in-flight snapshot")
    func deleteCommit() async throws {
        let (store, original) = try await fixture()
        let id = UUID()
        try await store.beginMessageMutation(message: original, mutation: .delete, operationID: id)
        try await store.finishMessageMutation(message: original, mutation: .delete, operationID: id)
        try await store.upsertMessages([original])
        #expect(try await store.fetchMessages(conversationID: original.conversationID).isEmpty)
        #expect(try await store.searchConversationIDs(query: "originalword").isEmpty)
    }

    @Test("Edit survives stale sync and failure rolls back body, edited flag and search index")
    func editRollback() async throws {
        let (store, original) = try await fixture()
        let id = UUID()
        try await store.beginMessageMutation(message: original, mutation: .body("replacementword"), operationID: id)
        try await store.upsertMessages([original])
        #expect(try await store.fetchMessages(conversationID: original.conversationID).first?.body == "replacementword")
        #expect(try await store.searchConversationIDs(query: "replacementword").contains(original.conversationID))
        try await store.finishMessageMutation(message: original, mutation: .body("replacementword"), operationID: id, rollback: true)
        #expect(try await store.fetchMessages(conversationID: original.conversationID) == [original])
        #expect(try await store.searchConversationIDs(query: "replacementword").isEmpty)
    }

    @Test("Rolling back pin preserves a concurrent edit and reaction")
    func independentFields() async throws {
        let (store, original) = try await fixture()
        let edit = UUID(), pin = UUID()
        try await store.beginMessageMutation(message: original, mutation: .body("edited"), operationID: edit)
        try await store.beginMessageMutation(message: original, mutation: .pinned(true), operationID: pin)
        let reaction = MessageReaction(emoji: "👍", senderID: "other", senderName: "Other", isFromMe: false)
        try await store.upsertMessages([original.updatingReactions([reaction])])
        try await store.finishMessageMutation(message: original, mutation: .pinned(true), operationID: pin, rollback: true)
        let loaded = try #require(await store.fetchMessages(conversationID: original.conversationID).first)
        #expect(loaded.body == "edited")
        #expect(!loaded.isPinned)
        #expect(loaded.reactions == [reaction])
    }

    @Test("Queued edits roll back to the last confirmed text rather than a stale menu snapshot")
    func sequentialEdits() async throws {
        let (store, original) = try await fixture()
        let first = UUID(), second = UUID()
        try await store.beginMessageMutation(message: original, mutation: .body("first"), operationID: first)
        try await store.finishMessageMutation(message: original, mutation: .body("first"), operationID: first)
        let baseline = try await store.beginMessageMutation(message: original, mutation: .body("second"), operationID: second)
        #expect(baseline.body == "first")
        try await store.finishMessageMutation(message: original, mutation: .body("second"), operationID: second, rollback: true)
        #expect(try await store.fetchMessages(conversationID: original.conversationID).first?.body == "first")
        try await store.upsertMessages([original])
        #expect(try await store.fetchMessages(conversationID: original.conversationID).first?.body == "first")
    }

    @Test("Old completions cannot roll back a newer operation")
    func obsoleteCompletion() async throws {
        let (store, original) = try await fixture()
        let first = UUID(), second = UUID()
        try await store.beginMessageMutation(message: original, mutation: .pinned(true), operationID: first)
        try await store.beginMessageMutation(message: original, mutation: .pinned(false), operationID: second)
        try await store.finishMessageMutation(message: original, mutation: .pinned(true), operationID: first, rollback: true)
        #expect(try await store.fetchMessages(conversationID: original.conversationID).first?.isPinned == false)
    }

    @Test("A delayed native pin event cannot undo a successful local action")
    func targetedPinEvent() async throws {
        let (store, original) = try await fixture()
        let id = UUID()
        try await store.beginMessageMutation(message: original, mutation: .pinned(true), operationID: id)
        try await store.setMessagePinned(id: original.id, pinned: false)
        try await store.finishMessageMutation(message: original, mutation: .pinned(true), operationID: id)
        #expect(try await store.fetchMessages(conversationID: original.conversationID).first?.isPinned == true)
    }

    @Test("Server acknowledgement releases the guard so future remote edits can arrive")
    func acknowledgement() async throws {
        let (store, original) = try await fixture()
        let id = UUID()
        try await store.beginMessageMutation(message: original, mutation: .body("local"), operationID: id)
        try await store.finishMessageMutation(message: original, mutation: .body("local"), operationID: id)
        try await store.upsertMessages([original.updatingBody("local")])
        try await store.upsertMessages([original.updatingBody("remote")])
        #expect(try await store.fetchMessages(conversationID: original.conversationID).first?.body == "remote")
    }

    @Test("A mutation does not affect the same remote ID in another account")
    func accountIsolation() async throws {
        let (store, original) = try await fixture()
        let account = Account(providerID: .teams, displayName: "Other", accountIdentifier: "other")
        try await store.upsertAccount(account)
        let conversation = Conversation(accountID: account.id, providerID: .teams, remoteID: "chat", title: "Other")
        try await store.upsertConversation(conversation)
        let other = Message(conversationID: conversation.id, accountID: account.id, providerID: .teams,
                            remoteID: original.remoteID, senderID: "other", senderName: "Other", body: "unaffected")
        try await store.upsertMessages([other])
        try await store.beginMessageMutation(message: original, mutation: .delete, operationID: UUID())
        try await store.upsertMessages([original, other])
        #expect(try await store.fetchMessages(conversationID: original.conversationID).isEmpty)
        #expect(try await store.fetchMessages(conversationID: conversation.id).first?.body == "unaffected")
    }

    @Test("Mutation projection composes fields and deletion takes precedence")
    func projection() async throws {
        let (_, original) = try await fixture()
        let edited = try #require(MessageMutation.body("changed").applying(to: original))
        let pinned = try #require(MessageMutation.pinned(true).applying(to: edited))
        #expect(pinned.body == "changed" && pinned.isPinned && pinned.isEdited)
        #expect(MessageMutation.delete.applying(to: pinned) == nil)
    }
}
