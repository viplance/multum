import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

@Suite("Optimistic chat updates")
struct OptimisticUpdatesTests {
    @Test("All providers keep outgoing row identity when confirmation follows a server echo")
    func confirmationPreservesIdentity() async throws {
        for name in ["teams", "telegram", "whatsapp", "facebook", "googleChat", "linkedin", "email", "zoom"] {
            let provider = ProviderID(rawValue: name)
            let store = try SQLiteStore(path: ":memory:")
            let account = Account(providerID: provider, displayName: "Test", accountIdentifier: "self")
            let chat = Conversation(accountID: account.id, providerID: provider, remoteID: "chat", title: "Test")
            try await store.upsertAccount(account)
            try await store.upsertConversation(chat)
            func message(id: UUID = UUID(), remoteID: String, status: MessageDeliveryStatus) -> Message {
                Message(id: id, conversationID: chat.id, accountID: account.id, providerID: provider,
                        remoteID: remoteID, senderID: "self", senderName: "You", body: "sent text",
                        isOutgoing: true, deliveryStatus: status)
            }
            let local = message(remoteID: "local-send", status: .sending)
            try await store.upsertMessages([local])
            try await store.upsertMessages([message(remoteID: "server-id", status: .sent)])
            let confirmed = message(id: local.id, remoteID: "server-id", status: .sent)
            try await store.confirmOutgoingMessage(confirmed, oldRemoteID: local.remoteID)
            var saved = try await store.fetchMessages(conversationID: chat.id)
            #expect(saved.count == 1)
            #expect(saved.first?.id == local.id)
            #expect(saved.first?.remoteID == "server-id")
            try await store.upsertMessages([message(remoteID: "server-id", status: .delivered)])
            saved = try await store.fetchMessages(conversationID: chat.id)
            #expect(saved.first?.id == local.id)
            #expect(saved.first?.deliveryStatus == .delivered)
            #expect(try await store.searchConversationIDs(query: "sent").contains(chat.id))
        }
    }

    @Test("Reaction snapshots cannot undo in-flight changes; failure restores only our reaction")
    func reactionConfirmationAndRollback() async throws {
        for name in ["teams", "telegram", "whatsapp", "facebook", "googleChat", "linkedin", "email", "zoom"] {
            let provider = ProviderID(rawValue: name)
            let store = try SQLiteStore(path: ":memory:")
            let account = Account(providerID: provider, displayName: "Test", accountIdentifier: "self")
            let chat = Conversation(accountID: account.id, providerID: provider, remoteID: "chat", title: "Test")
            try await store.upsertAccount(account)
            try await store.upsertConversation(chat)
            func reaction(_ emoji: String, mine: Bool = true) -> MessageReaction {
                MessageReaction(emoji: emoji, senderID: mine ? "self" : "peer", senderName: "Test", isFromMe: mine, timestamp: Date())
            }
            func snapshot(_ reactions: [MessageReaction]) -> Message {
                Message(conversationID: chat.id, accountID: account.id, providerID: provider, remoteID: "message",
                        senderID: "peer", senderName: "Peer", body: "test", reactions: reactions)
            }
            try await store.upsertMessages([snapshot([])])
            let first = UUID()
            try await store.beginReaction(accountID: account.id, remoteID: "message", reaction: reaction("👍"), operationID: first)
            try await store.upsertMessages([snapshot([reaction("❤️", mine: false)])])
            var saved = try #require(try await store.fetchMessages(conversationID: chat.id).first)
            #expect(saved.reactions.contains { $0.isFromMe && $0.emoji == "👍" })
            try await store.applyReaction(accountID: account.id, targetMessageRemoteID: "message", reaction: reaction(""))
            saved = try #require(try await store.fetchMessages(conversationID: chat.id).first)
            #expect(saved.reactions.contains { $0.isFromMe && $0.emoji == "👍" })
            try await store.finishReaction(accountID: account.id, remoteID: "message", operationID: first)
            try await store.replaceReactions(accountID: account.id, targetMessageRemoteID: "message", reactions: [reaction("❤️", mine: false)])
            saved = try #require(try await store.fetchMessages(conversationID: chat.id).first)
            #expect(saved.reactions.contains { $0.isFromMe && $0.emoji == "👍" })
            // A matching server snapshot acknowledges the operation.
            try await store.replaceReactions(accountID: account.id, targetMessageRemoteID: "message", reactions: [reaction("👍"), reaction("❤️", mine: false)])
            try await store.replaceReactions(accountID: account.id, targetMessageRemoteID: "message", reactions: [])
            saved = try #require(try await store.fetchMessages(conversationID: chat.id).first)
            #expect(saved.reactions.isEmpty)
            try await store.replaceReactions(accountID: account.id, targetMessageRemoteID: "message", reactions: [reaction("👍")])
            let second = UUID()
            try await store.beginReaction(accountID: account.id, remoteID: "message", reaction: reaction(""), operationID: second)
            try await store.upsertMessages([snapshot([reaction("👍"), reaction("🔥", mine: false)])])
            saved = try #require(try await store.fetchMessages(conversationID: chat.id).first)
            #expect(!saved.reactions.contains { $0.isFromMe })
            // An old failure cannot roll back a newer action.
            try await store.finishReaction(accountID: account.id, remoteID: "message", operationID: first, rollback: reaction(""))
            try await store.finishReaction(accountID: account.id, remoteID: "message", operationID: second, rollback: reaction("👍"))
            saved = try #require(try await store.fetchMessages(conversationID: chat.id).first)
            #expect(saved.reactions.contains { $0.isFromMe && $0.emoji == "👍" })
            #expect(saved.reactions.contains { !$0.isFromMe && $0.emoji == "🔥" })
        }
    }

    @Test("Teams confirmation prefers the actual server ID over arrival time")
    func teamsConfirmationID() throws {
        #expect(try TeamsChatServiceClient.sentMessageID(["id": "server-id"], arrivalMillis: 1234) == "server-id")
        #expect(try TeamsChatServiceClient.sentMessageID(["id": 5678], arrivalMillis: 1234) == "5678")
        #expect(try TeamsChatServiceClient.sentMessageID([:], arrivalMillis: 1234) == "1234")
        #expect(throws: (any Error).self) { try TeamsChatServiceClient.sentMessageID([:], arrivalMillis: nil) }
    }

    @Test("Teams missing credentials and unsupported reactions fail explicitly")
    func unavailableReactionsFail() async throws {
        let account = Account(providerID: .teams, displayName: "Test", accountIdentifier: "self")
        let chat = Conversation(accountID: account.id, providerID: .teams, remoteID: "chat", title: "Test")
        let message = Message(conversationID: chat.id, accountID: account.id, providerID: .teams, remoteID: "message", senderID: "peer", senderName: "Peer", body: "test")
        await #expect(throws: (any Error).self) {
            try await TeamsProvider().toggleReaction(account: account, conversation: chat, message: message, emoji: "👍", credentials: .empty)
        }
        await #expect(throws: (any Error).self) {
            try await FacebookProvider().toggleReaction(account: account, conversation: chat, message: message, emoji: "👍", credentials: .empty)
        }
    }
}
