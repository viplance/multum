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
}
