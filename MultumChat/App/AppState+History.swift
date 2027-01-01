import Foundation
import MultumCore
import MultumProviders

@MainActor
extension AppState {
    public func revealQuotedMessage(remoteID: String, conversationID: UUID) async -> UUID? {
        guard selectedConversationID == conversationID else { return nil }
        if let target = messages.first(where: { $0.remoteID == remoteID || $0.id.uuidString == remoteID }) {
            setSelectedChatNearBottom(false)
            return target.id
        }
        guard let reader = messageReader ?? store else { return nil }
        let generation = conversationSelectionGeneration
        do {
            let loaded = try await reader.fetchMessagesIncluding(remoteID: remoteID, conversationID: conversationID)
            guard !Task.isCancelled, selectedConversationID == conversationID,
                  conversationSelectionGeneration == generation else { return nil }
            guard let loaded, let target = loaded.first(where: { $0.remoteID == remoteID || $0.id.uuidString == remoteID }) else {
                lastSyncBanner = L("Original message is not available in local history.")
                return nil
            }
            var merged = Dictionary(loaded.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            // Visible state may have received newer reactions/messages during the read.
            for message in messages { merged[message.id] = message }
            setSelectedChatNearBottom(false)
            messages = merged.values.sorted {
                $0.timestamp == $1.timestamp ? $0.id.uuidString < $1.id.uuidString : $0.timestamp < $1.timestamp
            }
            hasMoreLocalMessagesByConversation[conversationID] = true
            cacheMessages(messages, for: conversationID)
            return target.id
        } catch {
            guard !Task.isCancelled, selectedConversationID == conversationID,
                  conversationSelectionGeneration == generation else { return nil }
            lastSyncBanner = error.localizedDescription
            return nil
        }
    }

    public func loadOlderMessagesForSelectedConversation(force: Bool = false) {
        guard !isLoadingOlderMessages,
              let id = selectedConversationID,
              force || historyEndNoteByConversation[id] == nil,
              let store,
              let conv = conversations.first(where: { $0.id == id }),
              let acc = account(for: conv.accountID) else {
            return
        }

        if hasMoreLocalMessagesByConversation[id] != false,
           let oldest = messages.first {
            isLoadingOlderMessages = true
            let token = UUID()
            activeOlderLoadToken = token
            let reader = messageReader ?? store
            Task(priority: .userInitiated) { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.activeOlderLoadToken == token {
                        self.isLoadingOlderMessages = false
                        self.activeOlderLoadToken = nil
                    }
                }
                if let localOlder = try? await self.fetchMergedMessages(
                    for: id, limit: self.olderMessagePageSize, using: reader, before: oldest
                ), !localOlder.isEmpty {
                    guard self.selectedConversationID == id else { return }
                    let existingIDs = Set(self.messages.map(\.id))
                    let uniqueOlder = localOlder.filter { !existingIDs.contains($0.id) }
                    self.hasMoreLocalMessagesByConversation[id] = localOlder.count >= self.olderMessagePageSize
                    if !uniqueOlder.isEmpty {
                        self.messages = uniqueOlder + self.messages
                        self.cacheMessages(self.messages, for: id)
                        return
                    }
                } else if self.selectedConversationID == id {
                    self.hasMoreLocalMessagesByConversation[id] = false
                }
                // Exhausted local SQLite history; fall through to network older fetch if supported.
                if self.activeOlderLoadToken == token {
                    self.isLoadingOlderMessages = false
                    self.activeOlderLoadToken = nil
                }
                self.loadOlderMessagesForSelectedConversation(force: force)
            }
            return
        }

        let members = joinedConversations(for: conv)
        if members.count > 1 {
            loadOlderJoinedMessages(conversation: conv, members: members, store: store)
            return
        }

        guard !acc.isDemo,
              let desc = registry.descriptor(for: acc.providerID),
              desc.authStrategy == .qrOrPhone || shouldUseWebBridge(for: acc, descriptor: desc)
                || registry.provider(for: acc.providerID) is any LocalClientProvider else {
            return
        }

        lastOlderLoadByConversation[id] = Date()
        isLoadingOlderMessages = true
        let token = UUID()
        activeOlderLoadToken = token

        if registry.provider(for: acc.providerID) is any LocalClientProvider {
            let previousCount = messages.count
            let oldestMessage = messages.first
            let creds = keychain.load(for: acc.id)
            let olderLoader = registry.provider(for: acc.providerID) as? any OlderMessagesLoading
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.activeOlderLoadToken == token {
                        self.isLoadingOlderMessages = false
                        self.activeOlderLoadToken = nil
                    }
                }
                do {
                    var loaded = try await store.fetchMessages(conversationID: id, limit: previousCount + 200)
                    if loaded.count <= previousCount, let olderLoader {
                        let older = try await olderLoader.loadOlderMessages(
                            account: acc,
                            conversation: conv,
                            before: oldestMessage ?? loaded.first,
                            credentials: creds
                        )
                        if !older.isEmpty {
                            try await store.upsertMessages(older)
                            loaded = try await store.fetchMessages(conversationID: id, limit: previousCount + 200)
                        }
                    }
                    guard self.selectedConversationID == id, self.activeOlderLoadToken == token else { return }
                    self.messages = loaded
                    if loaded.count <= previousCount {
                        self.historyEndNoteByConversation[id] = "Beginning of synced history."
                    } else {
                        self.historyEndNoteByConversation.removeValue(forKey: id)
                    }
                } catch { self.lastSyncBanner = error.localizedDescription }
            }
            return
        }

        if desc.authStrategy == .qrOrPhone {
            let oldest = messages.first
            let requestedLimit = messages.count + olderMessagePageSize
            activeOlderHistoryRequest = (id, oldest?.timestamp ?? .distantFuture, requestedLimit)
            Task(priority: .userInitiated) { @MainActor [weak self] in
                guard let self else { return }
                var awaitingPush = false
                defer {
                    if !awaitingPush, self.activeOlderLoadToken == token {
                        self.isLoadingOlderMessages = false
                        self.activeOlderLoadToken = nil
                        self.activeOlderHistoryRequest = nil
                    }
                }
                do {
                    let result = try await self.nativeProtocols.loadOlderMessages(account: acc, conversation: conv, oldestMessage: oldest)
                    await Task.yield()
                    await self.pendingOlderNativePersistence?.value
                    guard self.selectedConversationID == id, self.activeOlderLoadToken == token else { return }
                    switch result {
                    case .completed:
                        let reader = self.messageReader ?? store
                        let loaded = try await self.fetchMergedMessages(for: id, limit: max(requestedLimit, self.messages.count), using: reader)
                        guard self.selectedConversationID == id, self.activeOlderLoadToken == token else { return }
                        self.messages = loaded
                        self.cacheMessages(loaded, for: id)
                        if let oldest, loaded.first?.timestamp == oldest.timestamp {
                            self.historyEndNoteByConversation[id] = "Beginning of synced history."
                        }
                    case .requested:
                        awaitingPush = true
                        // Phone-delivered history arrives through the native callback.
                        Task { @MainActor [weak self] in
                            try? await Task.sleep(for: .seconds(30))
                            guard let self, self.activeOlderLoadToken == token else { return }
                            self.isLoadingOlderMessages = false
                            self.activeOlderLoadToken = nil
                            self.activeOlderHistoryRequest = nil
                            self.lastSyncBanner = L("History request timed out. Scroll up to retry.")
                        }
                    case .unavailable:
                        self.historyEndNoteByConversation[id] = "Beginning of synced history."
                    }
                } catch {
                    guard self.selectedConversationID == id, self.activeOlderLoadToken == token else { return }
                    self.lastSyncBanner = String(format: L("History: %@"), error.localizedDescription)
                }
            }
            return
        }

        let previousCount = self.messages.count
        webBridge.loadOlderMessages(account: acc, conversation: conv, descriptor: desc) { [weak self] result in
            guard let self else { return }
            if self.activeOlderLoadToken == token {
                self.isLoadingOlderMessages = false
                self.activeOlderLoadToken = nil
            }
            Task {
                if !result.messages.isEmpty {
                    try? await store.upsertMessages(result.messages)
                }
                if self.selectedConversationID == id {
                    let updated = (try? await store.fetchMessages(conversationID: id, limit: 500)) ?? result.messages
                    self.messages = updated
                    await self.updateSmartReplies(for: updated, conversationID: id)
                    if updated.count > previousCount {
                        self.historyEndNoteByConversation.removeValue(forKey: id)
                    } else if result.reachedBeginning {
                        self.historyEndNoteByConversation[id] = result.note ?? "Beginning of synced history on this device."
                    }
                }
            }
        }
    }

    func loadOlderJoinedMessages(conversation: Conversation, members: [Conversation], store: SQLiteStore) {
        let id = conversation.id
        let generation = conversationSelectionGeneration
        let token = UUID()
        let snapshot = messages
        let reader = messageReader ?? store
        activeOlderLoadToken = token
        joinedHistoryLoadID = id
        isLoadingOlderMessages = true
        activeOlderHistoryRequest = (id, snapshot.first?.timestamp ?? .distantFuture,
                                     snapshot.count + olderMessagePageSize * members.count)
        Task(priority: .userInitiated) { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeOlderLoadToken == token {
                    self.isLoadingOlderMessages = false
                    self.activeOlderLoadToken = nil
                    self.activeOlderHistoryRequest = nil
                    self.joinedHistoryLoadID = nil
                }
            }
            let results = await withTaskGroup(of: (String?, Bool).self, returning: [(String?, Bool)].self) { group in
                for member in members {
                    let cursor = snapshot.first(where: { $0.conversationID == member.id })
                    group.addTask { @MainActor in
                        do {
                            let awaitingPush = try await self.loadOlderSource(member, before: cursor, store: store)
                            return (nil, awaitingPush)
                        } catch { return (error.localizedDescription, false) }
                    }
                }
                var results: [(String?, Bool)] = []
                for await result in group { results.append(result) }
                return results
            }
            let failures = results.compactMap { $0.0 }
            let awaitingPush = results.contains { $0.1 }
            await Task.yield()
            await self.pendingOlderNativePersistence?.value
            guard self.selectedConversationID == id, self.conversationSelectionGeneration == generation,
                  self.activeOlderLoadToken == token else { return }
            do {
                let loaded = try await self.fetchMergedMessages(for: id,
                    limit: max(self.messages.count, snapshot.count + self.olderMessagePageSize * members.count), using: reader)
                guard self.selectedConversationID == id, self.conversationSelectionGeneration == generation else { return }
                self.messages = self.mergedVisibleSnapshot(loaded, for: id)
                self.cacheMessages(self.messages, for: id)
                if let error = failures.first { self.lastSyncBanner = String(format: L("History: %@"), error) }
                let madeProgress = !Set(self.messages.map(\.id)).isSubset(of: Set(snapshot.map(\.id)))
                if madeProgress {
                    self.hasMoreLocalMessagesByConversation[id] = true
                    self.historyEndNoteByConversation.removeValue(forKey: id)
                } else if failures.isEmpty && !awaitingPush {
                    // One source reaching its beginning cannot end the entire Join history.
                    self.historyEndNoteByConversation[id] = "Beginning of synced history."
                }
            } catch { self.lastSyncBanner = String(format: L("History: %@"), error.localizedDescription) }
        }
    }

    func loadOlderSource(_ conversation: Conversation, before cursor: Message?, store: SQLiteStore) async throws -> Bool {
        guard let account = account(for: conversation.accountID), !account.isDemo,
              let descriptor = registry.descriptor(for: account.providerID) else { return false }
        if descriptor.authStrategy == .qrOrPhone {
            let result = try await nativeProtocols.loadOlderMessages(account: account, conversation: conversation, oldestMessage: cursor)
            if case .requested = result { return true }
        } else if let provider = registry.provider(for: account.providerID) as? any OlderMessagesLoading {
            let vault = keychain
            let credentials = await Task.detached { vault.load(for: account.id) }.value
            let older = try await provider.loadOlderMessages(account: account, conversation: conversation,
                                                            before: cursor, credentials: credentials)
            try await store.upsertMessages(older)
        } else if shouldUseWebBridge(for: account, descriptor: descriptor) {
            let page: WebMessagesResult = await withCheckedContinuation { continuation in
                webBridge.loadOlderMessages(account: account, conversation: conversation, descriptor: descriptor) {
                    continuation.resume(returning: $0)
                }
            }
            if let note = page.note { throw ProviderError.networkFailure(note) }
            try await store.upsertMessages(page.messages)
        }
        return false
    }

}
