import Foundation
import Testing
@testable import MultumCore

@Suite("Pending outgoing UI")
struct OutgoingMessageProjectionTests {
    @Test("A send moves its chat immediately while retaining pinned order and fresher arrivals")
    func sidebarOrder() {
        let account = UUID()
        let older = Conversation(accountID: account, providerID: .telegram, remoteID: "old", title: "Older", lastMessageAt: Date(timeIntervalSince1970: 10))
        let newer = Conversation(accountID: account, providerID: .telegram, remoteID: "new", title: "Newer", lastMessageAt: Date(timeIntervalSince1970: 20))
        let pinned = Conversation(accountID: account, providerID: .telegram, remoteID: "pin", title: "Pinned", lastMessageAt: Date(timeIntervalSince1970: 1), isPinned: true)
        var outgoing = older
        outgoing.lastMessageAt = Date(timeIntervalSince1970: 30)
        outgoing.lastMessagePreview = "Sending now"
        let result = OutgoingMessageProjection.conversations(stored: [pinned, newer, older], pending: [older.id: outgoing])
        #expect(result.map(\.id) == [pinned.id, older.id, newer.id])
        #expect(result[1].lastMessagePreview == "Sending now")
        var arrival = older
        arrival.lastMessageAt = Date(timeIntervalSince1970: 40)
        arrival.lastMessagePreview = "New incoming"
        #expect(OutgoingMessageProjection.conversations(stored: [arrival], pending: [older.id: outgoing]).first?.lastMessagePreview == "New incoming")
    }

    @Test("A server acknowledgement cannot revert to clocks when a stale history snapshot arrives")
    func acknowledgedSend() {
        let account = UUID(), conversation = UUID()
        let queued = Message(conversationID: conversation, accountID: account, providerID: .telegram, remoteID: "tg-42", senderID: "me", senderName: "You", body: "Hello", timestamp: Date(), isOutgoing: true, deliveryStatus: .sending)
        let acknowledged = queued.updatingDeliveryStatus(.sent)
        let result = OutgoingMessageProjection.messages(stored: [queued], pending: [acknowledged], visibleConversationIDs: [conversation])
        #expect(result.count == 1)
        #expect(result.first?.deliveryStatus == .sent)
    }

    @Test("Pending sends remain visible in joined history before persistence, and are hidden in unrelated chats")
    func joinedOutbox() {
        let account = UUID(), first = UUID(), second = UUID()
        let pending = Message(conversationID: second, accountID: account, providerID: .googleChat, remoteID: "local-test", senderID: "me", senderName: "You", body: "Hello", timestamp: Date(), isOutgoing: true, deliveryStatus: .sending)
        #expect(OutgoingMessageProjection.messages(stored: [], pending: [pending], visibleConversationIDs: [first, second]).map(\.id) == [pending.id])
        #expect(OutgoingMessageProjection.messages(stored: [], pending: [pending], visibleConversationIDs: [first]).isEmpty)
    }
}
