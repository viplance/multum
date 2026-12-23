import Foundation

/// Inbox metadata is a signal to fetch content, never a replacement for it.
public enum ConversationRefreshPolicy {
    public static func shouldRefresh(_ current: Conversation, previous: Conversation?) -> Bool {
        guard !current.hasSubchats else { return false }
        guard let previous else { return current.unreadCount > 0 }
        return current.unreadCount > previous.unreadCount
            || current.lastMessageAt > previous.lastMessageAt
            || current.lastMessagePreview != previous.lastMessagePreview
    }
}
