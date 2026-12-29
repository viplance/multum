import Foundation

/// A request identity changes when its source text or requested language changes.
public struct MessageTranslationIdentity: Hashable, Sendable {
    public let messageID: UUID
    public let sourceBody: String
    public let targetLanguage: String

    public init(message: Message, targetLanguage: String) {
        messageID = message.id
        sourceBody = message.body
        self.targetLanguage = targetLanguage
    }
}

public enum MessageTranslationPolicy {
    /// Resolve once for the whole chat, then persist the result. A short individual message
    /// must never override the chat's chosen source language.
    public static func chatSourceLanguage(stored: String?, detectedFromChat: String?) -> String? {
        if let stored = stored?.trimmingCharacters(in: .whitespacesAndNewlines),
           !stored.isEmpty, stored != "auto" { return stored }
        return detectedFromChat
    }

    public static func cachedTranslation(for message: Message, targetLanguage: String?) -> String? {
        guard let targetLanguage, !targetLanguage.isEmpty,
              message.translatedLanguage == targetLanguage,
              let text = message.translatedBody?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    public static func needsTranslation(_ message: Message, targetLanguage: String) -> Bool {
        !targetLanguage.isEmpty
            && !message.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && cachedTranslation(for: message, targetLanguage: targetLanguage) == nil
    }
}
