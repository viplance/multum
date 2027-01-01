import Foundation
import MultumCore

@MainActor
extension AppState {
    private static var inFlightAutoForwards: Set<String> = []

    /// Loads all auto-forward rules originating from the given conversation.
    public func autoForwardRules(for conversation: Conversation) async -> [AutoForwardRule] {
        guard let store else { return [] }
        let rules = (try? await store.fetchAutoForwardRules(
            fromProvider: conversation.providerID,
            fromID: conversation.remoteID
        )) ?? []
        return rules.filter { $0.fromAccountID == nil || $0.fromAccountID == conversation.accountID }
    }

    /// Creates auto-forward rules for `source -> recipients`.
    public func addAutoForwardRules(from source: Conversation, to recipients: [Conversation]) async {
        guard let store else { return }
        let now = Date()
        for recipient in recipients {
            if recipient.accountID == source.accountID && recipient.providerID == source.providerID && recipient.remoteID == source.remoteID {
                continue
            }
            let rule = AutoForwardRule(
                fromAccountID: source.accountID,
                fromProvider: source.providerID,
                fromID: source.remoteID,
                toAccountID: recipient.accountID,
                toProvider: recipient.providerID,
                toID: recipient.remoteID,
                createdAt: now
            )
            try? await store.upsertAutoForwardRule(rule)
        }
    }

    /// Removes auto-forward rules for `source -> recipients`.
    public func removeAutoForwardRules(from source: Conversation, to recipients: [Conversation]) async {
        guard let store else { return }
        for recipient in recipients {
            try? await store.deleteAutoForwardRule(
                fromAccountID: source.accountID,
                fromProvider: source.providerID,
                fromID: source.remoteID,
                toAccountID: recipient.accountID,
                toProvider: recipient.providerID,
                toID: recipient.remoteID
            )
        }
    }

    /// Deletes a single auto-forward rule by ID.
    public func deleteAutoForwardRule(_ rule: AutoForwardRule) async {
        guard let store else { return }
        try? await store.deleteAutoForwardRule(id: rule.id)
    }

    /// Resolves the target conversation for an `AutoForwardRule`, if available in memory.
    public func targetConversation(for rule: AutoForwardRule) -> Conversation? {
        if let toAccountID = rule.toAccountID,
           let exact = conversations.first(where: { $0.accountID == toAccountID && $0.providerID == rule.toProvider && $0.remoteID == rule.toID }) {
            return exact
        }
        return conversations.first { $0.providerID == rule.toProvider && $0.remoteID == rule.toID }
    }

    /// Schedules non-blocking, idempotent auto-forwarding for newly persisted incoming messages.
    /// Messages created before a rule's `createdAt` timestamp are ignored.
    public func scheduleAutoForwardIfNeeded(for messages: [Message]) {
        let incoming = messages.filter { !$0.isOutgoing }
        guard !incoming.isEmpty, let store else { return }

        // Snapshot conversations by ID for fast lookup on the main actor.
        let convByID = Dictionary(uniqueKeysWithValues: conversations.map { ($0.id, $0) })
        let convByKey = Dictionary(
            conversations.map { ("\($0.providerID.rawValue):\($0.remoteID)", $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let convByAccountKey = Dictionary(
            conversations.map { ("\($0.accountID.uuidString):\($0.providerID.rawValue):\($0.remoteID)", $0) },
            uniquingKeysWith: { first, _ in first }
        )

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let allRules = (try? await store.fetchAllAutoForwardRules()) ?? []
            guard !allRules.isEmpty else { return }

            let rulesBySource = Dictionary(grouping: allRules) {
                "\($0.fromProvider.rawValue):\($0.fromID)"
            }

            for msg in incoming {
                guard let sourceConv = convByID[msg.conversationID] else { continue }
                let sourceKey = "\(sourceConv.providerID.rawValue):\(sourceConv.remoteID)"
                guard let rules = rulesBySource[sourceKey], !rules.isEmpty else { continue }

                let existingLogs = (try? await store.fetchForwardLogs(messageID: msg.id)) ?? []

                for rule in rules {
                    if let fromAccountID = rule.fromAccountID, fromAccountID != sourceConv.accountID { continue }
                    // Never forward messages older than the rule creation time.
                    guard msg.timestamp >= rule.createdAt else { continue }
                    let targetKey = rule.targetKey
                    // Strictly idempotent: skip if already recorded in messages.forward_logs.
                    guard !existingLogs.contains(targetKey) else { continue }
                    let inFlightKey = "\(msg.id.uuidString):\(targetKey)"

                    let shouldProceed = await MainActor.run { () -> Bool in
                        guard !Self.inFlightAutoForwards.contains(inFlightKey) else { return false }
                        Self.inFlightAutoForwards.insert(inFlightKey)
                        return true
                    }
                    guard shouldProceed else { continue }

                    let recipient: Conversation?
                    if let toAccountID = rule.toAccountID {
                        recipient = convByAccountKey["\(toAccountID.uuidString):\(rule.toProvider.rawValue):\(rule.toID)"]
                    } else {
                        recipient = convByKey["\(rule.toProvider.rawValue):\(rule.toID)"]
                    }
                    if let recipient {
                        let forwardedMsg: Message
                        if let translated = msg.translatedBody, !translated.isEmpty {
                            forwardedMsg = msg.updatingBody(translated, isEdited: msg.isEdited)
                        } else {
                            forwardedMsg = msg
                        }
                        let delivered = await self.forward(
                            messageIDs: [msg.id],
                            attachmentRefs: [],
                            to: [recipient],
                            prefetchedMessages: [forwardedMsg]
                        )
                        if delivered.contains(recipient.id) {
                            try? await store.appendForwardLog(messageID: msg.id, targetKey: targetKey)
                        }
                    }

                    _ = await MainActor.run {
                        Self.inFlightAutoForwards.remove(inFlightKey)
                    }
                }
            }
        }
    }
}
