import Foundation

public struct SyncSummary: Sendable, Equatable {
    public let syncedAccounts: Int
    public let updatedConversations: Int
    public let newMessages: Int
    public let errors: [String]
}

/// Resource-conscious background sync coordinator that adapts sync intervals to
/// Low Power Mode and ProcessInfo thermal state.
public actor SyncCoordinator {
    private let store: SQLiteStore
    private let registry: ProviderRegistry
    private let keychain: KeychainStore
    private let notifications: NotificationCoordinator
    private var syncTask: Task<Void, Never>?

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
                let summary = await self.syncAllAccounts()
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
    public func syncAllAccounts() async -> SyncSummary {
        let accounts = (try? await store.fetchAccounts()) ?? []
        var syncedCount = 0
        var convCount = 0
        var msgCount = 0
        var errors: [String] = []

        for account in accounts where !account.isDemo {
            guard let provider = registry.provider(for: account.providerID) else { continue }
            let credentials = keychain.load(for: account.id)
            do {
                let conversations = try await provider.syncConversations(account: account, credentials: credentials)
                for conv in conversations {
                    try await store.upsertConversation(conv)
                    convCount += 1
                }
                let persistedRows = try await store.fetchConversations(accountID: account.id)
                let persistedByRemoteID = Dictionary(
                    persistedRows.map { ($0.remoteID, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                for conv in conversations.prefix(15) {
                    let persisted = persistedByRemoteID[conv.remoteID] ?? conv
                    let existing = try await store.fetchMessages(conversationID: persisted.id)
                    let existingRemoteIDs = Set(existing.map(\.remoteID))
                    let fetched = try await provider.syncMessages(account: account, conversation: persisted, credentials: credentials)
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
                syncedCount += 1
            } catch {
                errors.append("\(account.displayName): \(error.localizedDescription)")
            }
        }

        return SyncSummary(
            syncedAccounts: syncedCount,
            updatedConversations: convCount,
            newMessages: msgCount,
            errors: errors
        )
    }
}
