import Foundation
import MultumCore

@MainActor
extension AppState {
    private func persistConversationMutation(_ conversation: Conversation, field: ConversationMutationField, value: Bool) async throws {
        guard let store else { return }
        switch field {
        case .archived: try await store.setConversationArchived(conversationID: conversation.id, archived: value)
        case .pinned: try await store.setConversationPinned(conversationID: conversation.id, pinned: value)
        }
    }

    func mutateConversation(_ conversation: Conversation, field: ConversationMutationField, value: Bool) async {
        guard let store else { return }
        let operationID = UUID()
        let previous = conversationMutationTasks[conversation.id]
        optimisticConversationMutations[conversation.id, default: [:]][field] = PendingUIConversationMutation(operationID: operationID, value: value)
        rebuildSidebarConversations()
        let task = Task { @MainActor in
            await previous?.value
            let baseline = (try? await store.fetchConversations(accountID: conversation.accountID))?.first(where: { $0.id == conversation.id }) ?? conversation
            do {
                try await persistConversationMutation(conversation, field: field, value: value)
                if let acc = account(for: conversation.accountID), !acc.isDemo,
                   registry.descriptor(for: acc.providerID)?.authStrategy == .qrOrPhone {
                    switch field {
                    case .archived: try await nativeProtocols.setConversationArchived(account: acc, conversation: baseline, archived: value)
                    case .pinned: try await nativeProtocols.setConversationPinned(account: acc, conversation: baseline, pinned: value)
                    }
                }
                try await persistConversationMutation(conversation, field: field, value: value)
            } catch {
                let oldValue = field == .archived ? baseline.isArchived : baseline.isPinned
                try? await persistConversationMutation(conversation, field: field, value: oldValue)
                lastSyncBanner = String(format: L("%@: Action failed: %@"), providerDisplayName(for: conversation.providerID), error.localizedDescription)
            }
            if let loaded = try? await store.fetchConversations() { conversations = loaded }
            if optimisticConversationMutations[conversation.id]?[field]?.operationID == operationID {
                optimisticConversationMutations[conversation.id]?[field] = nil
                if optimisticConversationMutations[conversation.id]?.isEmpty == true { optimisticConversationMutations[conversation.id] = nil }
            }
            rebuildSidebarConversations()
            if conversationMutationOperations[conversation.id] == operationID {
                conversationMutationTasks[conversation.id] = nil
                conversationMutationOperations[conversation.id] = nil
            }
        }
        conversationMutationTasks[conversation.id] = task
        conversationMutationOperations[conversation.id] = operationID
        await task.value
    }

    public func editMessage(_ message: Message, newBody: String) async {
        let trimmed = newBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let current = messages.first(where: { $0.id == message.id }) ?? message
        if editingTarget?.id == message.id { editingTarget = nil }
        guard trimmed != current.body else { return }
        await mutateMessages([current], mutation: .body(trimmed))
    }

    @discardableResult
    public func deleteMessage(_ message: Message) async -> Bool {
        await deleteMessages([message])
    }

    @discardableResult
    public func deleteMessages(_ messagesToDelete: [Message]) async -> Bool {
        await mutateMessages(messagesToDelete, mutation: .delete)
    }

    public func togglePinMessage(_ message: Message) async {
        let current = messages.first(where: { $0.id == message.id }) ?? message
        await mutateMessages([current], mutation: .pinned(!current.isPinned))
    }

    /// UI overlays precede every suspension. Per-message queues preserve the order of rapid actions.
    @discardableResult
    private func mutateMessages(_ targets: [Message], mutation: MessageMutation) async -> Bool {
        guard !targets.isEmpty, let store else { return false }
        let grouped = Dictionary(grouping: targets, by: \.conversationID)
        let contexts = grouped.compactMap { convID, group -> (Conversation, Account, [Message])? in
            guard let conv = (selectedConversation?.id == convID ? selectedConversation : nil)
                ?? conversations.first(where: { $0.id == convID }),
                  let acc = account(for: conv.accountID) else { return nil }
            return (conv, acc, Array(Dictionary(grouping: group, by: \.id).values.compactMap(\.first)))
        }
        let affected = contexts.flatMap { $0.2 }
        guard !affected.isEmpty else { return false }
        var succeeded = true
        let messageLoadLimit = max(storedMessages.count, initialMessagePageSize)
        let operationID = UUID()
        let previousTasks = affected.compactMap { messageMutationTasks[$0.id] }
        for message in affected {
            optimisticMessageMutations[message.id, default: [:]][mutation.field] =
                PendingUIMessageMutation(operationID: operationID, mutation: mutation)
        }
        let oldReply = replyTarget
        let oldEdit = editingTarget
        if mutation == .delete {
            let ids = Set(affected.map(\.id))
            if let id = replyTarget?.id, ids.contains(id) { replyTarget = nil }
            if let id = editingTarget?.id, ids.contains(id) { editingTarget = nil }
        }
        let task = Task { @MainActor in
            for previous in previousTasks { await previous.value }
            for (conv, acc, group) in contexts {
                var begun: [Message] = []
                var failed = false
                do {
                    for message in group {
                        let baseline = try await store.beginMessageMutation(message: message, mutation: mutation, operationID: operationID)
                        begun.append(baseline)
                    }
                    if !acc.isDemo {
                        let native = acc.providerID == .whatsapp || acc.providerID == .telegram
                        let provider = registry.provider(for: acc.providerID)
                        if !native && provider == nil {
                            throw ProviderError.unsupportedCapability("Actions are unavailable for this account.")
                        }
                        let credentials = keychain.load(for: acc.id)
                        switch mutation {
                        case .delete:
                            if native && (acc.providerID == .whatsapp || acc.providerID == .telegram) {
                                try await nativeProtocols.deleteMessages(account: acc, conversation: conv, messages: begun)
                            } else {
                                try await provider!.deleteMessages(account: acc, conversation: conv, messages: begun, credentials: credentials)
                            }
                        case .body(let text):
                            for message in begun {
                                if native { try await nativeProtocols.editMessage(account: acc, conversation: conv, message: message, newBody: text) }
                                else { try await provider!.editMessage(account: acc, conversation: conv, message: message, newBody: text, credentials: credentials) }
                            }
                        case .pinned(let pinned):
                            for message in begun {
                                if native { try await nativeProtocols.pinMessage(account: acc, conversation: conv, message: message, pinned: pinned) }
                                else { try await provider!.pinMessage(account: acc, conversation: conv, message: message, pinned: pinned, credentials: credentials) }
                            }
                        }
                    }
                    for message in begun {
                        try await store.finishMessageMutation(message: message, mutation: mutation, operationID: operationID)
                    }
                } catch {
                    failed = true
                    succeeded = false
                    for message in begun {
                        try? await store.finishMessageMutation(message: message, mutation: mutation, operationID: operationID, rollback: true)
                    }
                    lastSyncBanner = String(format: L("%@: Action failed: %@"), providerDisplayName(for: conv.providerID), error.localizedDescription)
                }
                // Refresh only local data; overlays keep newer queued clicks visible throughout these reads.
                if let visible = selectedConversation,
                   joinedConversations(for: visible).contains(where: { $0.id == conv.id }) {
                    let generation = conversationSelectionGeneration
                    if let loaded = try? await fetchMergedMessages(for: visible.id, limit: max(storedMessages.count, messageLoadLimit), using: store),
                       selectedConversationID == visible.id, conversationSelectionGeneration == generation {
                        storedMessages = loaded
                        cacheMessages(loaded, for: visible.id)
                    }
                }
                if selectedConversationID != conv.id { recentMessagesCache.removeValue(forKey: conv.id) }
                for message in group where optimisticMessageMutations[message.id]?[mutation.field]?.operationID == operationID {
                    optimisticMessageMutations[message.id]?[mutation.field] = nil
                    if optimisticMessageMutations[message.id]?.isEmpty == true { optimisticMessageMutations[message.id] = nil }
                }
                if failed && mutation == .delete && selectedConversationID == conv.id {
                    let restoredIDs = Set(begun.map(\.id))
                    if replyTarget == nil, let oldReply, restoredIDs.contains(oldReply.id) { replyTarget = oldReply }
                    if editingTarget == nil, let oldEdit, restoredIDs.contains(oldEdit.id) { editingTarget = oldEdit }
                }
            }
            if let loaded = try? await store.fetchConversations() { conversations = loaded }
            for message in affected where messageMutationOperations[message.id] == operationID {
                messageMutationTasks[message.id] = nil
                messageMutationOperations[message.id] = nil
            }
        }
        for message in affected {
            messageMutationTasks[message.id] = task
            messageMutationOperations[message.id] = operationID
        }
        await task.value
        return succeeded
    }
}
