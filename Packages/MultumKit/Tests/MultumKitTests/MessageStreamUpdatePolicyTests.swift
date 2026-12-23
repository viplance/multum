import Foundation
import Testing
@testable import MultumCore

@Suite("Stable background message stream")
struct MessageStreamUpdatePolicyTests {
    private let account = UUID()
    private let conversation = UUID()
    private func message(id: UUID = UUID(), remoteID: String, time: TimeInterval = 1000, outgoing: Bool = true) -> Message {
        Message(id: id, conversationID: conversation, accountID: account, providerID: .googleChat, remoteID: remoteID,
                senderID: "sender", senderName: "Sender", body: "Hello", timestamp: Date(timeIntervalSince1970: time), isOutgoing: outgoing)
    }
    @Test("An empty background page preserves the visible conversation; explicit updates remain authoritative")
    func emptyPage() {
        let visible = [message(remoteID: "gchat-1")]
        #expect(MessageStreamUpdatePolicy.backgroundSnapshot([], preserving: visible) == visible)
        #expect(MessageStreamUpdatePolicy.backgroundSnapshot([], preserving: []).isEmpty)
        let changed = [visible[0].updatingReactions([MessageReaction(emoji: "👍", senderID: "peer", senderName: "Peer", isFromMe: false)])]
        #expect(MessageStreamUpdatePolicy.backgroundSnapshot(changed, preserving: visible) == changed)
    }
    @Test("Receipt, reaction, and server-echo identity reconciliation do not restart bottom scrolling")
    func confirmation() {
        let original = message(remoteID: "gchat-1")
        #expect(!MessageStreamUpdatePolicy.hasNewTail(previous: original, current: original.updatingDeliveryStatus(.read)))
        #expect(!MessageStreamUpdatePolicy.hasNewTail(previous: original, current: message(remoteID: "gchat-1")))
        #expect(!MessageStreamUpdatePolicy.hasNewTail(previous: message(remoteID: "local-send"), current: original))
        #expect(MessageStreamUpdatePolicy.hasNewTail(previous: original, current: message(remoteID: "gchat-2", time: 1001)))
        #expect(!MessageStreamUpdatePolicy.hasNewTail(previous: original, current: message(remoteID: "older", time: 900)))
    }
}
