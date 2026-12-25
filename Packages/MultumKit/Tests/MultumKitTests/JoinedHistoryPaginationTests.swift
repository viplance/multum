import Foundation
import Testing
@testable import MultumCore

@Suite("Joined history continuity")
struct JoinedHistoryPaginationTests {
    @Test("Global pages interleave sources, retain equal timestamps and stay stable after refresh")
    func interleavedPages() async throws {
        let store = try SQLiteStore(path: ":memory:")
        var all: [Message] = []
        var selected: [UUID] = []
        for (source, provider) in [ProviderID.googleChat, .telegram, .email, .email].enumerated() {
            let account = Account(providerID: provider, displayName: "Source \(source)", accountIdentifier: "test\(source)")
            let chat = Conversation(accountID: account.id, providerID: provider, remoteID: "chat", title: "Joined")
            try await store.upsertAccount(account)
            try await store.upsertConversation(chat)
            if source < 3 { selected.append(chat.id) }
            let rows = (0..<73).map { index in
                Message(conversationID: chat.id, accountID: account.id, providerID: provider,
                        remoteID: "message-\(index)", senderID: "peer", senderName: "Peer", body: "\(source):\(index)",
                        timestamp: Date(timeIntervalSince1970: Double(index / 3)))
            }
            try await store.upsertMessages(rows)
            if source < 3 { all += rows }
        }
        let expected = all.sorted {
            $0.timestamp == $1.timestamp ? $0.id.uuidString < $1.id.uuidString : $0.timestamp < $1.timestamp
        }
        var window = try await store.fetchMessages(conversationIDs: selected, limit: 20)
        #expect(window == Array(expected.suffix(20)))
        while let cursor = window.first {
            let page = try await store.fetchMessages(conversationIDs: selected, limit: 17, before: cursor)
            if page.isEmpty { break }
            #expect(Set(page.map(\.id)).isDisjoint(with: Set(window.map(\.id))))
            window = page + window
            let refreshed = try await store.fetchMessages(conversationIDs: selected, limit: window.count)
            #expect(refreshed == window)
        }
        #expect(window == expected)
        #expect(Set(window.map(\.id)).count == all.count)
        let empty = try await store.fetchMessages(conversationIDs: [], limit: 20)
        #expect(empty.isEmpty)
    }

    @Test("A bounded refresh retains the older window and applies changed rows")
    func boundedRefresh() {
        let account = UUID(), conversation = UUID()
        let old = (0..<80).map { index in
            Message(conversationID: conversation, accountID: account, providerID: .googleChat,
                    remoteID: "\(index)", senderID: "peer", senderName: "Peer", body: "Text",
                    timestamp: Date(timeIntervalSince1970: Double(index)))
        }
        let changed = old[79].updatingReactions([MessageReaction(emoji: "👍", senderID: "peer", senderName: "Peer", isFromMe: false)])
        let recent = Array(old.dropLast().suffix(19)) + [changed]
        let merged = MessageStreamUpdatePolicy.joinedSnapshot(recent, preserving: old)
        #expect(merged.count == old.count)
        #expect(merged.map(\.id) == old.map(\.id))
        #expect(merged.last?.reactions == changed.reactions)
        // Explicit removal updates the visible window separately.
        let afterDeletion = Array(old.dropFirst())
        let refreshed = MessageStreamUpdatePolicy.joinedSnapshot(Array(afterDeletion.suffix(20)), preserving: afterDeletion)
        #expect(!refreshed.contains(where: { $0.id == old[0].id }))
    }

    @Test("Expanding and splitting a gallery preserves its scroll target without duplicate row IDs")
    func stableGalleryTargets() {
        let account = UUID(), conversation = UUID()
        func photo(_ index: Int) -> Message {
            Message(conversationID: conversation, accountID: account, providerID: .telegram,
                    remoteID: "\(index)", senderID: "peer", senderName: "Peer", body: "",
                    timestamp: Date(timeIntervalSince1970: Double(index)),
                    attachments: [MessageAttachment(filename: "Photo.jpg", mimeType: "image/jpeg")])
        }
        let first = photo(1), last = photo(2)
        let previous = [MessageDisplayGroup(messages: [last])]
        let expanded = MediaGalleryGrouper.preservingIdentity(
            [MessageDisplayGroup(messages: [first, last])], from: previous, preferredID: last.id)
        #expect(expanded[0].id == last.id)
        let split = MediaGalleryGrouper.preservingIdentity(
            [MessageDisplayGroup(messages: [first]), MessageDisplayGroup(messages: [last])],
            from: expanded, preferredID: last.id)
        #expect(Set(split.map(\.id)).count == split.count)
        #expect(split.last?.id == last.id)
    }
}
