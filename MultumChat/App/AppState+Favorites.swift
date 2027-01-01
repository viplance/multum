import Foundation
import MultumCore

extension AppState {
    public func favoriteKey(for conversation: Conversation) -> String {
        "\(conversation.providerID.rawValue):\(conversation.remoteID)"
    }

    public func isFavoriteConversation(_ conversation: Conversation) -> Bool {
        favoriteChats.isFavorite(key: favoriteKey(for: conversation))
    }

    public func toggleFavoriteConversation(_ conversation: Conversation) {
        favoriteChats.toggle(key: favoriteKey(for: conversation))
    }

    public var favoriteConversations: [Conversation] {
        let currentKeys = favoriteChats.keys
        if currentKeys.isEmpty { return [] }
        var byKey: [String: Conversation] = [:]
        for conv in conversations {
            let key = favoriteKey(for: conv)
            if byKey[key] == nil {
                byKey[key] = conv
            }
        }
        return currentKeys.compactMap { byKey[$0] }
    }
}
