import Foundation

public struct SyncSummary: Sendable, Equatable {
    public let syncedAccounts: Int
    public let updatedConversations: Int
    public let newMessages: Int
    public let errors: [String]
    public let succeededAccountIDs: Set<UUID>
    public let failedAccountIDs: Set<UUID>

    public init(
        syncedAccounts: Int,
        updatedConversations: Int,
        newMessages: Int,
        errors: [String],
        succeededAccountIDs: Set<UUID> = [],
        failedAccountIDs: Set<UUID> = []
    ) {
        self.syncedAccounts = syncedAccounts
        self.updatedConversations = updatedConversations
        self.newMessages = newMessages
        self.errors = errors
        self.succeededAccountIDs = succeededAccountIDs
        self.failedAccountIDs = failedAccountIDs
    }
}

/// Resource-conscious background sync coordinator that adapts sync intervals to
/// Low Power Mode and ProcessInfo thermal state.
public actor SyncCoordinator {
    private let store: SQLiteStore
    private let registry: ProviderRegistry
    private let keychain: KeychainStore
    private let notifications: NotificationCoordinator
    private var syncTask: Task<Void, Never>?
    private var prioritizedConversationID: UUID?
    private var backgroundCursorByAccount: [UUID: Int] = [:]
    private var refreshingAccountIDs: Set<UUID> = []
    private var accountSyncEpochs: [UUID: UUID] = [:]

    public func setAccountRefreshInProgress(accountID: UUID, active: Bool) {
        if active {
            refreshingAccountIDs.insert(accountID)
            accountSyncEpochs[accountID] = UUID()
        } else {
            refreshingAccountIDs.remove(accountID)
        }
    }

    private func canPersistSync(accountID: UUID, epoch: UUID?) -> Bool {
        !refreshingAccountIDs.contains(accountID) && accountSyncEpochs[accountID] == epoch
    }

    public func setPrioritizedConversation(_ conversationID: UUID?) {
        prioritizedConversationID = conversationID
    }

    public init(
        store: SQLiteStore,
        registry: ProviderRegistry = .shared,
        keychain: KeychainStore = .shared,
        notifications: NotificationCoordinator
    ) {
        self.store = store
        self.registry = registry
        self.keychain = keychain
        self.notifications = notifications
    }

    /// Computes energy-aware sync cadence based on current power & thermal conditions.
    public nonisolated func recommendedIntervalSeconds() -> TimeInterval {
        let info = ProcessInfo.processInfo
        if info.thermalState == .serious || info.thermalState == .critical {
            return 180
        }
        if info.isLowPowerModeEnabled || info.thermalState == .fair {
            return 60
        }
        return 15
    }

    public func startPeriodicSync(onSynced: @Sendable @escaping (SyncSummary) -> Void) {
        syncTask?.cancel()
        syncTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                let summary = await self.syncAllAccounts(onProgress: onSynced)
                onSynced(summary)
                let delay = self.recommendedIntervalSeconds()
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    public func stopPeriodicSync() {
        syncTask?.cancel()
        syncTask = nil
    }

    @discardableResult
    public func syncAllAccounts(onProgress: (@Sendable (SyncSummary) -> Void)? = nil) async -> SyncSummary {
        let accounts = (try? await store.fetchAccounts()) ?? []
        var syncedCount = 0
        var convCount = 0
        var msgCount = 0
        var errors: [String] = []
        var succeededAccountIDs: Set<UUID> = []
        var failedAccountIDs: Set<UUID> = []

        accountLoop: for account in accounts where !account.isDemo {
            guard !refreshingAccountIDs.contains(account.id) else { continue }
            let epoch = accountSyncEpochs[account.id]
            guard let provider = registry.provider(for: account.providerID) else { continue }
            let credentials = keychain.load(for: account.id)
            do {
                let previousRows = (try? await store.fetchConversations(accountID: account.id)) ?? []
                let previousByRemoteID = Dictionary(
                    previousRows.map { ($0.remoteID, $0) },
                    uniquingKeysWith: { first, _ in first }
                )

                let conversations = try await provider.syncConversations(account: account, credentials: credentials)
                guard canPersistSync(accountID: account.id, epoch: epoch) else { continue accountLoop }
                if !conversations.isEmpty {
                    try await store.upsertConversations(
                        conversations,
                        authoritativePreview: provider is any AuthoritativeConversationPreviewProviding,
                        authoritativeUnreadCount: provider is any AuthoritativeUnreadCountProviding
                    )
                    convCount += conversations.count
                }
                // Publish this account's sidebar before waiting for receipts,
                // message history or any subsequent account's network requests.
                if !conversations.isEmpty {
                    onProgress?(SyncSummary(syncedAccounts: 0, updatedConversations: conversations.count,
                                            newMessages: 0, errors: []))
                }
                if let activeID = prioritizedConversationID,
                   let receipts = provider as? any MessageReceiptRefreshing,
                   let active = try await store.fetchConversations(accountID: account.id).first(where: { $0.id == activeID }) {
                    let local = try await store.fetchMessages(conversationID: activeID, limit: 500)
                    if local.contains(where: { $0.isOutgoing && ($0.deliveryStatus == .sent || $0.deliveryStatus == .delivered) }) {
                        // Receipt lookup failure must not prevent ordinary message sync.
                        if let updated = try? await receipts.refreshMessageReceipts(account: account, conversation: active, messages: local, credentials: credentials),
                           canPersistSync(accountID: account.id, epoch: epoch) {
                            let waitingIDs = Set(local.filter { $0.isOutgoing && ($0.deliveryStatus == .sent || $0.deliveryStatus == .delivered) }.map(\.remoteID))
                            let readIDs = updated.filter { $0.isOutgoing && $0.deliveryStatus == .read && waitingIDs.contains($0.remoteID) }.map(\.remoteID)
                            if !readIDs.isEmpty {
                                let changed = try await store.updateDeliveryStatus(accountID: account.id, remoteIDs: readIDs, status: .read)
                                convCount += changed.count
                            }
                        }
                    }
                }
                // Live receivers commit messages and dispatch notifications at arrival.
                // Their in-memory snapshots must not be treated as complete history.
                if provider is any LiveMessageReceiving {
                    syncedCount += 1
                    succeededAccountIDs.insert(account.id)
                    continue accountLoop
                }
                let persistedRows = try await store.fetchConversations(accountID: account.id)
                let persistedByRemoteID = Dictionary(
                    persistedRows.map { ($0.remoteID, $0) },
                    uniquingKeysWith: { first, _ in first }
                )

                var targets: [Conversation] = []
                var seenTargetIDs = Set<UUID>()

                if let activeID = prioritizedConversationID,
                   let activeConv = persistedRows.first(where: { $0.id == activeID }) {
                    targets.append(activeConv)
                    seenTargetIDs.insert(activeConv.id)
                }

                // Reactions/edits do not necessarily change inbox timestamps.
                // Rotate a bounded batch across all chats instead of skipping
                // unchanged metadata forever (or only considering the top 15).
                let candidates = conversations.filter { !seenTargetIDs.contains((persistedByRemoteID[$0.remoteID] ?? $0).id) }
                let offset = candidates.isEmpty ? 0 : (backgroundCursorByAccount[account.id] ?? 0) % candidates.count
                let rotated = Array(candidates.dropFirst(offset)) + Array(candidates.prefix(offset))
                let changed = rotated.filter { conv in
                    guard let previous = previousByRemoteID[conv.remoteID] else { return true }
                    return conv.lastMessageAt > previous.lastMessageAt
                        || conv.lastMessagePreview != previous.lastMessagePreview
                        || conv.unreadCount > previous.unreadCount
                }
                var backgroundAdded = 0
                // Reserve two slots for rotation even when busy chats keep changing.
                for conv in Array(rotated.prefix(2)) + Array(changed.prefix(3)) + rotated {
                    let persisted = persistedByRemoteID[conv.remoteID] ?? conv
                    guard backgroundAdded < 5, seenTargetIDs.insert(persisted.id).inserted else { continue }
                    targets.append(persisted)
                    backgroundAdded += 1
                }
                backgroundCursorByAccount[account.id] = offset + min(2, candidates.count)

                for persisted in targets {
                    let existing = try await store.fetchMessages(conversationID: persisted.id)
                    let existingRemoteIDs = Set(existing.map(\.remoteID))
                    guard canPersistSync(accountID: account.id, epoch: epoch) else { continue accountLoop }
                    let fetched = try await provider.syncMessages(account: account, conversation: persisted, credentials: credentials)
                    guard canPersistSync(accountID: account.id, epoch: epoch) else { continue accountLoop }
                    if !fetched.isEmpty {
                        try await store.upsertMessages(fetched)
                    }
                    for msg in fetched where !existingRemoteIDs.contains(msg.remoteID) {
                        msgCount += 1
                        await notifications.notifyIfAllowed(
                            account: account,
                            conversation: persisted,
                            message: msg,
                            providerName: provider.descriptor.displayName
                        )
                    }
                }
                onProgress?(SyncSummary(syncedAccounts: 1, updatedConversations: targets.count,
                                        newMessages: 0, errors: [], succeededAccountIDs: [account.id]))
                syncedCount += 1
                succeededAccountIDs.insert(account.id)
            } catch {
                guard canPersistSync(accountID: account.id, epoch: epoch) else { continue accountLoop }
                failedAccountIDs.insert(account.id)
                errors.append("\(account.displayName): \(error.localizedDescription)")
            }
        }

        return SyncSummary(
            syncedAccounts: syncedCount,
            updatedConversations: convCount,
            newMessages: msgCount,
            errors: errors,
            succeededAccountIDs: succeededAccountIDs,
            failedAccountIDs: failedAccountIDs
        )
    }
}
