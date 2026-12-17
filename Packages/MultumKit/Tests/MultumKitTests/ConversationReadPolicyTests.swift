import Foundation
import Testing
@testable import MultumCore

@Suite("Visible Message Read Policy")
struct ConversationReadPolicyTests {
    @Test("Empty, failed and partial loads cannot clear an unread chat")
    func unreadContentMustBeVisible() {
        let account = UUID()
        let conversation = Conversation(accountID: account, providerID: .facebook, remoteID: "test", title: "Test", unreadCount: 1, lastMessageAt: Date(timeIntervalSince1970: 2000))
        func message(_ body: String, _ time: Double) -> Message {
            Message(conversationID: conversation.id, accountID: account, providerID: .facebook, remoteID: "m", senderID: "peer", senderName: "Peer", body: body, timestamp: Date(timeIntervalSince1970: time))
        }
        #expect(!ConversationReadPolicy.canMarkRead(conversation, messages: []))
        #expect(!ConversationReadPolicy.canMarkRead(conversation, messages: [message("older", 1000)]))
        #expect(!ConversationReadPolicy.canMarkRead(conversation, messages: [message("", 2000)]))
        #expect(ConversationReadPolicy.canMarkRead(conversation, messages: [message("loaded", 2000)]))
        #expect(ConversationReadPolicy.canMarkRead(conversation, messages: [message("loaded", 1999.5)]))

        let skewedConv = Conversation(
            accountID: account,
            providerID: .linkedin,
            remoteID: "li:test",
            title: "LinkedIn Member",
            unreadCount: 1,
            lastMessageAt: Date(timeIntervalSince1970: 1554902387),
            lastMessagePreview: "Good morning, I am writing to You..."
        )
        let skewedMsg = message("Good morning, I am writing to You because I have an offer.", 1554902308)
        #expect(ConversationReadPolicy.canMarkRead(skewedConv, messages: [skewedMsg]))
    }
}
