import Foundation
import OSLog
import MultumCore

private enum ReactionRetryPolicy {
    static let minimumSpacing: Duration = .milliseconds(600)
    static let maxAttempts: Int = 3
    static let baseBackoffSeconds: Double = 1.0
    static let maxWaitSeconds: Double = 15.0

    /// Extracts the wait duration in seconds from exact Telegram FLOOD_WAIT errors
    /// such as `FLOOD_WAIT (5)` or `FLOOD_WAIT_5`.
    static func floodWaitSeconds(from errorDescription: String) -> TimeInterval? {
        let pattern = #"FLOOD_WAIT(?:\s*\(|_)(\d+)\)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                in: errorDescription,
                range: NSRange(errorDescription.startIndex..., in: errorDescription)
              ),
              let range = Range(match.range(at: 1), in: errorDescription),
              let seconds = TimeInterval(errorDescription[range]),
              seconds > 0 else {
            return nil
        }
        return seconds
    }
}

@MainActor private var nextAllowedReactionSend: [UUID: ContinuousClock.Instant] = [:]

extension AppState {
    private func waitForReactionSlot(accountID: UUID) async throws {
        let now = ContinuousClock.now
        if let nextAllowed = nextAllowedReactionSend[accountID], nextAllowed > now {
            let remaining = now.duration(to: nextAllowed)
            try await Task.sleep(for: remaining)
        }
        nextAllowedReactionSend[accountID] = ContinuousClock.now.advanced(by: ReactionRetryPolicy.minimumSpacing)
    }

    private func recordReactionCooldown(accountID: UUID, seconds: TimeInterval) {
        let clamped = max(0.6, min(seconds, ReactionRetryPolicy.maxWaitSeconds))
        let target = ContinuousClock.now.advanced(by: .milliseconds(Int((clamped * 1000).rounded())))
        if let existing = nextAllowedReactionSend[accountID], existing > target {
            return
        }
        nextAllowedReactionSend[accountID] = target
    }

    @discardableResult
    public func toggleReaction(emoji: String, on message: Message) async -> Bool {
        guard let store,
              let conv = (selectedConversation?.id == message.conversationID ? selectedConversation : nil)
                ?? conversations.first(where: { $0.id == message.conversationID }),
              let acc = account(for: message.accountID) else { return false }
        let current = messages.first(where: { $0.id == message.id }) ?? message
        let own = current.reactions.first(where: \.isFromMe)
        let targetEmoji = own?.emoji == emoji ? "" : emoji
        return await setReaction(emoji: targetEmoji, on: message, in: conv, account: acc, store: store)
    }

    public func toggleGroupReaction(emoji: String, on groupMessages: [Message]) async {
        var seen = Set<UUID>()
        let unique = groupMessages.filter { seen.insert($0.id).inserted }
        guard !unique.isEmpty else { return }
        if unique.count == 1, let only = unique.first {
            _ = await toggleReaction(emoji: emoji, on: only)
            return
        }
        let allHaveOwn = unique.allSatisfy { msg in
            let current = messages.first(where: { $0.id == msg.id }) ?? msg
            return current.reactions.contains(where: { $0.isFromMe && $0.emoji == emoji })
        }
        let targets: [(Message, String)] = unique.compactMap { msg in
            let current = messages.first(where: { $0.id == msg.id }) ?? msg
            let ownEmoji = current.reactions.first(where: \.isFromMe)?.emoji ?? ""
            if allHaveOwn {
                return ownEmoji == emoji ? (msg, "") : nil
            } else {
                return ownEmoji.isEmpty ? (msg, emoji) : nil
            }
        }
        guard !targets.isEmpty else { return }
        var applied = 0
        for (msg, targetEmoji) in targets {
            if Task.isCancelled { break }
            guard let store,
                  let conv = (selectedConversation?.id == msg.conversationID ? selectedConversation : nil)
                    ?? conversations.first(where: { $0.id == msg.conversationID }),
                  let acc = account(for: msg.accountID) else { break }
            let ok = await setReaction(emoji: targetEmoji, on: msg, in: conv, account: acc, store: store)
            if ok {
                applied += 1
            } else {
                // Stop remaining batch items on failure (e.g., FLOOD_WAIT exceeded budget).
                break
            }
        }
        if applied > 0, applied < targets.count {
            let total = targets.count
            reactionLogger.info("group reaction partial success: \(applied)/\(total)")
        }
    }

    private func setReaction(
        emoji targetEmoji: String,
        on message: Message,
        in conv: Conversation,
        account acc: Account,
        store: SQLiteStore
    ) async -> Bool {
        let current = messages.first(where: { $0.id == message.id }) ?? message
        let own = current.reactions.first(where: \.isFromMe)
        let reaction = MessageReaction(emoji: targetEmoji,
                                       senderID: acc.accountIdentifier.isEmpty ? "me" : acc.accountIdentifier,
                                       senderName: "You", isFromMe: true, timestamp: Date())
        let previousTask = reactionTasks[message.id]
        if previousTask == nil { confirmedOwnReactions[message.id] = own }
        let operationID = UUID()
        reactionOperations[message.id] = operationID
        // This happens before the first suspension, including any SQLite work.
        optimisticReactions[message.id] = reaction
        let task = Task { @MainActor () -> Bool in
            await previousTask?.value
            guard reactionOperations[message.id] == operationID else { return false }
            let baseline = confirmedOwnReactions[message.id]
                ?? MessageReaction(emoji: "", senderID: reaction.senderID, senderName: "You", isFromMe: true, timestamp: Date())
            var succeeded = false
            do {
                try await store.beginReaction(accountID: message.accountID, remoteID: message.remoteID,
                                              reaction: reaction, operationID: operationID)
                // Removal providers need the last confirmed reaction, not a stale menu snapshot.
                let requestMessage = current.updatingReactions(current.reactions.filter { !$0.isFromMe } + (baseline.emoji.isEmpty ? [] : [baseline]))
                if CommandLine.arguments.contains("--ui-test-simulate-reaction-error") {
                    throw ProviderError.unsupportedCapability("Reactions are not supported by this provider.")
                }

                var lastError: Error?
                for attempt in 1...ReactionRetryPolicy.maxAttempts {
                    try Task.checkCancellation()
                    if !acc.isDemo, acc.providerID == .telegram {
                        try await waitForReactionSlot(accountID: acc.id)
                    }
                    do {
                        if !acc.isDemo, acc.providerID == .whatsapp || acc.providerID == .telegram {
                            try await nativeProtocols.sendReaction(account: acc, conversation: conv, message: requestMessage, emoji: reaction.emoji)
                        } else if !acc.isDemo {
                            guard let provider = registry.provider(for: acc.providerID) else {
                                throw ProviderError.unsupportedCapability("Reactions are unavailable for this account.")
                            }
                            try await provider.toggleReaction(account: acc, conversation: conv, message: requestMessage,
                                                              emoji: reaction.emoji, credentials: keychain.load(for: acc.id))
                        }
                        lastError = nil
                        break
                    } catch {
                        lastError = error
                        guard let floodSeconds = ReactionRetryPolicy.floodWaitSeconds(from: error.localizedDescription) else {
                            throw error
                        }
                        recordReactionCooldown(accountID: acc.id, seconds: floodSeconds)
                        let backoff = ReactionRetryPolicy.baseBackoffSeconds * pow(2.0, Double(attempt - 1))
                        let delay = max(floodSeconds, backoff)
                        guard attempt < ReactionRetryPolicy.maxAttempts,
                              delay <= ReactionRetryPolicy.maxWaitSeconds else {
                            throw error
                        }
                        reactionLogger.info("\(acc.providerID.rawValue, privacy: .public) reaction FLOOD_WAIT(\(floodSeconds, privacy: .public)s), retrying attempt \(attempt + 1)/\(ReactionRetryPolicy.maxAttempts) in \(delay, privacy: .public)s msg=\(message.remoteID, privacy: .public)")
                        try await Task.sleep(for: .milliseconds(Int((delay * 1000).rounded())))
                    }
                }
                if let lastError { throw lastError }

                try await store.finishReaction(accountID: message.accountID, remoteID: message.remoteID, operationID: operationID)
                confirmedOwnReactions[message.id] = reaction.emoji.isEmpty ? nil : reaction
                succeeded = true
            } catch {
                let scalars = reaction.emoji.unicodeScalars.map { String(format: "U+%04X", $0.value) }.joined(separator: " ")
                reactionLogger.error("\(acc.providerID.rawValue, privacy: .public) reaction failed msg=\(message.remoteID, privacy: .public) conv=\(conv.remoteID, privacy: .public) emoji=\(reaction.emoji, privacy: .public) [\(scalars, privacy: .public)]: \(error.localizedDescription, privacy: .public)")
                try? await store.finishReaction(accountID: message.accountID, remoteID: message.remoteID,
                                                operationID: operationID, rollback: baseline)
                lastSyncBanner = String(format: L("%@: Reaction failed: %@"), providerDisplayName(for: conv.providerID), error.localizedDescription)
            }
            guard reactionOperations[message.id] == operationID else { return succeeded }
            // Persisted state contains either the accepted reaction or the rollback.
            if selectedConversationID == conv.id {
                await refreshSelectedMessages(conversationID: conv.id)
            }
            guard reactionOperations[message.id] == operationID else { return succeeded }
            optimisticReactions.removeValue(forKey: message.id)
            reactionTasks.removeValue(forKey: message.id)
            reactionOperations.removeValue(forKey: message.id)
            confirmedOwnReactions.removeValue(forKey: message.id)
            return succeeded
        }
        reactionTasks[message.id] = task
        return await task.value
    }
}
