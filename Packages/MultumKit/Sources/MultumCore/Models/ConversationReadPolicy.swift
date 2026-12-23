import Foundation

/// Metadata alone is not evidence that the unread content was displayed.
public enum ConversationReadPolicy {
    public static func canMarkRead(_ conversation: Conversation, messages: [Message]) -> Bool {
        let contentMessages = messages.filter {
            !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !($0.subject ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !$0.attachments.isEmpty
        }
        guard let latestMessage = contentMessages.max(by: { $0.timestamp < $1.timestamp }) else {
            return false
        }
        if latestMessage.timestamp.timeIntervalSince1970 + 1 >= conversation.lastMessageAt.timeIntervalSince1970 {
            return true
        }
        // Providers such as LinkedIn can report a thread LastActivityAt newer than the latest
        // message's DeliveredAt. If the displayed latest message matches the conversation preview,
        // the unread message is visibly on screen and safe to mark read.
        let preview = conversation.lastMessagePreview
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let body = latestMessage.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if preview.count >= 8 && body.lowercased().hasPrefix(preview.prefix(32).lowercased()) {
            return true
        }
        return false
    }
}
