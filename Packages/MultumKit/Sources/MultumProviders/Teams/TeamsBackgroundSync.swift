import Foundation
import MultumCore

struct TeamsInboxSnapshot: Sendable {
    let conversations: [Conversation]
    let lastMessages: [String: Data]
    let peerMRIs: [String: String]
}

/// One receiver per account. Inbox and presence never wait for avatar downloads
/// or for the user to open a conversation.
actor TeamsBackgroundSync {
    typealias InboxFetch = @Sendable () async throws -> (TeamsInboxSnapshot, String?)
    typealias PresenceFetch = @Sendable ([String]) async -> [String: UserPresence]
    let account: Account
    let store: SQLiteStore
    let onSaved: @Sendable (UUID, [Message]) -> Void
    private var peers: [String: String] = [:]
    private var pushConnected = false
    private var eventRefreshTask: Task<Void, Never>?
    private var refreshAgain = false
    private var refreshing = false

    init(account: Account, store: SQLiteStore, onSaved: @escaping @Sendable (UUID, [Message]) -> Void) {
        self.account = account
        self.store = store
        self.onSaved = onSaved
    }

    func run(fetchInbox: @escaping InboxFetch, fetchPresences: @escaping PresenceFetch,
             credentials: @escaping @Sendable () async throws -> AccountCredentials) async {
        await withTaskGroup(of: Void.self) { tasks in
            tasks.addTask { await self.receiveInbox(fetchInbox) }
            tasks.addTask { await self.receivePresence(fetchPresences) }
            tasks.addTask { await self.receiveEvents(credentials: credentials, fetch: fetchInbox) }
        }
    }

    private func receiveEvents(credentials: @escaping @Sendable () async throws -> AccountCredentials, fetch: @escaping InboxFetch) async {
        var backoff = 5.0
        defer { eventRefreshTask?.cancel() }
        while !Task.isCancelled {
            do {
                try await TeamsTrouter.listen(credentials: credentials(), onReady: { await self.connected() },
                                               onChange: { await self.invalidate(fetch) })
                backoff = 5
            } catch {
                if Task.isCancelled { return }
            }
            if pushConnected { backoff = 5 }
            pushConnected = false
            try? await Task.sleep(for: .seconds(backoff))
            backoff = min(backoff * 2, 120)
        }
    }

    private func connected() { pushConnected = true }

    private func invalidate(_ fetch: @escaping InboxFetch) {
        refreshAgain = true
        guard eventRefreshTask == nil else { return }
        eventRefreshTask = Task {
            defer { eventRefreshTask = nil }
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            try? await refresh(fetch)
        }
    }

    private func refresh(_ fetch: @escaping InboxFetch) async throws {
        refreshAgain = true
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        repeat {
            refreshAgain = false
            let (snapshot, selfMRI) = try await fetch()
            try Task.checkCancellation()
            try await apply(snapshot, selfMRI: selfMRI)
        } while refreshAgain && !Task.isCancelled
    }

    private func receiveInbox(_ fetch: @escaping InboxFetch) async {
        var failures = 0
        while !Task.isCancelled {
            do {
                try await refresh(fetch)
                failures = 0
            } catch {
                if Task.isCancelled { return }
                failures = min(failures + 1, 4)
            }
            try? await Task.sleep(for: .seconds(Self.interval(base: pushConnected ? 60 : 4) * pow(2, Double(failures))))
        }
    }

    private func receivePresence(_ fetch: @escaping PresenceFetch) async {
        while !Task.isCancelled {
            let mris = Array(Set(peers.values))
            if !mris.isEmpty {
                let presences = await fetch(mris)
                guard !Task.isCancelled else { return }
                try? await applyPresences(presences)
            }
            try? await Task.sleep(for: .seconds(Self.interval(base: 15)))
        }
    }

    static func interval(base: Double) -> Double {
        let info = ProcessInfo.processInfo
        if info.thermalState == .serious || info.thermalState == .critical { return max(base, 180) }
        if info.isLowPowerModeEnabled || info.thermalState == .fair { return max(base, 60) }
        return base
    }

    func apply(_ snapshot: TeamsInboxSnapshot, selfMRI: String?) async throws {
        peers = snapshot.peerMRIs
        let previous = try await store.fetchConversations(accountID: account.id)
        let byRemoteID = Dictionary(previous.map { ($0.remoteID, $0) }, uniquingKeysWith: { first, _ in first })
        for incoming in snapshot.conversations where incoming.accountID == account.id {
            try Task.checkCancellation()
            try await store.upsertConversation(incoming)
        }
        let persisted = try await store.fetchConversations(accountID: account.id)
        let persistedByRemoteID = Dictionary(persisted.map { ($0.remoteID, $0) }, uniquingKeysWith: { first, _ in first })
        for incoming in snapshot.conversations {
            try Task.checkCancellation()
            guard incoming.accountID == account.id else { continue }
            let old = byRemoteID[incoming.remoteID]
            guard let conversation = persistedByRemoteID[incoming.remoteID] else { continue }
            var changed = old != conversation
            var fresh: [Message] = []
            if let data = snapshot.lastMessages[incoming.remoteID] {
                let messages = TeamsChatServiceClient.parseMessagesJSON(data, conversation: conversation, account: account, selfMRI: selfMRI)
                let existing = try await store.fetchMessages(conversationID: conversation.id, limit: 1).last
                if let latest = messages.last,
                   existing == nil || latest.timestamp >= existing!.timestamp {
                    if existing?.remoteID != latest.remoteID || existing?.body != latest.body
                        || (latest.reactionsAreAuthoritative != false && existing?.reactions != latest.reactions)
                        || existing?.isPinned != latest.isPinned {
                        try await store.upsertMessages([latest])
                        changed = true
                        if existing?.remoteID != latest.remoteID { fresh = [latest] }
                    }
                }
            }
            if changed { onSaved(conversation.id, fresh) }
        }
    }

    func applyPresences(_ presences: [String: UserPresence]) async throws {
        let normalized = Dictionary(presences.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        let conversations = try await store.fetchConversations(accountID: account.id)
        var changedID: UUID?
        for conversation in conversations {
            guard let peer = peers[conversation.remoteID], let presence = normalized[peer.lowercased()],
                  presence != conversation.presence else { continue }
            try await store.updateConversationPresence(accountID: account.id, remoteID: conversation.remoteID, presence: presence)
            changedID = conversation.id
        }
        if let changedID { onSaved(changedID, []) }
    }
}
