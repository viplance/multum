import Foundation

/// Background refreshes supplement the visible history. Clearing a chat and
/// confirmed deletions are explicit operations, not empty-page side effects.
public enum MessageStreamUpdatePolicy {
    public static func backgroundSnapshot(_ loaded: [Message], preserving visible: [Message]) -> [Message] {
        loaded.isEmpty && !visible.isEmpty ? visible : loaded
    }

    public static func hasNewTail(previous: Message?, current: Message?) -> Bool {
        guard let current else { return false }
        guard let previous else { return true }
        if previous.id == current.id { return false }
        if previous.accountID == current.accountID && previous.remoteID == current.remoteID { return false }
        if previous.accountID == current.accountID, previous.conversationID == current.conversationID,
           previous.remoteID.hasPrefix("local-"), !current.remoteID.hasPrefix("local-"),
           previous.isOutgoing, current.isOutgoing,
           previous.body == current.body,
           previous.attachments.map(\.filename) == current.attachments.map(\.filename),
           abs(previous.timestamp.timeIntervalSince(current.timestamp)) < 120 { return false }
        return current.timestamp >= previous.timestamp
    }
}
