import Foundation
import OSLog
import MultumCore

extension AppState {
    public func toggleReaction(emoji: String, on message: Message) async {
        guard let store,
              let conv = (selectedConversation?.id == message.conversationID ? selectedConversation : nil)
                ?? conversations.first(where: { $0.id == message.conversationID }),
              let acc = account(for: message.accountID) else { return }
        let current = messages.first(where: { $0.id == message.id }) ?? message
        let own = current.reactions.first(where: \.isFromMe)
        let reaction = MessageReaction(emoji: own?.emoji == emoji ? "" : emoji,
                                       senderID: acc.accountIdentifier.isEmpty ? "me" : acc.accountIdentifier,
                                       senderName: "You", isFromMe: true, timestamp: Date())
        let previousTask = reactionTasks[message.id]
        if previousTask == nil { confirmedOwnReactions[message.id] = own }
        let operationID = UUID()
        reactionOperations[message.id] = operationID
        // This happens before the first suspension, including any SQLite work.
        optimisticReactions[message.id] = reaction
        let task = Task { @MainActor in
            await previousTask?.value
            let baseline = confirmedOwnReactions[message.id]
                ?? MessageReaction(emoji: "", senderID: reaction.senderID, senderName: "You", isFromMe: true, timestamp: Date())
            do {
                try await store.beginReaction(accountID: message.accountID, remoteID: message.remoteID,
                                              reaction: reaction, operationID: operationID)
                // Removal providers need the last confirmed reaction, not a stale menu snapshot.
                let requestMessage = current.updatingReactions(current.reactions.filter { !$0.isFromMe } + (baseline.emoji.isEmpty ? [] : [baseline]))
                if CommandLine.arguments.contains("--ui-test-simulate-reaction-error") {
                    throw ProviderError.unsupportedCapability("Reactions are not supported by this provider.")
                }
                if !acc.isDemo, acc.providerID == .whatsapp || acc.providerID == .telegram {
                    try await nativeProtocols.sendReaction(account: acc, conversation: conv, message: requestMessage, emoji: reaction.emoji)
                } else if !acc.isDemo {
                    guard let provider = registry.provider(for: acc.providerID) else { throw ProviderError.unsupportedCapability("Reactions are unavailable for this account.") }
                    try await provider.toggleReaction(account: acc, conversation: conv, message: requestMessage,
                                                      emoji: reaction.emoji, credentials: keychain.load(for: acc.id))
                }
                try await store.finishReaction(accountID: message.accountID, remoteID: message.remoteID, operationID: operationID)
                confirmedOwnReactions[message.id] = reaction.emoji.isEmpty ? nil : reaction
            } catch {
                let scalars = reaction.emoji.unicodeScalars.map { String(format: "U+%04X", $0.value) }.joined(separator: " ")
                reactionLogger.error("\(acc.providerID.rawValue, privacy: .public) reaction failed msg=\(message.remoteID, privacy: .public) conv=\(conv.remoteID, privacy: .public) emoji=\(reaction.emoji, privacy: .public) [\(scalars, privacy: .public)]: \(error.localizedDescription, privacy: .public)")
                try? await store.finishReaction(accountID: message.accountID, remoteID: message.remoteID,
                                                operationID: operationID, rollback: baseline)
                lastSyncBanner = String(format: L("%@: Reaction failed: %@"), providerDisplayName(for: conv.providerID), error.localizedDescription)
            }
            guard reactionOperations[message.id] == operationID else { return }
            // Persisted state contains either the accepted reaction or the rollback.
            if selectedConversationID == conv.id {
                await refreshSelectedMessages(conversationID: conv.id)
            }
            guard reactionOperations[message.id] == operationID else { return }
            optimisticReactions.removeValue(forKey: message.id)
            reactionTasks.removeValue(forKey: message.id)
            reactionOperations.removeValue(forKey: message.id)
            confirmedOwnReactions.removeValue(forKey: message.id)
        }
        reactionTasks[message.id] = task
        await task.value
    }
}
