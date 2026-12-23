import Foundation
import Testing
@testable import MultumCore

@Suite("Conversation refresh signals")
struct ConversationRefreshPolicyTests {
    @Test("Every provider refreshes unread and changed conversations without waiting for selection")
    func activitySignals() {
        for provider in [ProviderID.telegram, .teams, .googleChat, .email, .whatsapp, .facebook, .linkedin, ProviderID(rawValue: "future")] {
            let old = Conversation(accountID: UUID(), providerID: provider, remoteID: "chat", title: "Chat", lastMessageAt: Date(timeIntervalSince1970: 100))
            #expect(!ConversationRefreshPolicy.shouldRefresh(old, previous: nil))
            #expect(!ConversationRefreshPolicy.shouldRefresh(old, previous: old))
            var unread = old
            unread.unreadCount = 1
            #expect(ConversationRefreshPolicy.shouldRefresh(unread, previous: nil))
            #expect(ConversationRefreshPolicy.shouldRefresh(unread, previous: old))
            #expect(!ConversationRefreshPolicy.shouldRefresh(unread, previous: unread))
            var newer = unread
            newer.lastMessageAt = Date(timeIntervalSince1970: 101)
            #expect(ConversationRefreshPolicy.shouldRefresh(newer, previous: unread))
            var edited = unread
            edited.lastMessagePreview = "Changed message"
            #expect(ConversationRefreshPolicy.shouldRefresh(edited, previous: unread))
            var read = unread
            read.unreadCount = 0
            #expect(!ConversationRefreshPolicy.shouldRefresh(read, previous: unread))
        }
    }
}
