import Foundation

/// Keeps visible outbox state ahead of delayed SQLite history snapshots.
public enum OutgoingMessageProjection {
    public static func messages(stored: [Message], pending: [Message], visibleConversationIDs: Set<UUID>) -> [Message] {
        let visible = pending.filter { visibleConversationIDs.contains($0.conversationID) }
        guard !visible.isEmpty else { return stored }
        var result = stored.filter { message in
            !visible.contains { $0.id == message.id || ($0.accountID == message.accountID && $0.remoteID == message.remoteID) }
        }
        result.append(contentsOf: visible)
        return result.sorted {
            if $0.timestamp != $1.timestamp { return $0.timestamp < $1.timestamp }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    public static func conversations(stored: [Conversation], pending: [UUID: Conversation]) -> [Conversation] {
        guard !pending.isEmpty else { return stored }
        return stored.map { original in
            var conversation = original
            if let outgoing = pending[original.id], outgoing.lastMessageAt >= original.lastMessageAt {
                conversation.lastMessageAt = outgoing.lastMessageAt
                conversation.lastMessagePreview = outgoing.lastMessagePreview
            }
            return conversation
        }.sorted {
            if $0.isPinned != $1.isPinned { return $0.isPinned }
            if $0.lastMessageAt != $1.lastMessageAt { return $0.lastMessageAt > $1.lastMessageAt }
            return $0.id.uuidString < $1.id.uuidString
        }
    }
}
