import Foundation

/// Metadata alone is not evidence that the unread content was displayed.
public enum ConversationReadPolicy {
    public static func canMarkRead(_ conversation: Conversation, messages: [Message]) -> Bool {
        guard let latest = messages.filter({ !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !$0.attachments.isEmpty }).map(\.timestamp).max() else { return false }
        return latest.timeIntervalSince1970 + 1 >= conversation.lastMessageAt.timeIntervalSince1970
    }
}
