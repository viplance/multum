import Foundation
import OSLog
import MultumCore

extension AppState {
    nonisolated static func computeSidebarSearch(
        conversations: [Conversation],
        joinedGroups: [JoinedContactGroup],
        providerFilter: ProviderID?,
        unreadOnly: Bool,
        searchingArchived: Bool,
        query: String,
        fts: Set<UUID>,
        accountNamesByID: [UUID: String],
        activeAccountIDs: Set<UUID>? = nil
    ) -> (filtered: [Conversation], active: [Conversation], archived: [Conversation]) {
        let matcher = ChatSearchMatcher(query: query)
        let lowerQuery = query.lowercased()
        let calendar = Calendar.current

        var hiddenByJoin = Set<UUID>()
        var unreadByPrimary: [UUID: Int] = [:]
        var providersByPrimary: [UUID: Set<ProviderID>] = [:]
        for group in joinedGroups {
            let groupConvs = conversations.filter { conv in
                if let activeAccountIDs, !activeAccountIDs.contains(conv.accountID) { return false }
                return group.contains(conv)
            }
            guard groupConvs.count >= 2 else { continue }
            let primary = groupConvs.max(by: { $0.lastMessageAt < $1.lastMessageAt }) ?? groupConvs[0]
            var totalUnread = 0
            var provs = Set<ProviderID>()
            for conv in groupConvs {
                totalUnread += conv.unreadCount
                provs.insert(conv.providerID)
                if conv.id != primary.id { hiddenByJoin.insert(conv.id) }
            }
            unreadByPrimary[primary.id] = totalUnread
            providersByPrimary[primary.id] = provs
        }

        var prefixMatches: [Conversation] = []
        var contactMatches: [Conversation] = []
        var groupMatches: [Conversation] = []
        var todayMessageMatches: [Conversation] = []
        var historyMatches: [Conversation] = []
        var archivedAll: [Conversation] = []

        for conversation in conversations {
            if let activeAccountIDs, !activeAccountIDs.contains(conversation.accountID) { continue }
            if hiddenByJoin.contains(conversation.id) { continue }
            if conversation.isArchived && conversation.parentRemoteID == nil {
                archivedAll.append(conversation)
            }
            if let filter = providerFilter {
                let provs = providersByPrimary[conversation.id] ?? [conversation.providerID]
                if !provs.contains(filter) { continue }
            }
            if unreadOnly {
                let total = unreadByPrimary[conversation.id] ?? conversation.unreadCount
                if total == 0 { continue }
            }
            if searchingArchived != conversation.isArchived { continue }

            let hasWordPrefixMatch = conversation.title
                .lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .contains(where: { $0.hasPrefix(lowerQuery) })
            if hasWordPrefixMatch {
                prefixMatches.append(conversation)
                continue
            }
            let matchesTitle = matcher.matches(conversation.title)
            if !conversation.isGroup {
                if matchesTitle
                    || matcher.matches(conversation.senderAddress ?? "")
                    || matcher.matches(conversation.subtitle ?? "")
                    || matcher.matches(accountNamesByID[conversation.accountID] ?? "") {
                    contactMatches.append(conversation)
                    continue
                }
            } else if matchesTitle {
                groupMatches.append(conversation)
                continue
            }
            let matchesPreview = matcher.matches(conversation.lastMessagePreview)
            if matchesPreview && calendar.isDateInToday(conversation.lastMessageAt) {
                todayMessageMatches.append(conversation)
            } else if matchesPreview || fts.contains(conversation.id) {
                historyMatches.append(conversation)
            }
        }

        let ranked = prefixMatches + contactMatches + groupMatches + todayMessageMatches + historyMatches
        if searchingArchived {
            return (ranked, [], ranked.filter { $0.parentRemoteID == nil })
        }
        return (ranked, ranked.filter { $0.parentRemoteID == nil }, archivedAll)
    }

    func performSearch() async {
        guard let store else { return }
        let perfStart = CFAbsoluteTimeGetCurrent()
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        let matcher = ChatSearchMatcher(query: q)
        let queries = matcher.expandedQueries
        // Stage 4: run full-history FTS lookup in the background.
        let ids = await Task.detached(priority: .utility) {
            try? await store.searchConversationIDs(queries: queries)
        }.value
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - perfStart) * 1000
        if elapsedMs >= 50 {
            perfLogger.warning("performSearch took \(elapsedMs, format: .fixed(precision: 1))ms queryLen=\(q.count) matches=\(ids?.count ?? 0)")
        }
        guard !Task.isCancelled, searchText.trimmingCharacters(in: .whitespacesAndNewlines) == q else { return }
        ftsMatchIDs = ids
        rebuildSidebarConversations()
    }

    // MARK: - In-Chat Search

    /// Updates the in-chat search query with the same 300ms debounce and cancellation rules as contact search.
    func updateChatSearch(query: String, conversation: Conversation) {
        chatSearchTask?.cancel()
        chatSearchText = query
        chatSearchConversationID = conversation.id

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            chatSearchResults = []
            isChatSearchLoading = false
            isChatSearchRemoteLoading = false
            return
        }

        // Clear stale results immediately on every edit so old matches never linger.
        chatSearchResults = []
        isChatSearchLoading = true
        isChatSearchRemoteLoading = false

        let conversationID = conversation.id
        chatSearchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            guard self.chatSearchConversationID == conversationID,
                  self.chatSearchText.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else {
                return
            }
            await self.performChatSearch(query: trimmed, conversation: conversation)
        }
    }

    /// Cancels any active in-chat search and clears all in-chat search state.
    func clearChatSearch() {
        chatSearchTask?.cancel()
        chatSearchTask = nil
        chatSearchText = ""
        chatSearchConversationID = nil
        chatSearchResults = []
        isChatSearchLoading = false
        isChatSearchRemoteLoading = false
    }

    private struct SearchMessageKey: Hashable {
        let accountID: UUID
        let remoteID: String
    }

    private func performChatSearch(query: String, conversation: Conversation) async {
        let conversationID = conversation.id
        let members = joinedConversations(for: conversation)
        let memberIDs = members.isEmpty ? [conversation.id] : members.map(\.id)
        let matcher = ChatSearchMatcher(query: query)
        let queries = matcher.expandedQueries

        // Phase 1: Local SQLite FTS5 cache lookup scoped to the conversation (and joined members).
        var merged: [Message] = []
        var seen = Set<SearchMessageKey>()
        var localKeys = Set<SearchMessageKey>()

        if let store {
            let localMatches = await Task.detached(priority: .userInitiated) {
                (try? await store.searchMessages(in: memberIDs, queries: queries, limit: 100)) ?? []
            }.value
            guard !Task.isCancelled,
                  chatSearchConversationID == conversationID,
                  chatSearchText.trimmingCharacters(in: .whitespacesAndNewlines) == query else {
                return
            }
            for msg in localMatches {
                let key = SearchMessageKey(accountID: msg.accountID, remoteID: msg.remoteID)
                if seen.insert(key).inserted {
                    localKeys.insert(key)
                    merged.append(msg)
                }
            }
            merged.sort { ($0.timestamp, $0.id.uuidString) < ($1.timestamp, $1.id.uuidString) }
            chatSearchResults = merged
        }

        // Phase 2: Provider API search across active, non-demo member conversations.
        let targets = members.isEmpty ? [conversation] : members
        let eligibleTargets = targets.filter { target in
            guard let acc = accounts.first(where: { $0.id == target.accountID }) else { return false }
            return acc.isActive && !acc.isDemo
        }
        guard !eligibleTargets.isEmpty else {
            isChatSearchLoading = false
            isChatSearchRemoteLoading = false
            return
        }

        isChatSearchRemoteLoading = true
        var addedRemote = false

        for target in eligibleTargets {
            guard !Task.isCancelled,
                  chatSearchConversationID == conversationID,
                  chatSearchText.trimmingCharacters(in: .whitespacesAndNewlines) == query else {
                return
            }
            guard let acc = accounts.first(where: { $0.id == target.accountID }),
                  let provider = registry.provider(for: target.providerID) else {
                continue
            }
            let creds = keychain.load(for: acc.id)
            let remoteMatches = (try? await provider.searchMessages(
                account: acc,
                conversation: target,
                query: query,
                limit: 50,
                credentials: creds
            )) ?? []
            guard !Task.isCancelled,
                  chatSearchConversationID == conversationID,
                  chatSearchText.trimmingCharacters(in: .whitespacesAndNewlines) == query else {
                return
            }
            for msg in remoteMatches {
                let key = SearchMessageKey(accountID: msg.accountID, remoteID: msg.remoteID)
                if seen.insert(key).inserted {
                    merged.append(msg)
                    addedRemote = true
                }
            }
        }

        guard !Task.isCancelled,
              chatSearchConversationID == conversationID,
              chatSearchText.trimmingCharacters(in: .whitespacesAndNewlines) == query else {
            return
        }
        if addedRemote {
            merged.sort { ($0.timestamp, $0.id.uuidString) < ($1.timestamp, $1.id.uuidString) }
            chatSearchResults = merged
        }
        isChatSearchRemoteLoading = false
        isChatSearchLoading = false
    }

    /// Prepares jumping to a search result: ensures remote-only messages are cached in SQLite
    /// without overwriting fresher cached rows, clears any joined-provider filter that would hide
    /// the target, and reveals the message window.
    func prepareSearchResultJump(_ message: Message, in conversation: Conversation) async -> UUID? {
        if let store {
            let existsLocally = (try? await store.searchMessages(
                in: [message.conversationID],
                queries: [message.remoteID],
                limit: 1
            ))?.contains(where: { $0.accountID == message.accountID && $0.remoteID == message.remoteID }) ?? false
            if !existsLocally && !messages.contains(where: { $0.accountID == message.accountID && $0.remoteID == message.remoteID }) {
                try? await store.upsertMessages([message])
            }
        }
        if isJoinedConversation(conversation),
           let selectedProvider = selectedJoinedProvider(for: conversation),
           selectedProvider != message.providerID {
            toggleJoinedProvider(selectedProvider, for: conversation)
        }
        return await revealQuotedMessage(remoteID: message.remoteID, conversationID: conversation.id)
    }
}
