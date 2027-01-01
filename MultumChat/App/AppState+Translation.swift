import Foundation
import SwiftUI
import Translation
import MultumCore

/// AppState helpers for persisting cached translations and reading per-chat auto-translation settings.
@MainActor
extension AppState {
    /// Saves a translated message body into SQLite and updates the in-memory `messages` array.
    public func saveMessageTranslation(messageID: UUID, translatedBody: String, language: String, sourceBody: String? = nil) async {
        guard let store else { return }
        if let sourceBody, let message = messages.first(where: { $0.id == messageID }), message.body != sourceBody { return }
        do { try await store.updateMessageTranslation(
            id: messageID,
            translatedBody: translatedBody,
            translatedLanguage: language,
            expectedBody: sourceBody
        ) } catch {
            lastSyncBanner = String(format: L("Could not save translation: %@"), error.localizedDescription)
            return
        }
        if let idx = messages.firstIndex(where: { $0.id == messageID }),
           sourceBody == nil || messages[idx].body == sourceBody {
            messages[idx] = messages[idx].updatingTranslation(translatedBody, language: language)
        }
    }

    /// Returns the `autoTranslateLanguage` configured for `conversationID`, if any.
    public func autoTranslateLanguage(for conversationID: UUID) -> String? {
        conversations.first(where: { $0.id == conversationID })?.autoTranslateLanguage
    }
}
