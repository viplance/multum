import Foundation
import OSLog
import MultumCore

@MainActor
extension AppState {
    func rebuildSidebarConversations() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            sidebarFilterTask?.cancel()
            rebuildSidebarConversationsSync(query: "", fts: [])
            return
        }
        sidebarFilterTask?.cancel()
        let snapshotConvs = conversations
        let snapshotGroups = joinedContacts.groups
        let snapshotProviderFilter = selectedProviderFilter
        let snapshotUnreadOnly = showOnlyUnread
        let snapshotSearchingArchived = isSearchingArchived
        let snapshotFTS = ftsMatchIDs ?? []
        let snapshotAccountNames = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0.displayName) })
        let snapshotActiveAccountIDs = Set(accounts.filter(\.isActive).map(\.id))
        let snapshotQuery = query
        sidebarFilterTask = Task { @MainActor [weak self] in
            let computed = await Task.detached(priority: .userInitiated) {
                Self.computeSidebarSearch(
                    conversations: snapshotConvs,
                    joinedGroups: snapshotGroups,
                    providerFilter: snapshotProviderFilter,
                    unreadOnly: snapshotUnreadOnly,
                    searchingArchived: snapshotSearchingArchived,
                    query: snapshotQuery,
                    fts: snapshotFTS,
                    accountNamesByID: snapshotAccountNames,
                    activeAccountIDs: snapshotActiveAccountIDs
                )
            }.value
            guard !Task.isCancelled, let self,
                  self.searchText.trimmingCharacters(in: .whitespacesAndNewlines) == snapshotQuery else { return }
            self.filteredConversations = computed.filtered
            self.activeConversations = computed.active
            self.archivedConversations = computed.archived
        }
    }

    // computeSidebarSearch and performSearch moved to AppState+Search.swift

    private func rebuildSidebarConversationsSync(query: String, fts: Set<UUID>) {
        let perfStart = CFAbsoluteTimeGetCurrent()
        defer {
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - perfStart) * 1000
            if elapsedMs >= 50 {
                perfLogger.warning("rebuildSidebarConversations took \(elapsedMs, format: .fixed(precision: 1))ms convs=\(self.conversations.count) active=\(self.activeConversations.count) archived=\(self.archivedConversations.count) hasSearch=\(!self.searchText.isEmpty)")
            }
        }
        let matcher = query.isEmpty ? nil : ChatSearchMatcher(query: query)
        var filtered: [Conversation] = []
        var active: [Conversation] = []
        var archived: [Conversation] = []
        let activeAccountIDs = Set(accounts.filter(\.isActive).map(\.id))
        var hiddenByJoin = Set<UUID>()
        for group in joinedContacts.groups {
            let groupConvs = conversations.filter { activeAccountIDs.contains($0.accountID) && group.contains($0) }
            guard groupConvs.count >= 2 else { continue }
            let primary = groupConvs.max(by: { $0.lastMessageAt < $1.lastMessageAt }) ?? groupConvs[0]
            for conv in groupConvs where conv.id != primary.id {
                hiddenByJoin.insert(conv.id)
            }
        }

        var prefixMatches: [Conversation] = []
        var contactMatches: [Conversation] = []
        var groupMatches: [Conversation] = []
        var todayMessageMatches: [Conversation] = []
        var historyMatches: [Conversation] = []
        let calendar = Calendar.current
        let lowerQuery = query.lowercased()
        let accountNamesByID = matcher == nil ? [:] : Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0.displayName) })

        for conversation in conversations {
            if !activeAccountIDs.contains(conversation.accountID) { continue }
            if hiddenByJoin.contains(conversation.id) { continue }
            if let filter = selectedProviderFilter {
                let members = joinedConversations(for: conversation).filter { activeAccountIDs.contains($0.accountID) }
                if !members.contains(where: { $0.providerID == filter }) { continue }
            }
            if showOnlyUnread {
                let members = joinedConversations(for: conversation).filter { activeAccountIDs.contains($0.accountID) }
                let selectedProvider = selectedJoinedProvider(for: conversation)
                let scopedMembers = selectedProvider.map { p in members.filter { $0.providerID == p } } ?? members
                let unreadTotal = (scopedMembers.isEmpty ? members : scopedMembers).reduce(0) { $0 + $1.unreadCount }
                if unreadTotal == 0 { continue }
            }

            if let matcher {
                // Scope search strictly to Archived when inside Archived, otherwise exclude Archived.
                if isSearchingArchived != conversation.isArchived {
                    if !conversation.isArchived && conversation.parentRemoteID == nil && !isSearchingArchived {
                        active.append(conversation)
                    } else if conversation.isArchived && conversation.parentRemoteID == nil && isSearchingArchived {
                        archived.append(conversation)
                    }
                    continue
                }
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
                continue
            }

            filtered.append(conversation)
            if conversation.parentRemoteID == nil {
                if conversation.isArchived { archived.append(conversation) }
                else { active.append(conversation) }
            }
        }

        if matcher != nil {
            let ranked = prefixMatches + contactMatches + groupMatches + todayMessageMatches + historyMatches
            filteredConversations = ranked
            if isSearchingArchived {
                archivedConversations = ranked.filter { $0.parentRemoteID == nil }
                activeConversations = []
            } else {
                activeConversations = ranked.filter { $0.parentRemoteID == nil }
                archivedConversations = conversations.filter { $0.isArchived && $0.parentRemoteID == nil && !hiddenByJoin.contains($0.id) && activeAccountIDs.contains($0.accountID) }
            }
        } else {
            filteredConversations = filtered
            activeConversations = active
            archivedConversations = archived
        }
    }

    public func subchats(for parent: Conversation) -> [Conversation] {
        filteredConversations.filter {
            $0.accountID == parent.accountID && $0.parentRemoteID == parent.remoteID
        }
    }

    public func loadSubchats(for parent: Conversation) async {
        guard let acc = account(for: parent.accountID), !acc.isDemo else { return }
        isLoadingSubchats = true
        await nativeProtocols.syncSubchats(account: acc, parentConversation: parent)
        await pendingNativePersistence?.value
        await reloadAll()
        isLoadingSubchats = false
    }

    public var archivedUnreadCount: Int {
        archivedConversations.reduce(0) { $0 + $1.unreadCount }
    }
}
