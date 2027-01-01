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
        // A reaction can bump lastMessageAt and replace lastMessagePreview (e.g. "sender: ❤️")
        // without creating a new message row. If any displayed message already has that reaction,
        // it is visibly displayed on screen.
        if contentMessages.contains(where: { msg in
            msg.reactions.contains(where: { !$0.emoji.isEmpty && preview.contains($0.emoji) })
        }) {
            return true
        }
        // WhatsApp can also produce a sender-only preview like "Zeynep Yaren:" when the latest
        // activity has no body text (e.g. a reaction or empty stub). If any displayed message already
        // has reactions displayed on screen, allow marking the conversation read.
        if preview.hasSuffix(":"), contentMessages.contains(where: { !$0.reactions.isEmpty }) {
            return true
        }
        return false
    }
}
