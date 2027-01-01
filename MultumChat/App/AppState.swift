import Foundation
import CoreGraphics
import Observation
import OSLog
import UniformTypeIdentifiers
import MultumCore
import MultumProviders
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

private let outgoingLogger = Logger(subsystem: "enotix.MultumChat", category: "OutgoingMessages")
let reactionLogger = Logger(subsystem: "enotix.MultumChat", category: "Reactions")
let perfLogger = Logger(subsystem: "enotix.MultumChat", category: "Perf")

public struct ForwardAttachmentRef: Hashable, Codable, Sendable {
    public let messageID: UUID
    public let attachmentID: UUID

    public init(messageID: UUID, attachmentID: UUID) {
        self.messageID = messageID
        self.attachmentID = attachmentID
    }
}

public struct StagedForwardDraft: Identifiable, Sendable {
    public let id = UUID()
    public let conversationID: UUID
    public let text: String
    public let fileURLs: [URL]

    public init(conversationID: UUID, text: String, fileURLs: [URL]) {
        self.conversationID = conversationID
        self.text = text
        self.fileURLs = fileURLs
    }
}

public struct ForwardDragPayload: Identifiable, Codable, Sendable {
    public static let prefix = "multum-forward:"
    public let messageIDs: [UUID]
    public let attachments: [ForwardAttachmentRef]

    public var id: String { encodedString() }

    public init(messageIDs: [UUID], attachments: [ForwardAttachmentRef]) {
        self.messageIDs = messageIDs
        self.attachments = attachments
    }

    public func encodedString() -> String {
        guard let data = try? JSONEncoder().encode(self),
              let json = String(data: data, encoding: .utf8) else {
            return Self.prefix + "{}"
        }
        return Self.prefix + json
    }

    public static func decode(from string: String) -> ForwardDragPayload? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix) else { return nil }
        let json = String(trimmed.dropFirst(prefix.count))
        guard let data = json.data(using: .utf8),
              let payload = try? JSONDecoder().decode(ForwardDragPayload.self, from: data),
              (!payload.messageIDs.isEmpty || !payload.attachments.isEmpty) else {
            return nil
        }
        return payload
    }
}

public enum StorageProfile: String, Sendable {
    case personal
    case demo

    public static func resolveCurrent() -> StorageProfile {
        if CommandLine.arguments.contains("--demo")
            || ProcessInfo.processInfo.environment["MULTUM_DB_PROFILE"] == "demo" {
            return .demo
        }
        return .personal
    }

    public var databaseFileName: String {
        switch self {
        case .personal: "multum.sqlite"
        case .demo: "multum-demo.sqlite"
        }
    }

    public var keychainService: String {
        switch self {
        case .personal: "enotix.MultumChat.accounts"
        case .demo: "enotix.MultumChat.accounts.demo"
        }
    }

    public var displayLabel: String {
        switch self {
        case .personal: "Personal (\(databaseFileName))"
        case .demo: "Demo / Test (\(databaseFileName))"
        }
    }
}

public struct SyncingAccountNotice: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let providerID: ProviderID
    public let accountName: String
    public let providerName: String
    public let detail: String
}

@MainActor
@Observable
public final class AppState {
    public internal(set) var accounts: [Account] = []
    private enum ConversationMutationField: Hashable { case archived, pinned }
    private struct PendingUIConversationMutation {
        let operationID: UUID
        let value: Bool
    }
    private var storedConversations: [Conversation] = []
    private var pendingOutgoingPreviews: [UUID: Conversation] = [:]
    private var persistedOutgoingPreviewDates: [UUID: Date] = [:]
    private var optimisticConversationMutations: [UUID: [ConversationMutationField: PendingUIConversationMutation]] = [:]
    @ObservationIgnored private var conversationMutationTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var conversationMutationOperations: [UUID: UUID] = [:]
    public private(set) var unreadMentionConversationIDs: Set<UUID> = []
    @ObservationIgnored private var unreadMentionRefreshTask: Task<Void, Never>?

    public func hasUnreadMention(for conversation: Conversation) -> Bool {
        let members = joinedConversations(for: conversation)
        if members.isEmpty {
            return unreadMentionConversationIDs.contains(conversation.id)
        }
        return members.contains { unreadMentionConversationIDs.contains($0.id) }
    }

    public func scheduleUnreadMentionsRefresh() {
        guard unreadMentionRefreshTask == nil else { return }
        unreadMentionRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer { self.unreadMentionRefreshTask = nil }
            try? await Task.sleep(for: .milliseconds(150))
            await self.refreshUnreadMentions()
        }
    }

    public func refreshUnreadMentions() async {
        let currentAccounts = accounts
        let hasAnyUnread = storedConversations.contains { $0.unreadCount > 0 }
        guard hasAnyUnread else {
            if !unreadMentionConversationIDs.isEmpty {
                unreadMentionConversationIDs = []
            }
            return
        }
        guard let store,
              let ids = try? await store.unreadMentionConversationIDs(for: currentAccounts) else { return }
        if ids != unreadMentionConversationIDs {
            unreadMentionConversationIDs = ids
        }
    }

    public private(set) var conversations: [Conversation] {
        get {
            OutgoingMessageProjection.conversations(stored: storedConversations, pending: pendingOutgoingPreviews).map { original in
                var conversation = original
                if let value = optimisticConversationMutations[original.id]?[.archived]?.value { conversation.isArchived = value }
                if let value = optimisticConversationMutations[original.id]?[.pinned]?.value { conversation.isPinned = value }
                return conversation
            }
        }
        set {
            storedConversations = newValue
            for conversation in newValue {
                if let pending = pendingOutgoingPreviews[conversation.id],
                   let persistedAt = persistedOutgoingPreviewDates[conversation.id],
                   persistedAt >= pending.lastMessageAt, conversation.lastMessageAt >= pending.lastMessageAt {
                    pendingOutgoingPreviews.removeValue(forKey: conversation.id)
                    persistedOutgoingPreviewDates.removeValue(forKey: conversation.id)
                }
            }
            rebuildSidebarConversations()
            scheduleUnreadMentionsRefresh()
        }
    }

    private var conversationSelectionGeneration = UUID()
    public var selectedConversationID: UUID? {
        didSet {
            if let openingPersonalConversation, selectedConversationID != openingPersonalConversation.id {
                self.openingPersonalConversation = nil
                personalConversationOpeningError = nil
                openingPersonalParticipant = nil
                openingPersonalSource = nil
                participantNavigationGeneration = UUID()
            }
        }
    }
    public private(set) var openingPersonalConversation: Conversation?
    public private(set) var personalConversationOpeningError: String?
    private var openingPersonalParticipant: Message?
    private var openingPersonalSource: Conversation?
    private var participantNavigationGeneration = UUID()
    private var storedMessages: [Message] = []
    private var pendingOutgoingMessages: [UUID: Message] = [:]
    @ObservationIgnored private var outgoingPersistenceTasks: [UUID: Task<Void, Error>] = [:]
    var optimisticReactions: [UUID: MessageReaction] = [:]
    @ObservationIgnored var reactionTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var reactionOperations: [UUID: UUID] = [:]
    @ObservationIgnored var confirmedOwnReactions: [UUID: MessageReaction] = [:]
    private struct PendingUIMessageMutation {
        let operationID: UUID
        let mutation: MessageMutation
    }
    private var optimisticMessageMutations: [UUID: [MessageMutation.Field: PendingUIMessageMutation]] = [:]
    @ObservationIgnored private var messageMutationTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var messageMutationOperations: [UUID: UUID] = [:]
    public internal(set) var messages: [Message] {
        get {
            let visibleIDs = selectedConversation.map { Set(joinedConversations(for: $0).map(\.id)) } ?? []
            let base = OutgoingMessageProjection.messages(stored: storedMessages, pending: Array(pendingOutgoingMessages.values), visibleConversationIDs: visibleIDs)
            guard !optimisticReactions.isEmpty || !optimisticMessageMutations.isEmpty else { return base }
            return base.compactMap { stored in
                var projected: Message? = stored
                for pending in optimisticMessageMutations[stored.id]?.values ?? Dictionary<MessageMutation.Field, PendingUIMessageMutation>().values {
                    projected = projected.flatMap { pending.mutation.applying(to: $0) }
                }
                guard let message = projected else { return nil }
                guard let reaction = optimisticReactions[message.id] else { return message }
                return message.updatingReactions(message.reactions.filter { !$0.isFromMe } + (reaction.emoji.isEmpty ? [] : [reaction]))
            }
        }
        set { storedMessages = newValue }
    }
    public internal(set) var ftsMatchIDs: Set<UUID>? {
        didSet { rebuildSidebarConversations() }
    }

    @ObservationIgnored
    private var searchTask: Task<Void, Never>?

    public var searchText: String = "" {
        didSet {
            guard searchText != oldValue else { return }
            searchTask?.cancel()
            ftsMatchIDs = nil
            let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                rebuildSidebarConversations()
                return
            }
            searchTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                self?.rebuildSidebarConversations()
                await self?.performSearch()
            }
        }
    }
    public var selectedProviderFilter: ProviderID? = nil {
        didSet { rebuildSidebarConversations() }
    }
    public var showOnlyUnread: Bool = false {
        didSet { rebuildSidebarConversations() }
    }

    public var replyTarget: Message?
    public var editingTarget: Message?
    public var pendingStagedDraft: StagedForwardDraft? = nil
    public var forwardSelectionClearToken: Int = 0
    public var activeSummary: IntelligenceSummary?
    public var smartReplies: [String] = []
    public var isGeneratingSmartReplies: Bool = false
    public var isSummarizing: Bool = false
    public var isLoadingMessages: Bool = false
    public var isLoadingOlderMessages: Bool = false
    public var isLoadingSubchats: Bool = false
    public private(set) var hasCompletedInitialLoad: Bool = false
    public private(set) var historyEndNoteByConversation: [UUID: String] = [:]
    public private(set) var downloadingAttachmentIDs: Set<UUID> = []
    public private(set) var attachmentErrorByID: [UUID: String] = [:]
    public private(set) var refreshingAccountIDs: Set<UUID> = []
    public private(set) var disconnectedAccountIDs: Set<UUID> = []
    public private(set) var hasMoreLocalMessagesByConversation: [UUID: Bool] = [:]

    // Enough to fill the viewport; older messages are loaded only on demand.
    private let initialMessagePageSize = 20
    private let olderMessagePageSize = 50
    private var recentMessagesCache: [UUID: [Message]] = [:]
    private var recentMessagesOrder: [UUID] = []
    private var smartRepliesCache: [UUID: [String]] = [:]

    private func updateSmartReplies(for snapshot: [Message], conversationID: UUID) async {
        let generation = conversationSelectionGeneration
        guard selectedConversationID == conversationID, messages == snapshot else { return }
        let replies = await intelligenceEngine.quickReplies(for: snapshot)
        guard selectedConversationID == conversationID,
              conversationSelectionGeneration == generation, messages == snapshot else { return }
        smartRepliesCache[conversationID] = replies
        smartReplies = replies
        isGeneratingSmartReplies = false
    }

    private func cacheMessages(_ msgs: [Message], for conversationID: UUID) {
        let tail = msgs.count > initialMessagePageSize ? Array(msgs.suffix(initialMessagePageSize)) : msgs
        recentMessagesCache[conversationID] = tail
        recentMessagesOrder.removeAll { $0 == conversationID }
        recentMessagesOrder.append(conversationID)
        if recentMessagesOrder.count > 12 {
            let evicted = recentMessagesOrder.removeFirst()
            recentMessagesCache.removeValue(forKey: evicted)
            smartRepliesCache.removeValue(forKey: evicted)
        }
    }

    public func isAccountDisconnected(_ accountID: UUID) -> Bool {
        disconnectedAccountIDs.contains(accountID)
    }

    public let favoriteChats = FavoriteChatsStore.shared

    public func isProviderDisconnected(_ providerID: ProviderID) -> Bool {
        accounts.contains { !$0.isDemo && $0.providerID == providerID && disconnectedAccountIDs.contains($0.id) }
    }

    public func markAccountConnected(_ accountID: UUID) {
        disconnectedAccountIDs.remove(accountID)
    }

    public func markAccountDisconnected(_ accountID: UUID) {
        disconnectedAccountIDs.insert(accountID)
    }

    private func applySyncSummaryConnectionStates(_ summary: SyncSummary) {
        for id in summary.succeededAccountIDs {
            disconnectedAccountIDs.remove(id)
        }
        for id in summary.failedAccountIDs {
            disconnectedAccountIDs.insert(id)
        }
    }

    private static func isConnectionOrAuthError(_ errorText: String) -> Bool {
        let lower = errorText.lowercased()
        return lower.contains("401")
            || lower.contains("unauthorized")
            || lower.contains("sign in")
            || lower.contains("sign-in")
            || lower.contains("session expired")
            || lower.contains("rejected")
            || lower.contains("authentication")
            || lower.contains("not connected")
            || lower.contains("disconnected")
            || lower.contains("offline")
            || lower.contains("timed out")
            || lower.contains("network")
            || lower.contains("connection")
            || lower.contains("logged out")
            || lower.contains("not linked")
    }
    public var isSyncing: Bool = false
    public var syncStatusMessage: String?
    public private(set) var syncingAccounts: [UUID: SyncingAccountNotice] = [:]
    public var lastSyncBanner: String?
    public var engineStatusText: String = "Apple On-Device Intelligence"
    public var dbStats: (accounts: Int, conversations: Int, messages: Int) = (0, 0, 0)
    public var isSettingsPresented: Bool = false
    public var isJokeVoiceEnabled: Bool = false
    public var isCallAllMuted: Bool = false
    public var isSelectedChatNearBottom: Bool = true
    public var remoteCallVideoFrame: CGImage?

    public let storageProfile: StorageProfile
    public let callCoordinator = CallCoordinator()
    public let intelligenceEngine = LocalIntelligenceEngine()
    public let notificationCoordinator = NotificationCoordinator()
    public let nativeProtocols = NativeProtocolManager()
    public let telegramVoIP = TelegramVoIPEngine()
    public let webBridge = WebSessionBridge()
    public let registry = ProviderRegistry.shared
    public let keychain: KeychainStore
    let calendarAgenda = CalendarAgendaModel()

    func refreshCalendar(force: Bool = false) async {
        guard let store else { return }
        await calendarAgenda.load(accounts: accounts, registry: registry, keychain: keychain, store: store, cacheReader: messageReader ?? store, force: force)
    }

    var store: SQLiteStore?
    private var messageReader: SQLiteStore?
    private var syncCoordinator: SyncCoordinator?
    private var didBootstrap = false
    @ObservationIgnored var liveReceiverTasks: [UUID: Task<Void, Never>] = [:]
    private var failedMessageLoadConversationID: UUID?
    public var messageRecoveryConversationID: UUID?
    private var lastOlderLoadByConversation: [UUID: Date] = [:]
    private var activeOlderLoadToken: UUID?
    private var activeOlderHistoryRequest: (conversationID: UUID, oldest: Date, limit: Int)?
    @ObservationIgnored private var pendingOlderNativePersistence: Task<Void, Never>?
    private var pendingNativePersistence: Task<Void, Never>?
    private var reloadDebounceTask: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?
    private var prefetchConversationID: UUID?
    private var activeTeamsPollTask: Task<Void, Never>?
    private var calendarRefreshTask: Task<Void, Never>?
    private var unreadPrefetchTask: Task<Void, Never>?
    private var unreadPrefetchTimestamps: [UUID: Date] = [:]
    private var bufferedConversationsByAccount: [UUID: [NativeConversationUpdate]] = [:]
    private var bufferedMessagesByAccount: [UUID: [(ProviderID, [NativeMessagePayload])]] = [:]

    public init(storageProfile: StorageProfile = .resolveCurrent()) {
        self.storageProfile = storageProfile
        self.keychain = KeychainStore(service: storageProfile.keychainService)
    }

    public var databaseFileName: String {
        storageProfile.databaseFileName
    }

    public func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        ProviderBootstrap.registerAll(into: registry, keychain: keychain)
        CalendarReminderPresenter.shared.startMonitoring { [weak self] in
            self?.calendarAgenda.events ?? []
        }
        joinedContacts.onChange = { [weak self] in
            guard let self else { return }
            self.joinedContactsRevision += 1
            self.rebuildSidebarConversations()
            if let selID = self.selectedConversationID {
                Task { await self.refreshSelectedMessages(conversationID: selID) }
            }
        }

        do {
            let dbPath = Self.databasePath(fileName: storageProfile.databaseFileName)
            let sqlite = try SQLiteStore(path: dbPath)
            self.store = sqlite
            self.messageReader = try SQLiteStore(path: dbPath, readOnly: true)
            self.wireNativeProtocolCallbacks(store: sqlite)
            self.callCoordinator.onAcceptCall = { [weak self] session in
                await self?.nativeProtocols.acceptCall(session: session)
            }
            self.callCoordinator.onEndOrDeclineCall = { [weak self] session in
                self?.isJokeVoiceEnabled = false
                self?.isCallAllMuted = false
                self?.remoteCallVideoFrame = nil
                self?.telegramVoIP.stop()
                await self?.nativeProtocols.endOrDeclineCall(session: session)
            }
            self.syncCoordinator = SyncCoordinator(
                store: sqlite,
                registry: registry,
                keychain: keychain,
                notifications: notificationCoordinator
            )

            if storageProfile == .demo {
                try await DemoDataSeeder.seedIfNeeded(store: sqlite)
            }
            await notificationCoordinator.requestAuthorizationIfAvailable()
            engineStatusText = await intelligenceEngine.engineStatus
            await reloadAll()
            hasCompletedInitialLoad = true

            if storageProfile == .personal {
                startBackgroundCalendarRefresh()
            }

            if storageProfile == .personal, accounts.contains(where: { !$0.isDemo }) {
                connectNativeAccounts()
                for account in accounts where !account.isDemo && account.isActive { startLiveReceiverIfNeeded(account: account) }
                startActiveTeamsChatPolling()
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(3))
                    self?.syncWebAccounts()
                }
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(4))
                self?.scheduleUnreadConversationsPrefetch()
            }

            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard let self else { return }
                await self.syncCoordinator?.startPeriodicSync { [weak self] summary in
                    Task { @MainActor in
                        guard let self else { return }
                        self.applySyncSummaryConnectionStates(summary)
                        if summary.newMessages > 0 || summary.updatedConversations > 0 {
                            await self.reloadAll()
                        }
                    }
                }
            }
        } catch {
            hasCompletedInitialLoad = true
            scheduleUnreadConversationsPrefetch()
            lastSyncBanner = "Storage error: \(error.localizedDescription)"
        }
    }

    private func startBackgroundCalendarRefresh() {
        calendarRefreshTask?.cancel()
        calendarRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                await self.refreshCalendar()
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    return
                }
            }
        }
    }

    private func startActiveTeamsChatPolling() {
        activeTeamsPollTask?.cancel()
        activeTeamsPollTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                tick &+= 1
                guard !Task.isCancelled, let self else { break }
                guard let conv = self.selectedConversation,
                      let acc = self.account(for: conv.accountID),
                      !acc.isDemo,
                      let store = self.store else {
                    continue
                }
                if conv.providerID == .telegram {
                    // Live MTProto push handles new messages; only short-poll reactions every ~9s.
                    if tick % 3 == 0 {
                        let tailIDs = Set(self.messages.suffix(20).map(\.id))
                        if !tailIDs.isEmpty {
                            await self.refreshVisibleReactions(conversationID: conv.id, visibleMessageIDs: tailIDs)
                        }
                    }
                    continue
                }
                guard conv.providerID == .teams,
                      let provider = self.registry.provider(for: .teams) else {
                    continue
                }
                let creds = self.keychain.load(for: acc.id)
                guard let fetched = try? await provider.syncMessages(account: acc, conversation: conv, credentials: creds),
                      !fetched.isEmpty else {
                    continue
                }
                try? await store.upsertMessages(fetched)
                let currentConversations = self.conversations
                let changedConversations = await Task.detached(priority: .utility) { () -> [Conversation]? in
                    guard let updated = try? await store.fetchConversations(),
                          updated != currentConversations else {
                        return nil
                    }
                    return updated
                }.value
                if let changedConversations {
                    self.conversations = changedConversations
                }
                await self.refreshSelectedMessages(conversationID: conv.id)
            }
        }
    }

    public var registeredDescriptors: [ProviderDescriptor] {
        registry.allDescriptors()
    }

    public var visibleSyncingNotices: [SyncingAccountNotice] {
        syncingAccounts.values
            .filter { notice in
                if let filter = selectedProviderFilter {
                    return notice.providerID == filter
                }
                return true
            }
            .sorted {
                if $0.providerName != $1.providerName {
                    return $0.providerName < $1.providerName
                }
                return $0.accountName < $1.accountName
            }
    }

    public private(set) var filteredConversations: [Conversation] = []
    public let joinedContacts = JoinedContactStore.shared
    public private(set) var joinedContactsRevision: Int = 0
    public private(set) var mediaDownloadRevision: Int = 0
    public var activeConversations: [Conversation] = []
    public private(set) var archivedConversations: [Conversation] = []
    public var isSearchingArchived: Bool = false {
        didSet {
            guard isSearchingArchived != oldValue else { return }
            rebuildSidebarConversations()
        }
    }

    // Build once when the data or filters change, never for each List row update.
    // Search uses staged ranking: 1) contact names, 2) group names, 3) today's
    // messages, 4) background full-history FTS matches. Archived chats are
    // excluded unless `isSearchingArchived` is true (and then only archived match).
    @ObservationIgnored
    private var sidebarFilterTask: Task<Void, Never>?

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

    public func joinedConversations(for conversation: Conversation) -> [Conversation] {
        guard let group = joinedContacts.group(containing: conversation) else {
            return [conversation]
        }
        let members = conversations.filter { group.contains($0) }
        return members.isEmpty ? [conversation] : members
    }

    public func isJoinedConversation(_ conversation: Conversation) -> Bool {
        joinedConversations(for: conversation).count >= 2
    }

    public func selectedJoinedProvider(for conversation: Conversation) -> ProviderID? {
        _ = joinedContactsRevision
        return joinedContacts.selectedProvider(for: conversation)
    }

    public func toggleJoinedProvider(_ providerID: ProviderID, for conversation: Conversation) {
        joinedContacts.toggleSelectedProvider(providerID, for: conversation)
        joinedContactsRevision &+= 1
        if let selID = selectedConversationID {
            let selMembers = selectedConversation.map { joinedConversations(for: $0) } ?? []
            if selID == conversation.id || selMembers.contains(where: { $0.id == conversation.id }) {
                recentMessagesCache.removeValue(forKey: selID)
                Task { await self.selectConversation(selID) }
            }
        }
    }

    /// Returns a conversation snapshot whose unread count and last message reflect
    /// the selected provider filter for a joined contact group, if one is active.
    public func joinedDisplayConversation(for conversation: Conversation) -> Conversation {
        let members = joinedConversations(for: conversation)
        guard members.count >= 2,
              let selectedProvider = selectedJoinedProvider(for: conversation) else {
            return conversation
        }
        let filtered = members.filter { $0.providerID == selectedProvider }
        guard !filtered.isEmpty else { return conversation }
        var copy = conversation
        copy.unreadCount = filtered.reduce(0) { $0 + $1.unreadCount }
        if let latest = filtered.max(by: { $0.lastMessageAt < $1.lastMessageAt }) {
            copy.lastMessageAt = latest.lastMessageAt
            copy.lastMessagePreview = latest.lastMessagePreview
        }
        return copy
    }

    public func joinedPresence(for conversation: Conversation) -> UserPresence {
        PresenceAggregator.combined(joinedConversations(for: conversation).map(\.presence))
    }

    public func defaultSendConversation(for conversation: Conversation, messages: [Message]) -> Conversation {
        let members = joinedConversations(for: conversation)
        guard members.count >= 2 else { return conversation }
        if let lastMsg = messages.max(by: { $0.timestamp < $1.timestamp }),
           let match = members.first(where: { $0.id == lastMsg.conversationID }) {
            return match
        }
        return members.max(by: { $0.lastMessageAt < $1.lastMessageAt }) ?? conversation
    }

    public func joinConversations(_ primary: Conversation, with others: [Conversation]) async {
        guard joinedContacts.join(primary, with: others) != nil else {
            lastSyncBanner = L("Could not join the selected chats.")
            return
        }
        if let selID = selectedConversationID {
            await refreshSelectedMessages(conversationID: selID)
        }
    }

    public func unjoinConversation(_ conversation: Conversation) async {
        joinedContacts.unjoin(conversation)
        if let selID = selectedConversationID {
            await refreshSelectedMessages(conversationID: selID)
        }
    }

    public func separateJoinedGroup(containing conversation: Conversation) async {
        joinedContacts.separateGroup(containing: conversation)
        if let selID = selectedConversationID {
            await refreshSelectedMessages(conversationID: selID)
        }
    }

    private func fetchMergedMessages(for conversationID: UUID, limit: Int, using reader: SQLiteStore, before: Message? = nil) async throws -> [Message] {
        let ids = conversations.first(where: { $0.id == conversationID }).map { conv in
            let members = joinedConversations(for: conv)
            if let selectedProvider = selectedJoinedProvider(for: conv) {
                let filtered = members.filter { $0.providerID == selectedProvider }
                if !filtered.isEmpty { return filtered.map(\.id) }
            }
            return members.map(\.id)
        } ?? [conversationID]
        if ids.count == 1, let id = ids.first {
            return try await reader.fetchMessages(conversationID: id, limit: limit, beforeTimestamp: before?.timestamp)
        }
        return try await reader.fetchMessages(conversationIDs: ids, limit: limit, before: before)
    }

    private func mergedVisibleSnapshot(_ loaded: [Message], for conversationID: UUID) -> [Message] {
        let ids = Set(conversations.first(where: { $0.id == conversationID })
            .map { joinedConversations(for: $0).map(\.id) } ?? [])
        let fetched = loaded.filter { ids.contains($0.conversationID) }
        let visible = storedMessages.filter { ids.contains($0.conversationID) }
        return ids.count > 1
            ? MessageStreamUpdatePolicy.joinedSnapshot(fetched, preserving: visible)
            : MessageStreamUpdatePolicy.backgroundSnapshot(fetched, preserving: visible)
    }

    public var selectedConversation: Conversation? {
        guard let id = selectedConversationID else { return nil }
        return conversations.first { $0.id == id }
    }

    public func account(for id: UUID) -> Account? {
        accounts.first { $0.id == id }
    }

    public func hasMultipleAccounts(for providerID: ProviderID) -> Bool {
        accounts.filter { $0.providerID == providerID }.count > 1
    }

    func providerDisplayName(for providerID: ProviderID) -> String {
        registry.descriptor(for: providerID)?.displayName ?? providerID.rawValue
    }

    /// Refresh metadata without changing the loaded history window or publishing
    /// a suspended fetch into a different conversation selection.
    func refreshSelectedMessages(conversationID: UUID) async {
        guard let store, selectedConversationID == conversationID else { return }
        let generation = conversationSelectionGeneration
        let snapshot = storedMessages
        let limit = max(snapshot.count, initialMessagePageSize)
        guard let loaded = try? await fetchMergedMessages(for: conversationID, limit: limit, using: store),
              selectedConversationID == conversationID,
              conversationSelectionGeneration == generation else { return }
        // Another update or history page won the race. The regular reload will
        // reconcile SQLite without discarding that newer visible snapshot.
        guard storedMessages == snapshot else {
            scheduleDebouncedReload()
            return
        }
        let refreshed = mergedVisibleSnapshot(loaded, for: conversationID)
        if storedMessages != refreshed { messages = refreshed }
        cacheMessages(refreshed, for: conversationID)
    }

    public func reloadAll() async {
        guard let store else { return }
        do {
            accounts = try await store.fetchAccounts()
            let previousConversations = Dictionary(storedConversations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var nextConversations = try await store.fetchConversations()
            for index in nextConversations.indices {
                if let pending = pendingReads[nextConversations[index].id],
                   nextConversations[index].lastMessageAt <= pending.latest {
                    nextConversations[index].unreadCount = 0
                }
            }
            conversations = nextConversations
            for conversation in nextConversations where ConversationRefreshPolicy.shouldRefresh(
                conversation, previous: previousConversations[conversation.id]
            ) {
                requestConversationRefresh(conversation)
            }
            dbStats = try await store.statsSummary()
            if let selID = selectedConversationID {
                let generation = conversationSelectionGeneration
                let snapshot = storedMessages
                let fetchLimit = max(messages.count, initialMessagePageSize)
                let loaded = try await fetchMergedMessages(for: selID, limit: fetchLimit, using: store)
                guard selectedConversationID == selID, conversationSelectionGeneration == generation else { return }
                guard storedMessages == snapshot else {
                    scheduleDebouncedReload()
                    return
                }
                let refreshed = mergedVisibleSnapshot(loaded, for: selID)
                if storedMessages != refreshed { messages = refreshed }
                cacheMessages(refreshed, for: selID)
                guard selectedConversationID == selID, conversationSelectionGeneration == generation else { return }
                if isSelectedChatNearBottom,
                   let selConv = conversations.first(where: { $0.id == selID }),
                   selConv.unreadCount > 0,
                   ConversationReadPolicy.canMarkRead(selConv, messages: loaded) {
                    await markVisibleConversationRead()
                }
                await updateSmartReplies(for: loaded, conversationID: selID)
            }
        } catch {
            lastSyncBanner = error.localizedDescription
        }
    }

    public func selectConversation(_ id: UUID?) async {
        guard selectedConversationID != id else {
            if let selectedConversation {
                for member in joinedConversations(for: selectedConversation) { requestConversationRefresh(member) }
            }
            return
        }
        let generation = UUID()
        conversationSelectionGeneration = generation
        messageRecoveryConversationID = nil
        selectedConversationID = id
        Task { await syncCoordinator?.setPrioritizedConversation(id) }
        if let id, let cached = recentMessagesCache[id], !cached.isEmpty {
            messages = cached
            smartReplies = smartRepliesCache[id] ?? []
        } else {
            messages = []
            smartReplies = []
        }
        isSelectedChatNearBottom = true
        replyTarget = nil
        editingTarget = nil
        activeSummary = nil
        isLoadingMessages = id != nil && messages.isEmpty
        isLoadingOlderMessages = false
        activeOlderLoadToken = nil
        activeOlderHistoryRequest = nil
        joinedHistoryLoadID = nil
        isGeneratingSmartReplies = false
        // The temporary selection has no provider address or persisted history.
        // Resolution below will replace it with a real, sendable conversation.
        if let id, openingPersonalConversation?.id == id { return }
        guard let id, let store else {
            messages = []
            smartReplies = []
            isGeneratingSmartReplies = false
            isLoadingMessages = false
            return
        }
        do {
            let reader = messageReader ?? store
            let loaded = try await fetchMergedMessages(for: id, limit: initialMessagePageSize, using: reader)
            guard selectedConversationID == id, conversationSelectionGeneration == generation else { return }
            isLoadingMessages = false
            hasMoreLocalMessagesByConversation[id] = loaded.count >= initialMessagePageSize
            if messages != loaded {
                messages = loaded
            }
            cacheMessages(loaded, for: id)
            // Clean up any stuck local-... duplicates off the critical path so the writer
            // SQLite actor never blocks initial message rendering.
            if let primary = conversations.first(where: { $0.id == id }) {
                let memberIDs = joinedConversations(for: primary).map(\.id)
                Task { @MainActor [weak self] in
                    guard let self, let store = self.store else { return }
                    var removedAny = false
                    for memberID in memberIDs {
                        if let removed = try? await store.removeConfirmedLocalDuplicates(conversationID: memberID), removed > 0 {
                            removedAny = true
                        }
                    }
                    if removedAny, self.selectedConversationID == id {
                        await self.refreshSelectedMessages(conversationID: id)
                    }
                }
            }
            // Publish the local page before any Keychain, native bridge, receipt,
            // media or AI work can occupy the main actor. This task is not on
            // the critical path of selecting a conversation.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(80))
                guard let self, self.selectedConversationID == id,
                      self.conversationSelectionGeneration == generation else { return }
                await self.finishOpeningConversation(id, generation: generation, loaded: loaded, store: store)
            }
        } catch {
            guard selectedConversationID == id, conversationSelectionGeneration == generation else { return }
            isLoadingMessages = false
            lastSyncBanner = error.localizedDescription
        }
    }

    private func finishOpeningConversation(_ id: UUID, generation: UUID, loaded: [Message], store: SQLiteStore) async {
        Task { @MainActor [weak self] in
            guard let self, self.selectedConversationID == id, self.conversationSelectionGeneration == generation else { return }
            await self.markVisibleConversationRead(force: true)
        }
        guard selectedConversationID == id, conversationSelectionGeneration == generation else { return }
        if let conversation = selectedConversation {
            Task { await self.refreshReceiptStatuses(conversation: conversation) }
        }
        scheduleMediaPrefetch(for: id)
        isGeneratingSmartReplies = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard self.conversationSelectionGeneration == generation else { return }
            await self.updateSmartReplies(for: loaded, conversationID: id)
        }

        if let conversation = selectedConversation {
            for member in joinedConversations(for: conversation) { requestConversationRefresh(member) }
        }
    }

    @ObservationIgnored private var conversationRefreshTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var conversationRefreshAgain: [UUID: Conversation] = [:]
    @ObservationIgnored private var queuedConversationRefreshes: [UUID: Conversation] = [:]

    /// Each conversation owns its request, independently of account polling and selection.
    /// A signal received during a request gets one follow-up instead of being dropped.
    private func requestConversationRefresh(_ conversation: Conversation) {
        guard !conversation.hasSubchats, !refreshingAccountIDs.contains(conversation.accountID),
              let account = account(for: conversation.accountID), !account.isDemo,
              let descriptor = registry.descriptor(for: account.providerID), let store else { return }
        if conversationRefreshTasks[conversation.id] != nil {
            conversationRefreshAgain[conversation.id] = conversation
            return
        }
        let isSelected = selectedConversation.map {
            joinedConversations(for: $0).contains(where: { $0.id == conversation.id })
        } ?? false
        if conversationRefreshTasks.count >= 3 && !isSelected {
            queuedConversationRefreshes[conversation.id] = conversation
            return
        }
        queuedConversationRefreshes.removeValue(forKey: conversation.id)
        conversationRefreshTasks[conversation.id] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.conversationRefreshTasks.removeValue(forKey: conversation.id)
                if let again = self.conversationRefreshAgain.removeValue(forKey: conversation.id) {
                    self.requestConversationRefresh(again)
                }
                if self.conversationRefreshTasks.count < 3,
                   let next = self.queuedConversationRefreshes.values.max(by: { $0.lastMessageAt < $1.lastMessageAt }) {
                    self.queuedConversationRefreshes.removeValue(forKey: next.id)
                    self.requestConversationRefresh(next)
                }
                if let selected = self.selectedConversation {
                    self.isLoadingMessages = self.joinedConversations(for: selected).contains {
                        self.conversationRefreshTasks[$0.id] != nil
                    }
                }
            }
            if let selected = self.selectedConversation,
               self.joinedConversations(for: selected).contains(where: { $0.id == conversation.id }) {
                self.isLoadingMessages = true
            }
            do {
                if descriptor.authStrategy == .qrOrPhone {
                    if self.nativeProtocols.isConnectedByAccount[account.id] != true {
                        self.nativeProtocols.connect(account: account)
                    }
                    let local = (try? await store.fetchMessages(conversationID: conversation.id, limit: 50)) ?? []
                    self.nativeProtocols.restoreIncompleteMessages(account: account, conversation: conversation, messages: local)
                    try await self.nativeProtocols.refreshMessages(account: account, conversation: conversation)
                    await self.pendingNativePersistence?.value
                } else {
                    let fetched: [Message]
                    if self.shouldUseWebBridge(for: account, descriptor: descriptor) {
                        let result: WebMessagesResult = await withCheckedContinuation { continuation in
                            self.webBridge.syncMessages(account: account, conversation: conversation, descriptor: descriptor) {
                                continuation.resume(returning: $0)
                            }
                        }
                        if let note = result.note { throw ProviderError.networkFailure(note) }
                        fetched = result.messages
                    } else if let provider = self.registry.provider(for: account.providerID) {
                        fetched = try await provider.syncMessages(account: account, conversation: conversation,
                            credentials: self.keychain.load(for: account.id))
                    } else { return }
                    try Task.checkCancellation()
                    guard self.account(for: account.id) != nil, !self.refreshingAccountIDs.contains(account.id) else { return }
                    try await store.upsertMessages(fetched)
                    self.scheduleAutoForwardIfNeeded(for: fetched)
                }
                if let selected = self.selectedConversation,
                   self.joinedConversations(for: selected).contains(where: { $0.id == conversation.id }) {
                    self.failedMessageLoadConversationID = nil
                    await self.refreshSelectedMessages(conversationID: selected.id)
                    self.scheduleMediaPrefetch(for: selected.id)
                    await self.markVisibleConversationRead()
                }
            } catch is CancellationError {
                // Account refresh/deletion owns the next snapshot.
            } catch {
                if Self.isConnectionOrAuthError(error.localizedDescription) { self.markAccountDisconnected(account.id) }
                if let selected = self.selectedConversation,
                   self.joinedConversations(for: selected).contains(where: { $0.id == conversation.id }) {
                    self.failedMessageLoadConversationID = selected.id
                    if error is WebMessageRecoveryRequired { self.messageRecoveryConversationID = selected.id }
                    self.lastSyncBanner = "\(descriptor.displayName) messages error: \(error.localizedDescription)"
                }
            }
        }
    }

    // Keep an optimistic email receipt independent of chat selection and suppress
    // duplicate requests while its network acknowledgement is outstanding.
    private struct PendingRead {
        let token: UUID
        let unread: Int
        let latest: Date
        var followUp: Bool = false
    }
    private var pendingReads: [UUID: PendingRead] = [:]

    private func markVisibleConversationRead(force: Bool = false) async {
        guard let conversation = selectedConversation,
              conversation.unreadCount > 0,
              let store else { return }
        if !force {
            guard isSelectedChatNearBottom,
                  ConversationReadPolicy.canMarkRead(conversation, messages: messages) else { return }
        }
        let id = conversation.id
        if var inFlight = pendingReads[id] {
            inFlight.followUp = true
            pendingReads[id] = inFlight
            if let index = conversations.firstIndex(where: { $0.id == id }) {
                conversations[index].unreadCount = 0
            }
            return
        }
        let token = UUID()
        let previousUnread = conversation.unreadCount
        let targetDate = conversation.lastMessageAt
        let displayed = messages
        pendingReads[id] = PendingRead(token: token, unread: previousUnread, latest: targetDate)
        if let index = conversations.firstIndex(where: { $0.id == id }) {
            conversations[index].unreadCount = 0
        }
        if messageRecoveryConversationID == id { messageRecoveryConversationID = nil }

        let account = account(for: conversation.accountID)
        let isDemo = account?.isDemo ?? true
        let descriptor = account.flatMap { registry.descriptor(for: $0.providerID) }
        let provider = account.flatMap { registry.provider(for: $0.providerID) }
        let credentials = account.map { keychain.load(for: $0.id) }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await store.markConversationRead(conversationID: id, upTo: targetDate)
                if !isDemo, let account, let descriptor {
                    if descriptor.authStrategy == .qrOrPhone {
                        self.nativeProtocols.markConversationRead(account: account, conversation: conversation, messages: displayed)
                    } else if let provider, let credentials {
                        try await provider.markConversationRead(account: account, conversation: conversation,
                                                                messages: displayed, credentials: credentials)
                        try? await store.markConversationRead(conversationID: id, upTo: targetDate)
                    }
                }
                let shouldFollowUp = self.pendingReads[id]?.token == token && (self.pendingReads[id]?.followUp ?? false)
                if self.pendingReads[id]?.token == token {
                    self.pendingReads.removeValue(forKey: id)
                }
                if shouldFollowUp, self.selectedConversationID == id {
                    await self.markVisibleConversationRead(force: true)
                }
            } catch {
                if self.pendingReads[id]?.token == token {
                    let stored = try? await store.fetchConversations(accountID: conversation.accountID).first(where: { $0.id == id })
                    let unread = max(previousUnread, stored?.unreadCount ?? 0)
                    try? await store.setConversationUnreadCount(conversationID: id, unreadCount: unread)
                    if let index = self.conversations.firstIndex(where: { $0.id == id }) {
                        self.conversations[index].unreadCount = unread
                    }
                    self.pendingReads.removeValue(forKey: id)
                }
                if conversation.providerID == .email {
                    self.lastSyncBanner = "Email read status: \(error.localizedDescription)"
                } else {
                    print("[AppState] markConversationRead failed for \(conversation.providerID.rawValue): \(error.localizedDescription)")
                }
            }
        }
    }

    public func retrySelectedMessageLoad() async {
        guard let id = selectedConversationID else { return }
        selectedConversationID = nil
        lastSyncBanner = nil
        await selectConversation(id)
    }

    /// Reuse a personal chat, or ask the provider to open one without sending.
    public func selectConversation(withParticipant message: Message) async {
        guard let source = selectedConversation,
              source.isGroup, source.id == message.conversationID,
              source.accountID == message.accountID, source.providerID == message.providerID,
              !message.isOutgoing else { return }
        await openPersonalConversation(with: message, from: source)
    }

    public func selectConversation(with contact: ContactInformation, from conversation: Conversation) async {
        guard let source = selectedConversation, source.id == conversation.id,
              source.accountID == conversation.accountID, source.providerID == conversation.providerID else { return }
        let participant = Message(conversationID: source.id, accountID: source.accountID, providerID: source.providerID,
                                  remoteID: "contact-\(UUID())", senderID: contact.id, senderName: contact.name, body: "")
        await openPersonalConversation(with: participant, from: source)
    }

    public func selectConversation(with mention: MessageMention, in message: Message) async {
        guard mention.kind == .person, let id = mention.participantID, let source = selectedConversation,
              source.id == message.conversationID, source.accountID == message.accountID,
              source.providerID == message.providerID else { return }
        await selectConversation(with: ContactInformation(id: id, name: mention.displayName), from: source)
    }

    public func localConversationInformation(_ conversation: Conversation) -> ConversationInformation {
        let loaded = selectedConversationID == conversation.id ? messages : []
        var seen: Set<String> = []
        let contacts = loaded.filter { !$0.isOutgoing && !$0.senderID.isEmpty && seen.insert($0.senderID).inserted }.map {
            ContactInformation(id: $0.senderID, name: $0.senderName,
                avatarURL: conversation.isGroup ? nil : conversation.avatarURL,
                fields: $0.senderAddress.map { [InformationField("Email", $0)] } ?? [])
        }
        var fields: [InformationField] = []
        if let subtitle = conversation.displaySubtitle { fields.append(InformationField("Account", subtitle)) }
        if let count = conversation.participantCount { fields.append(InformationField("Participants", String(count))) }
        if let address = conversation.senderAddress { fields.append(InformationField("Email", address)) }
        if conversation.presence != .unknown { fields.append(InformationField("Status", conversation.presence.rawValue.capitalized)) }
        return ConversationInformation(title: conversation.title, avatarURL: conversation.avatarURL,
                                       fields: fields, participants: contacts)
    }

    public func loadConversationInformation(_ conversation: Conversation) async throws -> ConversationInformation {
        let local = localConversationInformation(conversation)
        guard let account = account(for: conversation.accountID), !account.isDemo else { return local }
        if conversation.providerID == .telegram, conversation.isGroup {
            let participants = try await nativeProtocols.telegramParticipants(account: account, chatRemoteID: conversation.remoteID)
            if !participants.isEmpty {
                return ConversationInformation(
                    title: local.title,
                    avatarURL: local.avatarURL,
                    fields: local.fields,
                    participants: participants
                )
            }
            return local
        }
        if conversation.providerID == .whatsapp, conversation.isGroup {
            let participants = try await nativeProtocols.whatsappParticipants(account: account, chatRemoteID: conversation.remoteID)
            if !participants.isEmpty {
                return ConversationInformation(
                    title: local.title,
                    avatarURL: local.avatarURL,
                    fields: local.fields,
                    participants: participants
                )
            }
            return local
        }
        guard let provider = registry.provider(for: conversation.providerID) as? any ConversationInformationProviding else { return local }
        let vault = keychain
        let credentials = await Task.detached { vault.load(for: account.id) }.value
        var information = try await provider.conversationInformation(account: account, conversation: conversation, credentials: credentials)
        let names = Dictionary(local.participants.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        for index in information.participants.indices where information.participants[index].name == information.participants[index].id {
            if let name = names[information.participants[index].id] { information.participants[index].name = name }
        }
        return information
    }

    public func loadContactInformation(_ contact: ContactInformation, in conversation: Conversation) async throws -> ContactInformation {
        guard let account = account(for: conversation.accountID), !account.isDemo,
              let provider = registry.provider(for: conversation.providerID) as? any ConversationInformationProviding else { return contact }
        let vault = keychain
        let credentials = await Task.detached { vault.load(for: account.id) }.value
        return try await provider.contactInformation(account: account, contact: contact, credentials: credentials)
    }

    public func loadContactAvatar(_ contact: ContactInformation, in conversation: Conversation) async -> String? {
        guard let account = account(for: conversation.accountID), !account.isDemo,
              let provider = registry.provider(for: conversation.providerID) as? any ConversationInformationProviding else { return contact.avatarURL }
        let vault = keychain
        let credentials = await Task.detached { vault.load(for: account.id) }.value
        return await provider.contactAvatar(account: account, contact: contact, credentials: credentials)
    }

    public func retryOpeningPersonalConversation() async {
        guard let participant = openingPersonalParticipant, let source = openingPersonalSource else { return }
        await openPersonalConversation(with: participant, from: source)
    }

    public func cancelOpeningPersonalConversation() async {
        guard let source = openingPersonalSource else { return }
        await selectConversation(source.id)
    }

    private func openPersonalConversation(with message: Message, from source: Conversation) async {
        guard let store, let reader = messageReader ?? self.store else { return }
        let senderID = message.senderID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !senderID.isEmpty else { return }
        let navigation = UUID()
        participantNavigationGeneration = navigation
        let name = message.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
        let pending = Conversation(accountID: source.accountID, providerID: source.providerID,
                                   remoteID: "", title: name.isEmpty ? senderID : name)
        openingPersonalConversation = pending
        openingPersonalParticipant = message
        openingPersonalSource = source
        personalConversationOpeningError = nil
        lastSyncBanner = nil
        // Select synchronously before the first database, Keychain or network wait.
        // This record is only a UI selection, never a transport destination.
        await selectConversation(pending.id)
        let selection = conversationSelectionGeneration
        do {
            var destination = try await reader.fetchConversations(accountID: source.accountID,
                providerID: source.providerID, directParticipantID: senderID).first
            guard !Task.isCancelled, selectedConversationID == pending.id,
                  conversationSelectionGeneration == selection, participantNavigationGeneration == navigation else { return }
            if destination == nil {
                guard let account = account(for: source.accountID),
                      let provider = registry.provider(for: source.providerID) as? any DirectConversationOpening else {
                    throw ProviderError.unsupportedCapability("This provider cannot open personal chats.")
                }
                let credentialStore = keychain
                let credentials = await Task.detached(priority: .userInitiated) {
                    credentialStore.load(for: account.id)
                }.value
                guard !Task.isCancelled, selectedConversationID == pending.id,
                      conversationSelectionGeneration == selection, participantNavigationGeneration == navigation else { return }
                let opened = try await provider.openDirectConversation(account: account, participant: message, credentials: credentials)
                guard !Task.isCancelled, selectedConversationID == pending.id,
                      conversationSelectionGeneration == selection, participantNavigationGeneration == navigation else { return }
                // Another sync or click may have already saved this remote thread.
                destination = try await store.fetchConversations(accountID: source.accountID,
                    providerID: source.providerID, remoteID: opened.remoteID).first
                if destination == nil {
                    try await store.upsertConversation(opened)
                    destination = try await store.fetchConversations(accountID: source.accountID,
                        providerID: source.providerID, remoteID: opened.remoteID).first
                }
            }
            guard let destination else { throw ProviderError.protocolError("Could not open the personal chat.") }
            guard !Task.isCancelled, selectedConversationID == pending.id,
                  conversationSelectionGeneration == selection, participantNavigationGeneration == navigation else { return }
            lastSyncBanner = nil
            if !conversations.contains(where: { $0.id == destination.id }) { conversations.append(destination) }
            await selectConversation(destination.id)
        } catch {
            guard !Task.isCancelled, selectedConversationID == pending.id,
                  conversationSelectionGeneration == selection, participantNavigationGeneration == navigation else { return }
            personalConversationOpeningError = error.localizedDescription
            isLoadingMessages = false
        }
    }

    /// Resolve a quote within the selected conversation, loading local history
    /// on demand without replacing newer live messages or another chat's state.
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
                            self.lastSyncBanner = "History request timed out. Scroll up to retry."
                        }
                    case .unavailable:
                        self.historyEndNoteByConversation[id] = "Beginning of synced history."
                    }
                } catch {
                    guard self.selectedConversationID == id, self.activeOlderLoadToken == token else { return }
                    self.lastSyncBanner = "History: \(error.localizedDescription)"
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

    @ObservationIgnored private var joinedHistoryLoadID: UUID?

    private func loadOlderJoinedMessages(conversation: Conversation, members: [Conversation], store: SQLiteStore) {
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
                if let error = failures.first { self.lastSyncBanner = "History: \(error)" }
                let madeProgress = !Set(self.messages.map(\.id)).isSubset(of: Set(snapshot.map(\.id)))
                if madeProgress {
                    self.hasMoreLocalMessagesByConversation[id] = true
                    self.historyEndNoteByConversation.removeValue(forKey: id)
                } else if failures.isEmpty && !awaitingPush {
                    // One source reaching its beginning cannot end the entire Join history.
                    self.historyEndNoteByConversation[id] = "Beginning of synced history."
                }
            } catch { self.lastSyncBanner = "History: \(error.localizedDescription)" }
        }
    }

    private func loadOlderSource(_ conversation: Conversation, before cursor: Message?, store: SQLiteStore) async throws -> Bool {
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

    @discardableResult
    public func sendMessage(
        text: String,
        explicitReplyTo: Message? = nil,
        explicitSubject: String? = nil,
        targetConversation: Conversation? = nil
    ) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let conv = targetConversation ?? selectedConversation,
              let acc = account(for: conv.accountID),
              let store else { return false }

        let targetReply = explicitReplyTo ?? (targetConversation == nil ? replyTarget : nil)
        let replyPreviewText = Self.replyPreviewText(for: targetReply)
        let tempRemoteID = "local-\(UUID().uuidString)"
        let optimistic = Message(
            conversationID: conv.id,
            accountID: acc.id,
            providerID: conv.providerID,
            remoteID: tempRemoteID,
            senderID: acc.accountIdentifier,
            senderName: "You",
            senderAddress: conv.senderAddress,
            body: trimmed,
            subject: explicitSubject,
            timestamp: Date(),
            isOutgoing: true,
            deliveryStatus: acc.isDemo ? .sent : .sending,
            replyToMessageID: targetReply?.remoteID,
            replyToSenderName: targetReply?.senderName,
            replyToPreview: replyPreviewText
        )

        if targetConversation == nil || conv.id == selectedConversationID {
            replyTarget = nil
        }
        if let selected = selectedConversation,
           joinedConversations(for: selected).contains(where: { $0.id == conv.id }) {
            isSelectedChatNearBottom = true
            messages.append(optimistic)
        }
        var updatedConv = conv
        updatedConv.lastMessageAt = optimistic.timestamp
        updatedConv.lastMessagePreview = Self.formatGroupPreview(trimmed, senderName: "You", isOutgoing: true, isGroup: updatedConv.isGroup)
        stageOutgoingMessage(optimistic, conversation: updatedConv, store: store)

        guard !acc.isDemo else {
            try? await outgoingPersistenceTasks[optimistic.id]?.value
            outgoingPersistenceTasks.removeValue(forKey: optimistic.id)
            pendingOutgoingMessages.removeValue(forKey: optimistic.id)
            scheduleDebouncedReload()
            return true
        }
        return await performTextSend(optimistic, in: updatedConv, account: acc, replyTo: targetReply)
    }

    public func sendAttachments(
        fileURLs: [URL],
        caption: String = "",
        explicitReplyTo: Message? = nil,
        explicitSubject: String? = nil,
        targetConversation: Conversation? = nil
    ) async {
        guard !fileURLs.isEmpty,
              let conv = targetConversation ?? selectedConversation,
              let acc = account(for: conv.accountID)
        else {
            return
        }

        let desc = registry.descriptor(for: acc.providerID)
        let limits = desc?.attachmentLimits ?? .default
        let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "tiff", "bmp"]

        struct ValidFile {
            let url: URL
            let byteSize: Int64
        }

        var validFiles: [ValidFile] = []
        var oversizedNames: [String] = []

        for url in fileURLs {
            let didAccess = url.startAccessingSecurityScopedResource()
            defer {
                if didAccess { url.stopAccessingSecurityScopedResource() }
            }
            let ext = url.pathExtension.lowercased()
            let utType = UTType(filenameExtension: ext)
            let isImage = (utType?.conforms(to: .image) == true) || imageExtensions.contains(ext)
            let maxBytes = limits.limitBytes(isImage: isImage)
            let byteSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0

            if byteSize > maxBytes {
                oversizedNames.append(url.lastPathComponent)
            } else {
                validFiles.append(ValidFile(url: url, byteSize: byteSize))
            }
        }

        if !oversizedNames.isEmpty {
            let formattedMax = ByteCountFormatter.string(fromByteCount: limits.maxFileSizeBytes, countStyle: .file)
            let formattedImgMax = ByteCountFormatter.string(fromByteCount: limits.maxImageSizeBytes, countStyle: .file)
            lastSyncBanner = "Skipped oversized file(s) for \(desc?.displayName ?? "provider") (max img \(formattedImgMax), file \(formattedMax)): \(oversizedNames.joined(separator: ", "))"
        }

        guard !validFiles.isEmpty else { return }

        let batches = limits.partitionIntoBatches(validFiles, byteSize: { $0.byteSize })
        for (batchIndex, batch) in batches.enumerated() {
            for (itemIndex, item) in batch.enumerated() {
                let isFirstOverall = (batchIndex == 0 && itemIndex == 0)
                await sendAttachment(
                    fileURL: item.url,
                    caption: isFirstOverall ? caption : "",
                    explicitReplyTo: isFirstOverall ? explicitReplyTo : nil,
                    explicitSubject: isFirstOverall ? explicitSubject : nil,
                    targetConversation: targetConversation
                )
            }
            if batches.count > 1 && batchIndex < batches.count - 1 {
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    @discardableResult
    public func sendAttachment(
        fileURL: URL,
        caption: String = "",
        explicitReplyTo: Message? = nil,
        explicitSubject: String? = nil,
        targetConversation: Conversation? = nil
    ) async -> Bool {
        guard let conv = targetConversation ?? selectedConversation,
              let acc = account(for: conv.accountID),
              let store else { return false }

        let didAccess = fileURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess { fileURL.stopAccessingSecurityScopedResource() }
        }

        let filename = fileURL.lastPathComponent.isEmpty ? "Attachment" : fileURL.lastPathComponent
        let ext = fileURL.pathExtension
        let mimeType = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        let trimmedCaption = caption.trimmingCharacters(in: .whitespacesAndNewlines)

        let stagedURL: URL
        do {
            let supportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            let outgoingDir = supportDir
                .appendingPathComponent("MultumChat", isDirectory: true)
                .appendingPathComponent("outgoing_media", isDirectory: true)
            try FileManager.default.createDirectory(at: outgoingDir, withIntermediateDirectories: true)
            let destURL = outgoingDir.appendingPathComponent("\(UUID().uuidString)-\(filename)")
            try FileManager.default.copyItem(at: fileURL, to: destURL)
            stagedURL = destURL
        } catch {
            lastSyncBanner = "\(providerDisplayName(for: conv.providerID)): Attachment error: \(error.localizedDescription)"
            return false
        }

        let byteSize = (try? stagedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
        let localAttachment = MessageAttachment(
            filename: filename,
            mimeType: mimeType,
            byteSize: byteSize,
            localPath: stagedURL.path
        )

        let targetReply = explicitReplyTo ?? (targetConversation == nil ? replyTarget : nil)
        let replyPreviewText = Self.replyPreviewText(for: targetReply)
        let optimistic = Message(
            conversationID: conv.id,
            accountID: acc.id,
            providerID: conv.providerID,
            remoteID: "local-\(UUID().uuidString)",
            senderID: acc.accountIdentifier,
            senderName: "You",
            senderAddress: conv.senderAddress,
            body: trimmedCaption,
            subject: explicitSubject,
            timestamp: Date(),
            isOutgoing: true,
            deliveryStatus: acc.isDemo ? .sent : .sending,
            replyToMessageID: targetReply?.remoteID,
            replyToSenderName: targetReply?.senderName,
            replyToPreview: replyPreviewText,
            attachments: [localAttachment]
        )

        if targetConversation == nil || conv.id == selectedConversationID {
            replyTarget = nil
        }
        if let selected = selectedConversation,
           joinedConversations(for: selected).contains(where: { $0.id == conv.id }) {
            isSelectedChatNearBottom = true
            messages.append(optimistic)
        }
        var updatedConv = conv
        updatedConv.lastMessageAt = optimistic.timestamp
        let rawAttachPreview = trimmedCaption.isEmpty ? "📎 \(filename)" : trimmedCaption
        updatedConv.lastMessagePreview = Self.formatGroupPreview(rawAttachPreview, senderName: "You", isOutgoing: true, isGroup: updatedConv.isGroup)
        stageOutgoingMessage(optimistic, conversation: updatedConv, store: store)

        guard !acc.isDemo else {
            try? await outgoingPersistenceTasks[optimistic.id]?.value
            outgoingPersistenceTasks.removeValue(forKey: optimistic.id)
            pendingOutgoingMessages.removeValue(forKey: optimistic.id)
            scheduleDebouncedReload()
            return true
        }
        return await performAttachmentSend(
            optimistic,
            attachment: localAttachment,
            fileURL: stagedURL,
            in: updatedConv,
            account: acc,
            replyTo: targetReply
        )
    }

    /// Ensures a recipient conversation exists in memory and SQLite (e.g. a newly entered email address).
    public func ensureForwardRecipientConversation(_ conversation: Conversation) async -> Conversation {
        if let existing = conversations.first(where: {
            $0.accountID == conversation.accountID && $0.remoteID == conversation.remoteID
        }) {
            return existing
        }
        if let store {
            try? await store.upsertConversation(conversation)
        }
        conversations.append(conversation)
        return conversation
    }

    @discardableResult
    public func forward(
        messageIDs: [UUID],
        attachmentRefs: [ForwardAttachmentRef],
        to recipients: [Conversation],
        prefetchedMessages: [Message] = []
    ) async -> Set<UUID> {
        guard !recipients.isEmpty else { return [] }
        var deliveredRecipientIDs: Set<UUID> = []

        var messageByID: [UUID: Message] = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
        for msg in prefetchedMessages where messageByID[msg.id] == nil {
            messageByID[msg.id] = msg
        }
        let neededIDs = Set(messageIDs).union(attachmentRefs.map(\.messageID))
        let missingIDs = neededIDs.filter { messageByID[$0] == nil }
        if !missingIDs.isEmpty, let selID = selectedConversationID, let dbMsgs = try? await store?.fetchMessages(conversationID: selID) {
            for msg in dbMsgs where messageByID[msg.id] == nil {
                messageByID[msg.id] = msg
            }
        }

        let orderedMessages = Array(Set(messageIDs))
            .compactMap { messageByID[$0] }
            .sorted { $0.timestamp < $1.timestamp }

        let selectedMessageIDSet = Set(orderedMessages.map(\.id))
        let standaloneRefs = attachmentRefs.filter { !selectedMessageIDSet.contains($0.messageID) }
        var resolvedURLCache: [UUID: URL] = [:]

        // Try native server-side forward first for recipients on the same account (no file re-upload).
        var nativeHandledRecipients: Set<UUID> = []
        if !orderedMessages.isEmpty {
            let sourceAccountID = orderedMessages[0].accountID
            if orderedMessages.allSatisfy({ $0.accountID == sourceAccountID }),
               let sourceConv = conversations.first(where: { $0.id == orderedMessages[0].conversationID }),
               let account = accounts.first(where: { $0.id == sourceAccountID }),
               let provider = registry.provider(for: account.providerID) {
                let creds = keychain.load(for: account.id) ?? AccountCredentials()
                for recipient in recipients where recipient.accountID == sourceAccountID {
                    if (try? await provider.forwardMessages(
                        account: account,
                        from: sourceConv,
                        to: recipient,
                        messages: orderedMessages,
                        credentials: creds
                    )) == true {
                        nativeHandledRecipients.insert(recipient.id)
                        deliveredRecipientIDs.insert(recipient.id)
                    }
                }
            }
        }
        let fallbackRecipients = recipients.filter { !nativeHandledRecipients.contains($0.id) }

        for msg in orderedMessages {
            if fallbackRecipients.isEmpty { break }
            let rawBody = Self.forwardableBodyText(for: msg)
            let sourceTitle = conversations.first(where: { $0.id == msg.conversationID })?.title
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cleanBody: String
            if !sourceTitle.isEmpty {
                cleanBody = rawBody.isEmpty ? sourceTitle : "\(sourceTitle):\n\(rawBody)"
            } else {
                cleanBody = rawBody
            }
            if msg.attachments.isEmpty {
                var inlineURLs: [URL] = []
                if msg.providerID == .email && fallbackRecipients.contains(where: { $0.providerID != .email }) {
                    let emailBody = (msg.translatedBody?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                        ? msg.translatedBody! : msg.body
                    inlineURLs = await Self.downloadEmailInlineImages(from: emailBody)
                }
                if inlineURLs.isEmpty {
                    guard !cleanBody.isEmpty else { continue }
                    for recipient in fallbackRecipients {
                        if await sendMessage(text: cleanBody, targetConversation: recipient) {
                            deliveredRecipientIDs.insert(recipient.id)
                        }
                    }
                } else {
                    for recipient in fallbackRecipients {
                        var allSent = true
                        for (idx, fileURL) in inlineURLs.enumerated() {
                            let ok = await sendAttachment(
                                fileURL: fileURL,
                                caption: idx == 0 ? cleanBody : "",
                                targetConversation: recipient
                            )
                            if !ok { allSent = false }
                        }
                        if allSent { deliveredRecipientIDs.insert(recipient.id) }
                    }
                }
            } else {
                var resolvedURLs: [URL] = []
                for att in msg.attachments {
                    if let cached = resolvedURLCache[att.id] {
                        resolvedURLs.append(cached)
                    } else if let url = await resolveLocalFileURL(for: att, in: msg) {
                        resolvedURLCache[att.id] = url
                        resolvedURLs.append(url)
                    }
                }
                if msg.providerID == .email && fallbackRecipients.contains(where: { $0.providerID != .email }) {
                    let emailBody = (msg.translatedBody?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                        ? msg.translatedBody! : msg.body
                    let inlineURLs = await Self.downloadEmailInlineImages(from: emailBody)
                    resolvedURLs.append(contentsOf: inlineURLs)
                }
                if resolvedURLs.isEmpty {
                    if !cleanBody.isEmpty {
                        for recipient in fallbackRecipients {
                            if await sendMessage(text: cleanBody, targetConversation: recipient) {
                                deliveredRecipientIDs.insert(recipient.id)
                            }
                        }
                    }
                } else {
                    for recipient in fallbackRecipients {
                        var allSent = true
                        for (idx, fileURL) in resolvedURLs.enumerated() {
                            let ok = await sendAttachment(
                                fileURL: fileURL,
                                caption: idx == 0 ? cleanBody : "",
                                targetConversation: recipient
                            )
                            if !ok { allSent = false }
                        }
                        if allSent { deliveredRecipientIDs.insert(recipient.id) }
                    }
                }
            }
        }

        // Attachment drags still represent the source message's media and caption.
        // Include the caption once when several attachments from that message are selected.
        var captionedMessageIDs = selectedMessageIDSet
        for ref in standaloneRefs {
            guard let parentMsg = messageByID[ref.messageID],
                  let att = parentMsg.attachments.first(where: { $0.id == ref.attachmentID }) else {
                continue
            }
            let fileURL: URL?
            if let cached = resolvedURLCache[att.id] {
                fileURL = cached
            } else if let resolved = await resolveLocalFileURL(for: att, in: parentMsg) {
                resolvedURLCache[att.id] = resolved
                fileURL = resolved
            } else {
                fileURL = nil
            }
            guard let fileURL else { continue }
            let caption = captionedMessageIDs.insert(parentMsg.id).inserted
                ? Self.forwardableBodyText(for: parentMsg) : ""
            for recipient in recipients {
                if await sendAttachment(fileURL: fileURL, caption: caption, targetConversation: recipient) {
                    deliveredRecipientIDs.insert(recipient.id)
                }
            }
        }
        return deliveredRecipientIDs
    }

    public func stageForwardDraft(
        messageIDs: [UUID],
        attachmentRefs: [ForwardAttachmentRef],
        into targetConversation: Conversation,
        sendImmediately: Bool = false
    ) async {
        var messageByID: [UUID: Message] = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
        let neededIDs = Set(messageIDs).union(attachmentRefs.map(\.messageID))
        let missingIDs = neededIDs.filter { messageByID[$0] == nil }
        if !missingIDs.isEmpty, let selID = selectedConversationID, let dbMsgs = try? await store?.fetchMessages(conversationID: selID) {
            for msg in dbMsgs where messageByID[msg.id] == nil {
                messageByID[msg.id] = msg
            }
        }

        let orderedMessages = Array(Set(messageIDs))
            .compactMap { messageByID[$0] }
            .sorted { $0.timestamp < $1.timestamp }

        let selectedMessageIDSet = Set(orderedMessages.map(\.id))
        let standaloneRefs = attachmentRefs.filter { !selectedMessageIDSet.contains($0.messageID) }

        var textParts: [String] = []
        var resolvedURLs: [URL] = []

        for msg in orderedMessages {
            let rawBody = Self.forwardableBodyText(for: msg)
            let formattedBody: String
            if msg.isOutgoing {
                formattedBody = rawBody
            } else if msg.providerID == .email && targetConversation.providerID == .email {
                let fromName = msg.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
                let fromAddr = msg.senderAddress?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let fromLine: String
                if !fromName.isEmpty && !fromAddr.isEmpty && fromName.lowercased() != fromAddr.lowercased() {
                    fromLine = "\(fromName) <\(fromAddr)>"
                } else {
                    fromLine = fromName.isEmpty ? fromAddr : fromName
                }
                var header = "---------- Forwarded message ----------"
                if !fromLine.isEmpty { header += "\nFrom: \(fromLine)" }
                if let subj = msg.subject?.trimmingCharacters(in: .whitespacesAndNewlines), !subj.isEmpty {
                    header += "\nSubject: \(subj)"
                }
                formattedBody = rawBody.isEmpty ? header : "\(header)\n\n\(rawBody)"
            } else {
                let sourceTitle = (conversations.first(where: { $0.id == msg.conversationID })?.title ?? msg.senderName)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !sourceTitle.isEmpty {
                    formattedBody = rawBody.isEmpty ? sourceTitle : "\(sourceTitle):\n\(rawBody)"
                } else {
                    formattedBody = rawBody
                }
            }
            if !formattedBody.isEmpty {
                textParts.append(formattedBody)
            }
            for att in msg.attachments {
                if let url = await resolveLocalFileURL(for: att, in: msg) {
                    resolvedURLs.append(url)
                }
            }
            if msg.providerID == .email && targetConversation.providerID != .email {
                let emailBody = (msg.translatedBody?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                    ? msg.translatedBody! : msg.body
                let inlineURLs = await Self.downloadEmailInlineImages(from: emailBody)
                resolvedURLs.append(contentsOf: inlineURLs)
            }
        }

        var captionedMessageIDs = selectedMessageIDSet
        for ref in standaloneRefs {
            guard let parentMsg = messageByID[ref.messageID],
                  let att = parentMsg.attachments.first(where: { $0.id == ref.attachmentID }),
                  let url = await resolveLocalFileURL(for: att, in: parentMsg) else {
                continue
            }
            resolvedURLs.append(url)
            if captionedMessageIDs.insert(parentMsg.id).inserted {
                let caption = Self.forwardableBodyText(for: parentMsg)
                if !caption.isEmpty { textParts.append(caption) }
            }
        }

        let combinedText = textParts.joined(separator: "\n\n")
        guard !combinedText.isEmpty || !resolvedURLs.isEmpty else { return }

        if sendImmediately {
            if !resolvedURLs.isEmpty {
                await sendAttachments(
                    fileURLs: resolvedURLs,
                    caption: combinedText,
                    explicitReplyTo: nil,
                    explicitSubject: nil,
                    targetConversation: targetConversation
                )
            } else {
                await sendMessage(
                    text: combinedText,
                    explicitReplyTo: nil,
                    explicitSubject: nil,
                    targetConversation: targetConversation
                )
            }
            return
        }

        pendingStagedDraft = StagedForwardDraft(
            conversationID: targetConversation.id,
            text: combinedText,
            fileURLs: resolvedURLs
        )
        await selectConversation(targetConversation.id)
    }

    private func resolveLocalFileURL(for attachment: MessageAttachment, in message: Message) async -> URL? {
        if let path = attachment.localPath,
           !path.isEmpty,
           FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        if let downloaded = await downloadAttachment(message: message, attachment: attachment),
           FileManager.default.fileExists(atPath: downloaded) {
            return URL(fileURLWithPath: downloaded)
        }
        return nil
    }

    private static func forwardableBodyText(for message: Message) -> String {
        let effectiveBody = (message.translatedBody?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? message.translatedBody!
            : message.body
        let effectiveSubject: String? = {
            if let lang = message.translatedLanguage,
               let translatedSubj = UserDefaults.standard.string(forKey: "multum.translation.subject.\(message.id.uuidString).\(lang)"),
               !translatedSubj.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return translatedSubj.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return message.subject?.trimmingCharacters(in: .whitespacesAndNewlines)
        }()
        let trimmed = effectiveBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if message.providerID == .email,
               let subject = effectiveSubject,
               !subject.isEmpty {
                return subject
            }
            return ""
        }
        if message.providerID == .email {
            let cleaned = ChatRowPreviewContent.stripHTMLPreview(trimmed)
            if let subject = effectiveSubject,
               !subject.isEmpty {
                return cleaned.isEmpty ? subject : "\(subject)\n\n\(cleaned)"
            }
            return cleaned
        }
        if !message.attachments.isEmpty {
            let lower = trimmed.lowercased()
            let placeholders: Set<String> = [
                "[voice message]", "[audio]", "voice message", "audio message",
                "🎤 voice message", "🎵 audio", "voice_message.ogg", "voice message.ogg",
                "[sticker]", "sticker", "animatedsticker.tgs", "📎 animatedsticker.tgs"
            ]
            if placeholders.contains(lower) {
                return ""
            }
        }
        return trimmed
    }

    /// Extracts unique, non-tracking remote image URLs from an HTML email body.
    static func extractRemoteImageURLs(from html: String) -> [URL] {
        guard html.lowercased().contains("<img"),
              let imgRegex = try? NSRegularExpression(pattern: "<img\\b[^>]*>", options: [.caseInsensitive]),
              let srcRegex = try? NSRegularExpression(pattern: "\\bsrc\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))", options: [.caseInsensitive]),
              let dimRegex = try? NSRegularExpression(pattern: "\\b(width|height)\\s*=\\s*[\"']?(\\d+)[\"']?", options: [.caseInsensitive]) else {
            return []
        }

        let nsHTML = html as NSString
        let matches = imgRegex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length))
        var seen = Set<String>()
        var result: [URL] = []

        for match in matches {
            let tag = nsHTML.substring(with: match.range)
            let nsTag = tag as NSString

            // Skip explicit 1x1 / 2x2 tracking pixels.
            let dimMatches = dimRegex.matches(in: tag, range: NSRange(location: 0, length: nsTag.length))
            var isTinyPixel = false
            for dm in dimMatches where dm.numberOfRanges >= 3 {
                if let value = Int(nsTag.substring(with: dm.range(at: 2))), value <= 2 {
                    isTinyPixel = true
                    break
                }
            }
            if isTinyPixel { continue }

            guard let srcMatch = srcRegex.firstMatch(in: tag, range: NSRange(location: 0, length: nsTag.length)) else {
                continue
            }
            var rawURL: String?
            for group in 1..<srcMatch.numberOfRanges {
                let r = srcMatch.range(at: group)
                if r.location != NSNotFound {
                    rawURL = nsTag.substring(with: r)
                    break
                }
            }
            guard var urlString = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines), !urlString.isEmpty else {
                continue
            }
            urlString = urlString.replacingOccurrences(of: "&amp;", with: "&")
            let lower = urlString.lowercased()
            guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { continue }
            if lower.contains("pixel") || lower.contains("spacer") || lower.contains("1x1")
                || lower.contains("/open?") || lower.contains("/open.gif") || lower.contains("track.") {
                continue
            }
            guard let url = URL(string: urlString), seen.insert(urlString).inserted else { continue }
            result.append(url)
        }
        return result
    }

    /// Downloads remote images referenced in an HTML email body to temporary local files.
    static func downloadEmailInlineImages(from html: String, maxCount: Int = 8) async -> [URL] {
        let candidates = extractRemoteImageURLs(from: html)
        guard !candidates.isEmpty else { return [] }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("multum-email-images", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        var downloaded: [URL] = []
        for url in candidates {
            if downloaded.count >= maxCount { break }
            do {
                let (data, response) = try await session.data(from: url)
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode),
                      data.count >= 1024 else {
                    continue
                }
                let mime = (http.mimeType ?? "").lowercased()
                let ext: String
                switch mime {
                case "image/jpeg", "image/jpg": ext = "jpg"
                case "image/png": ext = "png"
                case "image/gif": ext = "gif"
                case "image/webp": ext = "webp"
                default:
                    let pathExt = url.pathExtension.lowercased()
                    if ["jpg", "jpeg", "png", "gif", "webp"].contains(pathExt) {
                        ext = pathExt == "jpeg" ? "jpg" : pathExt
                    } else if mime.hasPrefix("image/") {
                        ext = "jpg"
                    } else {
                        continue
                    }
                }
                let fileURL = tempDir.appendingPathComponent("\(UUID().uuidString).\(ext)")
                try data.write(to: fileURL, options: .atomic)
                downloaded.append(fileURL)
            } catch {
                continue
            }
        }
        return downloaded
    }

    public func retryMessage(_ message: Message) async {
        guard message.isOutgoing,
              let store,
              let conv = conversations.first(where: { $0.id == message.conversationID }),
              let acc = account(for: message.accountID) else { return }

        let retrying = message.updatingDeliveryStatus(.sending)
        if let idx = messages.firstIndex(where: { $0.id == retrying.id }) {
            messages[idx] = retrying
        }
        try? await store.upsertMessages([retrying])
        await reloadAll()

        guard !acc.isDemo else {
            await finalizeOutgoingMessage(retrying.updatingDeliveryStatus(.sent), oldRemoteID: retrying.remoteID, in: conv)
            return
        }

        let replyTo = retrying.replyToMessageID.flatMap { rid in
            messages.first(where: { $0.remoteID == rid })
        }
        if let att = retrying.attachments.first {
            guard let localPath = att.localPath,
                  !localPath.isEmpty,
                  FileManager.default.fileExists(atPath: localPath) else {
                await markOutgoingFailed(retrying, errorText: "Attachment file is no longer available on disk.")
                return
            }
            await performAttachmentSend(
                retrying,
                attachment: att,
                fileURL: URL(fileURLWithPath: localPath),
                in: conv,
                account: acc,
                replyTo: replyTo
            )
        } else {
            await performTextSend(retrying, in: conv, account: acc, replyTo: replyTo)
        }
    }

    @discardableResult
    private func performTextSend(
        _ message: Message,
        in conv: Conversation,
        account acc: Account,
        replyTo: Message?
    ) async -> Bool {
        guard let desc = registry.descriptor(for: acc.providerID) else {
            await markOutgoingFailed(message, errorText: "Provider unavailable.")
            return false
        }
        do {
            if desc.authStrategy == .qrOrPhone {
                let started = ContinuousClock.now
                let nativeRemoteID = try await nativeProtocols.sendMessage(
                    account: acc,
                    conversation: conv,
                    body: message.body,
                    replyTo: replyTo
                )
                outgoingLogger.notice("\(acc.providerID.rawValue, privacy: .public) server acknowledgement \(started.duration(to: .now).description, privacy: .public)")
                let confirmedRemote = (nativeRemoteID?.isEmpty == false) ? nativeRemoteID! : message.remoteID
                let confirmed = Self.replacingRemoteID(message, remoteID: confirmedRemote, status: .sent)
                await finalizeOutgoingMessage(confirmed, oldRemoteID: message.remoteID, in: conv)
                return true
            } else if shouldUseWebBridge(for: acc, descriptor: desc) {
                let ok = await withCheckedContinuation { continuation in
                    webBridge.sendMessage(account: acc, conversation: conv, body: message.body, descriptor: desc) { success in
                        continuation.resume(returning: success)
                    }
                }
                if ok {
                    await finalizeOutgoingMessage(message.updatingDeliveryStatus(.sent), oldRemoteID: message.remoteID, in: conv)
                    return true
                } else {
                    await markOutgoingFailed(message, errorText: "Send failed for \(desc.displayName).")
                    return false
                }
            } else if let provider = registry.provider(for: acc.providerID) {
                let credentials = keychain.load(for: acc.id)
                let draft = try await provider.sendMessage(
                    account: acc,
                    conversation: conv,
                    body: message.body,
                    replyTo: replyTo,
                    subject: message.subject,
                    credentials: credentials
                )
                let confirmed = Self.replacingRemoteID(message, remoteID: draft.remoteID, status: .sent, emailMessageID: draft.emailMessageID)
                await finalizeOutgoingMessage(confirmed, oldRemoteID: message.remoteID, in: conv)
                return true
            } else {
                await finalizeOutgoingMessage(message.updatingDeliveryStatus(.sent), oldRemoteID: message.remoteID, in: conv)
                return true
            }
        } catch {
            await markOutgoingFailed(message, errorText: "Send failed: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    private func performAttachmentSend(
        _ message: Message,
        attachment: MessageAttachment,
        fileURL: URL,
        in conv: Conversation,
        account acc: Account,
        replyTo: Message?
    ) async -> Bool {
        guard let desc = registry.descriptor(for: acc.providerID) else {
            await markOutgoingFailed(message, errorText: "Provider unavailable.")
            return false
        }
        do {
            if desc.authStrategy == .qrOrPhone {
                let nativeRemoteID = try await nativeProtocols.sendAttachment(
                    account: acc,
                    conversation: conv,
                    fileURL: fileURL,
                    filename: attachment.filename,
                    mimeType: attachment.mimeType,
                    caption: message.body,
                    replyTo: replyTo
                )
                let confirmedRemote = (nativeRemoteID?.isEmpty == false) ? nativeRemoteID! : message.remoteID
                let confirmed = Self.replacingRemoteID(message, remoteID: confirmedRemote, status: .sent)
                await finalizeOutgoingMessage(confirmed, oldRemoteID: message.remoteID, in: conv)
                return true
            } else if shouldUseWebBridge(for: acc, descriptor: desc) {
                let ok = await withCheckedContinuation { continuation in
                    webBridge.sendAttachment(
                        account: acc,
                        conversation: conv,
                        descriptor: desc,
                        fileURL: fileURL,
                        caption: message.body
                    ) { success in
                        continuation.resume(returning: success)
                    }
                }
                if ok {
                    await finalizeOutgoingMessage(message.updatingDeliveryStatus(.sent), oldRemoteID: message.remoteID, in: conv)
                    return true
                } else {
                    await markOutgoingFailed(message, errorText: "Attachment send failed for \(desc.displayName).")
                    return false
                }
            } else if let provider = registry.provider(for: acc.providerID) {
                let credentials = keychain.load(for: acc.id)
                let draft = try await provider.sendAttachment(
                    account: acc,
                    conversation: conv,
                    fileURL: fileURL,
                    caption: message.body,
                    replyTo: replyTo,
                    subject: message.subject,
                    credentials: credentials
                )
                let mergedAtts = draft.attachments.isEmpty ? message.attachments : draft.attachments
                let confirmed = Self.replacingRemoteID(
                    message.updatingAttachments(mergedAtts),
                    remoteID: draft.remoteID,
                    status: .sent,
                    emailMessageID: draft.emailMessageID
                )
                await finalizeOutgoingMessage(confirmed, oldRemoteID: message.remoteID, in: conv)
                return true
            } else {
                await finalizeOutgoingMessage(message.updatingDeliveryStatus(.sent), oldRemoteID: message.remoteID, in: conv)
                return true
            }
        } catch {
            await markOutgoingFailed(message, errorText: "Attachment failed: \(error.localizedDescription)")
            return false
        }
    }

    private func stageOutgoingMessage(_ message: Message, conversation: Conversation, store: SQLiteStore) {
        pendingOutgoingMessages[message.id] = message
        pendingOutgoingPreviews[conversation.id] = conversation
        rebuildSidebarConversations()
        let started = ContinuousClock.now
        outgoingPersistenceTasks[message.id] = Task { @MainActor [weak self] in
            try await store.upsertMessages([message])
            try await store.upsertConversation(conversation)
            outgoingLogger.notice("\(message.providerID.rawValue, privacy: .public) initial persistence \(started.duration(to: .now).description, privacy: .public)")
            if let self {
                self.persistedOutgoingPreviewDates[conversation.id] = max(self.persistedOutgoingPreviewDates[conversation.id] ?? .distantPast, conversation.lastMessageAt)
                self.scheduleDebouncedReload()
            }
        }
    }

    @ObservationIgnored private var postSendSyncTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var postSendSyncOperations: [UUID: UUID] = [:]

    private func schedulePostSendSync(conversation: Conversation) {
        guard let account = account(for: conversation.accountID), !account.isDemo,
              let descriptor = registry.descriptor(for: account.providerID),
              let selected = selectedConversation,
              joinedConversations(for: selected).contains(where: { $0.id == conversation.id }) else { return }
        if descriptor.authStrategy == .qrOrPhone {
            nativeProtocols.syncMessages(account: account, conversation: conversation)
            return
        }
        guard !shouldUseWebBridge(for: account, descriptor: descriptor),
              let provider = registry.provider(for: account.providerID), let store else { return }
        let credentials = keychain.load(for: account.id)
        let operation = UUID()
        postSendSyncTasks[conversation.id]?.cancel()
        postSendSyncOperations[conversation.id] = operation
        postSendSyncTasks[conversation.id] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.postSendSyncOperations[conversation.id] == operation {
                    self.postSendSyncOperations.removeValue(forKey: conversation.id)
                    self.postSendSyncTasks.removeValue(forKey: conversation.id)
                }
            }
            do {
                let fetched = try await provider.syncMessages(account: account, conversation: conversation, credentials: credentials)
                try Task.checkCancellation()
                // A bounded history page supplements local history; it never replaces it.
                try await store.upsertMessages(fetched)
                self.scheduleAutoForwardIfNeeded(for: fetched)
                guard !Task.isCancelled, let visible = self.selectedConversation,
                      self.joinedConversations(for: visible).contains(where: { $0.id == conversation.id }) else { return }
                await self.refreshSelectedMessages(conversationID: visible.id)
                await self.markVisibleConversationRead()
            } catch is CancellationError {
                // A later successful send requested a newer snapshot.
            } catch {
                guard !Task.isCancelled else { return }
                // Sending was already acknowledged. A refresh error must not
                // revert its delivery status or cause an automatic resend.
                self.lastSyncBanner = "\(descriptor.displayName) messages error: \(error.localizedDescription)"
            }
        }
    }

    private func finalizeOutgoingMessage(_ updated: Message, oldRemoteID: String, in conv: Conversation) async {
        guard let store else { return }
        // The server acknowledgement is already authoritative, even if the
        // SQLite writer is busy saving a background history batch.
        pendingOutgoingMessages[updated.id] = updated
        if let index = storedMessages.firstIndex(where: { $0.id == updated.id }) { storedMessages[index] = updated }
        let started = ContinuousClock.now
        do {
            try await outgoingPersistenceTasks[updated.id]?.value
            try await store.confirmOutgoingMessage(updated, oldRemoteID: oldRemoteID)
            outgoingPersistenceTasks.removeValue(forKey: updated.id)
            if let index = storedMessages.firstIndex(where: { $0.id == updated.id }) { storedMessages[index] = updated }
            else if let selected = selectedConversation, joinedConversations(for: selected).contains(where: { $0.id == conv.id }) { storedMessages.append(updated) }
            pendingOutgoingMessages.removeValue(forKey: updated.id)
            outgoingLogger.notice("\(updated.providerID.rawValue, privacy: .public) confirmation persistence \(started.duration(to: .now).description, privacy: .public)")
        } catch {
            lastSyncBanner = "Could not save sent message: \(error.localizedDescription)"
            return
        }
        if let index = messages.firstIndex(where: { $0.id == updated.id }) { messages[index] = updated }
        schedulePostSendSync(conversation: conv)
        if let account = account(for: conv.accountID),
           let canonicalizer = registry.provider(for: conv.providerID) as? any DirectConversationCanonicalizing,
           let canonicalID = try? await canonicalizer.canonicalDirectConversationRemoteID(
                account: account, conversation: conv, credentials: keychain.load(for: account.id)
           ), canonicalID != conv.remoteID,
           let destinationID = try? await store.mergeConversationAliases(
                accountID: account.id, canonicalRemoteID: canonicalID, aliases: [conv.remoteID]
           ), selectedConversationID == conv.id, destinationID != conv.id {
            await reloadAll()
            await selectConversation(destinationID)
        }
        if selectedConversationID == conv.id {
            await refreshSelectedMessages(conversationID: conv.id)
        }
        await reloadAll()
    }

    private func markOutgoingFailed(_ message: Message, errorText: String) async {
        guard let store else { return }
        let failed = message.updatingDeliveryStatus(.failed)
        pendingOutgoingMessages[failed.id] = failed
        try? await outgoingPersistenceTasks[message.id]?.value
        outgoingPersistenceTasks.removeValue(forKey: message.id)
        if let idx = self.messages.firstIndex(where: { $0.id == failed.id }) {
            self.messages[idx] = failed
        }
        try? await store.upsertMessages([failed])
        pendingOutgoingMessages.removeValue(forKey: failed.id)
        self.lastSyncBanner = errorText
        await reloadAll()
    }

    private static func replyPreviewText(for reply: Message?) -> String? {
        guard let reply else { return nil }
        let trimmedBody = reply.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBody.isEmpty { return trimmedBody }
        if let firstAtt = reply.attachments.first { return "📎 \(firstAtt.filename)" }
        return nil
    }

    private static func replacingRemoteID(
        _ message: Message,
        remoteID: String,
        status: MessageDeliveryStatus,
        emailMessageID: String? = nil
    ) -> Message {
        Message(
            id: message.id,
            conversationID: message.conversationID,
            accountID: message.accountID,
            providerID: message.providerID,
            remoteID: remoteID,
            senderID: message.senderID,
            senderName: message.senderName,
            senderAddress: message.senderAddress,
            body: message.body,
            subject: message.subject,
            timestamp: message.timestamp,
            isOutgoing: message.isOutgoing,
            deliveryStatus: status,
            replyToMessageID: message.replyToMessageID,
            replyToSenderName: message.replyToSenderName,
            replyToPreview: message.replyToPreview,
            emailMessageID: emailMessageID ?? message.emailMessageID,
            inReplyToHeader: message.inReplyToHeader,
            referencesHeader: message.referencesHeader,
            threadID: message.threadID,
            attachments: message.attachments,
            reactions: message.reactions,
            mentions: message.mentions
        )
    }

    public func addAccount(
        id: UUID = UUID(),
        providerID: ProviderID,
        displayName: String,
        identifier: String,
        notificationsEnabled: Bool,
        config: [String: String],
        secrets: [String: String],
        cookies: [String: String] = [:]
    ) async {
        guard let store else { return }
        let account = Account(
            id: id,
            providerID: providerID,
            displayName: displayName,
            accountIdentifier: identifier,
            notificationsEnabled: notificationsEnabled,
            status: .connected,
            isDemo: false,
            config: config
        )
        let creds = AccountCredentials(secrets: secrets, cookies: cookies)
        let keychainStore = self.keychain
        do {
            try await Task.detached(priority: .userInitiated) {
                try keychainStore.save(creds, for: account.id)
            }.value

            try await store.upsertAccount(account)
            await reloadAll()
            await flushBufferedNativeEvents(for: account.id, store: store)

            if let desc = registry.descriptor(for: providerID), desc.authStrategy == .qrOrPhone {
                nativeProtocols.connect(account: account)
            } else if let desc = registry.descriptor(for: providerID), shouldUseWebBridge(for: account, descriptor: desc) {
                syncWebAccount(account, descriptor: desc)
            } else if let desc = registry.descriptor(for: providerID), let provider = registry.provider(for: providerID) {
                syncProviderAccount(account, provider: provider, descriptor: desc, credentials: creds)
            }
        } catch {
            lastSyncBanner = "Add account error: \(error.localizedDescription)"
        }
    }

    // Account management methods moved to AppState+Accounts.swift

    public func refreshAccount(id: UUID) async {
        guard let store, let account = account(for: id), !account.isDemo,
              !refreshingAccountIDs.contains(id),
              callCoordinator.activeSession?.accountID != id,
              let descriptor = registry.descriptor(for: account.providerID),
              let provider = registry.provider(for: account.providerID) else { return }
        refreshingAccountIDs.insert(id)
        beginAccountSync(accountID: id, providerID: account.providerID, detail: "Refreshing local chat history…")
        defer {
            refreshingAccountIDs.remove(id)
            endAccountSync(accountID: id)
            if selectedConversation?.accountID == id { isLoadingMessages = false }
            if self.account(for: id) != nil { startLiveReceiverIfNeeded(account: account) }
        }
        let refreshingConversationIDs = Set(conversations.filter { $0.accountID == id }.map(\.id))
        queuedConversationRefreshes = queuedConversationRefreshes.filter { !refreshingConversationIDs.contains($0.key) }
        conversationRefreshAgain = conversationRefreshAgain.filter { !refreshingConversationIDs.contains($0.key) }
        let pendingRefreshes = conversationRefreshTasks.filter { refreshingConversationIDs.contains($0.key) }.map(\.value)
        for task in pendingRefreshes { task.cancel() }
        for task in pendingRefreshes { await task.value }
        // A live receiver must finish before local history can be cleared;
        // otherwise an in-flight snapshot can restore the history being reset.
        if let receiver = liveReceiverTasks.removeValue(forKey: id) {
            receiver.cancel()
            await receiver.value
        }
        await syncCoordinator?.setAccountRefreshInProgress(accountID: id, active: true)
        do {
            if let preparing = provider as? any AccountHistoryRefreshPreparing {
                await preparing.prepareForHistoryRefresh(account: account)
            }
            let native = descriptor.authStrategy == .qrOrPhone
            let web = shouldUseWebBridge(for: account, descriptor: descriptor)
            if native, nativeProtocols.isConnectedByAccount[id] != true {
                throw ProviderError.networkFailure("Connect the account before refreshing history.")
            }
            let credentials = keychain.load(for: id)
            // Check access before removing local data. Native transports reuse their live session.
            let fetchedConversations: [Conversation]
            if native {
                fetchedConversations = []
            } else if web {
                let result: WebSyncResult = await withCheckedContinuation { continuation in
                    webBridge.syncConversations(account: account, descriptor: descriptor, cookies: credentials.cookies) {
                        continuation.resume(returning: $0)
                    }
                }
                if let note = result.statusNote { throw ProviderError.networkFailure(note) }
                fetchedConversations = result.conversations
            } else {
                fetchedConversations = try await provider.syncConversations(account: account, credentials: credentials)
            }
            let previous = try await store.fetchConversations(accountID: id)
            var anchors: [UUID: Message] = [:]
            if native {
                for conversation in previous {
                    if let latest = try await store.fetchMessages(conversationID: conversation.id, limit: 1).last {
                        anchors[conversation.id] = latest
                    }
                }
            }
            await pendingNativePersistence?.value
            try await store.clearAccountHistory(accountID: id)
            let accountConvIDs = Set(conversations.filter { $0.accountID == id }.map(\.id))
            for convID in accountConvIDs {
                recentMessagesCache.removeValue(forKey: convID)
                smartRepliesCache.removeValue(forKey: convID)
                hasMoreLocalMessagesByConversation.removeValue(forKey: convID)
            }
            recentMessagesOrder.removeAll { accountConvIDs.contains($0) }
            let previousIDs = Set(previous.map(\.id))
            historyEndNoteByConversation = historyEndNoteByConversation.filter { !previousIDs.contains($0.key) }
            lastOlderLoadByConversation = lastOlderLoadByConversation.filter { !previousIDs.contains($0.key) }
            if selectedConversation?.accountID == id {
                conversationSelectionGeneration = UUID()
                prefetchTask?.cancel()
                messages = []
                isLoadingMessages = true
                smartReplies = []
                replyTarget = nil
                activeSummary = nil
                isLoadingOlderMessages = false
                activeOlderLoadToken = nil
            }
            for conversation in fetchedConversations { try await store.upsertConversation(conversation, authoritativePreview: provider is any AuthoritativeConversationPreviewProviding) }
            await reloadAll()
            if native {
                // WhatsApp's on-demand history API starts before a known message; retain
                // that single newest anchor while the phone delivers the preceding history.
                if account.providerID == .whatsapp { try await store.upsertMessages(Array(anchors.values)) }
                try await nativeProtocols.refreshHistory(account: account, conversations: previous, anchors: anchors)
                await pendingNativePersistence?.value
            } else {
                let chats = try await store.fetchConversations(accountID: id)
                var failures: [String] = []
                for conversation in chats where !conversation.hasSubchats && !conversation.isArchived {
                    do {
                        let loaded: [Message]
                        if web {
                            let result: WebMessagesResult = await withCheckedContinuation { continuation in
                                webBridge.syncMessages(account: account, conversation: conversation, descriptor: descriptor) {
                                    continuation.resume(returning: $0)
                                }
                            }
                            if let note = result.note { throw ProviderError.networkFailure(note) }
                            loaded = result.messages
                        } else {
                            loaded = try await provider.syncMessages(account: account, conversation: conversation, credentials: credentials)
                        }
                        try await store.upsertMessages(loaded)
                        if selectedConversationID == conversation.id { await reloadAll() }
                    } catch {
                        failures.append(error.localizedDescription)
                        // Avoid repeatedly hitting the same failing account or its request limits.
                        break
                    }
                }
                if let failure = failures.first { throw ProviderError.networkFailure(failure) }
            }
            await reloadAll()
            await performSearch()
            lastSyncBanner = nil
        } catch {
            await reloadAll()
            await performSearch()
            lastSyncBanner = "Refresh \(descriptor.displayName): \(error.localizedDescription)"
        }
        await syncCoordinator?.setAccountRefreshInProgress(accountID: id, active: false)
    }

    public func syncNow() async {
        guard let syncCoordinator else { return }
        isSyncing = true
        defer { isSyncing = false }

        let directAccounts = accounts.filter { acc in
            guard !acc.isDemo, let desc = registry.descriptor(for: acc.providerID) else { return false }
            return desc.authStrategy != .qrOrPhone && !shouldUseWebBridge(for: acc, descriptor: desc)
        }
        for acc in directAccounts {
            beginAccountSync(accountID: acc.id, providerID: acc.providerID)
        }
        defer {
            for acc in directAccounts {
                endAccountSync(accountID: acc.id)
            }
        }

        let summary = await syncCoordinator.syncAllAccounts()
        connectNativeAccounts()
        syncWebAccounts()
        if let conv = selectedConversation,
           let acc = account(for: conv.accountID),
           !acc.isDemo,
           acc.providerID == .telegram {
            nativeProtocols.syncMessages(account: acc, conversation: conv)
        }
        applySyncSummaryConnectionStates(summary)
        await reloadAll()
        if !summary.errors.isEmpty {
            lastSyncBanner = summary.errors.joined(separator: "; ")
        }
    }

    public func connectNativeAccounts() {
        var unlinkedLabels: [String] = []
        for acc in accounts where !acc.isDemo {
            guard let desc = registry.descriptor(for: acc.providerID), desc.authStrategy == .qrOrPhone else { continue }
            if nativeProtocols.hasSavedSession(for: acc.id, providerID: acc.providerID) {
                nativeProtocols.connect(account: acc)
            } else {
                markAccountDisconnected(acc.id)
                unlinkedLabels.append("\(desc.displayName) (\(acc.displayName))")
            }
        }
        if !unlinkedLabels.isEmpty {
            lastSyncBanner = "Open Settings -> QR icon to link native protocol for: \(unlinkedLabels.joined(separator: ", "))."
        }
    }

    public func clearBufferedNativeEvents(for accountID: UUID) {
        bufferedConversationsByAccount.removeValue(forKey: accountID)
        bufferedMessagesByAccount.removeValue(forKey: accountID)
    }

    public func prepareAccountForNativeRelink(accountID: UUID) async {
        guard let store else { return }
        try? await store.clearEmptyConversations(accountID: accountID)
        await reloadAll()
    }

    private func flushBufferedNativeEvents(for accountID: UUID, store: SQLiteStore) async {
        let bufferedConvs = bufferedConversationsByAccount.removeValue(forKey: accountID) ?? []
        let bufferedMsgs = bufferedMessagesByAccount.removeValue(forKey: accountID) ?? []
        guard !bufferedConvs.isEmpty || !bufferedMsgs.isEmpty else { return }

        enqueueNativePersistence { [weak self] in
            guard let self else { return }
            for update in bufferedConvs {
                await self.persistNativeConversation(update, store: store)
            }
            for (providerID, payloads) in bufferedMsgs {
                await self.persistNativeMessages(accountID: accountID, providerID: providerID, payloads: payloads, store: store)
            }
            await self.reloadAll()
        }
        await pendingNativePersistence?.value
    }

    private func resolvedNativeTitle(for update: NativeConversationUpdate) -> String {
        let title = update.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let descriptor = account(for: update.accountID).flatMap { registry.descriptor(for: $0.providerID) }
        if title.isEmpty || title == "Group" || title == descriptor?.displayName || title == descriptor?.shortName {
            return update.remoteID
        }
        // SQLite keeps an established contact/group name stable across partial updates.
        return title
    }

    private func persistNativeConversation(_ update: NativeConversationUpdate, store: SQLiteStore) async {
        if !update.aliasRemoteIDs.isEmpty {
            let selectedAlias = selectedConversation.map {
                $0.accountID == update.accountID && update.aliasRemoteIDs.contains($0.remoteID)
            } ?? false
            do {
                if let canonicalID = try await store.mergeConversationAliases(
                    accountID: update.accountID, canonicalRemoteID: update.remoteID, aliases: update.aliasRemoteIDs
                ), selectedAlias {
                    await reloadAll()
                    await selectConversation(canonicalID)
                }
            } catch {
                lastSyncBanner = "Could not merge contact identities: \(error.localizedDescription)"
                return
            }
        }
        if update.identityOnly {
            scheduleDebouncedReload()
            return
        }
        let acc = self.account(for: update.accountID)
        let providerID = acc?.providerID ?? (update.remoteID.hasPrefix("tg-") ? .telegram : .whatsapp)
        let accLabel = acc?.displayName ?? providerID.rawValue
        let resolvedTitle = resolvedNativeTitle(for: update)
        let effectiveUnread = update.unreadCount
        let conv = Conversation(
            accountID: update.accountID,
            providerID: providerID,
            remoteID: update.remoteID,
            title: resolvedTitle,
            subtitle: update.isGroup ? "Group · \(accLabel)" : accLabel,
            isGroup: update.isGroup,
            participantNames: [resolvedTitle],
            unreadCount: effectiveUnread,
            lastMessageAt: update.lastMessageTimestamp,
            lastMessagePreview: TGSStickerDecoder.humanReadablePreview(update.lastMessagePreview),
            isPinned: update.isPinned ?? false,
            isArchived: update.isArchived ?? false,
            avatarURL: update.avatarURL,
            parentRemoteID: update.parentRemoteID,
            hasSubchats: update.hasSubchats,
            presence: update.presence,
            participantCount: update.participantCount
        )
        try? await store.upsertConversation(conv)
        if update.isArchived != nil {
            let fetched = try? await store.fetchConversations(accountID: update.accountID)
            if let existing = fetched?.first(where: { $0.remoteID == update.remoteID }) {
                try? await store.setConversationUnreadCount(conversationID: existing.id, unreadCount: update.unreadCount)
            }
        }
        if let explicitArchived = update.isArchived {
            try? await store.setConversationArchived(
                accountID: update.accountID,
                remoteID: update.remoteID,
                archived: explicitArchived
            )
        }
        if let explicitPinned = update.isPinned {
            try? await store.setConversationPinned(
                accountID: update.accountID,
                remoteID: update.remoteID,
                pinned: explicitPinned
            )
        }
        self.scheduleDebouncedReload()
    }

    private func persistNativeMessages(
        accountID: UUID,
        providerID: ProviderID,
        payloads: [NativeMessagePayload],
        store: SQLiteStore
    ) async {
        let grouped = Dictionary(grouping: payloads, by: \.conversationRemoteID)
        var existingByRemote: [String: Conversation] = [:]
        if let fetchedConvs = try? await store.fetchConversations(accountID: accountID) {
            for c in fetchedConvs {
                existingByRemote[c.remoteID] = c
            }
        }

        var touchedSelected = false
        var selectedHasIncoming = false
        var anyConversationChanged = false
        for (convRemoteID, items) in grouped where !convRemoteID.isEmpty {
            let conv: Conversation
            if let existing = existingByRemote[convRemoteID] {
                conv = existing
            } else {
                anyConversationChanged = true
                let latest = items.max(by: { $0.timestamp < $1.timestamp })
                let isGroup = convRemoteID.contains("@g.us") || convRemoteID.hasPrefix("tg-peer:-")
                let accLabel = self.account(for: accountID)?.displayName ?? providerID.rawValue
                let placeholderTitle = convRemoteID
                let created = Conversation(
                    accountID: accountID,
                    providerID: providerID,
                    remoteID: convRemoteID,
                    title: placeholderTitle,
                    subtitle: isGroup ? "Group · \(accLabel)" : accLabel,
                    isGroup: isGroup,
                    lastMessageAt: latest.map { Date(timeIntervalSince1970: TimeInterval($0.timestamp)) } ?? Date(),
                    lastMessagePreview: TGSStickerDecoder.humanReadablePreview(latest?.body ?? "")
                )
                try? await store.upsertConversation(created)
                let refetched = (try? await store.fetchConversations(accountID: accountID))?.first(where: { $0.remoteID == convRemoteID })
                conv = refetched ?? created
            }

            let mapped = NativeProtocolMapper.toMessages(
                items,
                accountID: accountID,
                conversationID: conv.id,
                providerID: providerID
            )
            if providerID == .telegram {
                Logger(subsystem: "enotix.MultumChat", category: "TelegramDiag").info("persistNativeMessages enter conv=\(convRemoteID, privacy: .public) convID=\(conv.id.uuidString, privacy: .public) selected=\(self.selectedConversationID?.uuidString ?? "nil", privacy: .public) mapped=\(mapped.count)")
            }
            if !mapped.isEmpty {
                do {
                    try await store.upsertMessages(mapped)
                    self.scheduleAutoForwardIfNeeded(for: mapped)
                } catch {
                    Logger(subsystem: "enotix.MultumChat", category: "TelegramDiag").error("upsertMessages failed conv=\(convRemoteID, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
                if let latest = mapped.max(by: { $0.timestamp < $1.timestamp }),
                   latest.timestamp >= conv.lastMessageAt {
                    var updatedConv = conv
                    let rawPreview = latest.body.isEmpty
                        ? (latest.attachments.first.map { TGSStickerDecoder.attachmentPreviewLabel(filename: $0.filename, mimeType: $0.mimeType) } ?? "")
                        : TGSStickerDecoder.humanReadablePreview(latest.body)
                    let formattedPreview = Self.formatGroupPreview(
                        rawPreview,
                        senderName: latest.senderName,
                        isOutgoing: latest.isOutgoing,
                        isGroup: conv.isGroup
                    )
                    if !formattedPreview.isEmpty,
                       latest.timestamp != conv.lastMessageAt || formattedPreview != conv.lastMessagePreview {
                        updatedConv.lastMessageAt = latest.timestamp
                        updatedConv.lastMessagePreview = formattedPreview
                        try? await store.upsertConversation(updatedConv)
                        anyConversationChanged = true
                    }
                }
                // Native history batches can omit replies and newer live arrivals.
                // Actual deletions have a dedicated onMessageDeleted callback.
                if let selected = self.selectedConversation,
                   self.joinedConversations(for: selected).contains(where: { $0.id == conv.id }) {
                    touchedSelected = true
                    if mapped.contains(where: { !$0.isOutgoing }) {
                        selectedHasIncoming = true
                    }
                }
            }
        }

        if anyConversationChanged, let updated = try? await store.fetchConversations(), updated != conversations {
            let previous = Dictionary(conversations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            conversations = updated
            for conversation in updated where ConversationRefreshPolicy.shouldRefresh(conversation, previous: previous[conversation.id]) {
                requestConversationRefresh(conversation)
            }
        }

        if touchedSelected, let selID = self.selectedConversationID {
            self.isLoadingMessages = false
            let olderRequest = self.activeOlderHistoryRequest
            let olderLimit = olderRequest?.conversationID == selID ? olderRequest?.limit ?? 0 : 0
            let fetchLimit = max(self.messages.count, self.initialMessagePageSize, olderLimit)
            let fetched = (try? await fetchMergedMessages(for: selID, limit: fetchLimit, using: store)) ?? self.messages
            let updated = mergedVisibleSnapshot(fetched, for: selID)
            let latestTS = updated.last?.timestamp.timeIntervalSince1970 ?? 0
            Logger(subsystem: "enotix.MultumChat", category: "TelegramDiag").info("persistNativeMessages selected=\(selID.uuidString, privacy: .public) incomingPayloads=\(payloads.count) mergedCount=\(updated.count) latestTS=\(latestTS) latestOut=\(updated.last?.isOutgoing ?? false) latestBodyLen=\(updated.last?.body.count ?? 0)")
            guard self.selectedConversationID == selID else { return }
            if !updated.isEmpty || self.messages.isEmpty {
                if self.messages != updated {
                    self.messages = updated
                }
                self.cacheMessages(updated, for: selID)
                self.hasMoreLocalMessagesByConversation[selID] = updated.count >= fetchLimit
            }
            if let request = olderRequest, request.conversationID == selID, self.joinedHistoryLoadID != selID,
               let first = updated.first, first.timestamp < request.oldest {
                self.isLoadingOlderMessages = false
                self.activeOlderLoadToken = nil
                self.activeOlderHistoryRequest = nil
            }
            self.scheduleMediaPrefetch(for: selID)
            Task { @MainActor [weak self] in
                guard let self, self.selectedConversationID == selID else { return }
                await self.updateSmartReplies(for: updated, conversationID: selID)
            }
            guard selectedConversationID == selID else { return }
            if self.isSelectedChatNearBottom,
               let conv = self.selectedConversation,
               (selectedHasIncoming || conv.unreadCount > 0) {
                try? await store.markConversationRead(conversationID: selID)
                if let idx = self.conversations.firstIndex(where: { $0.id == selID }) {
                    self.conversations[idx].unreadCount = 0
                }
                if let acc = self.account(for: conv.accountID),
                   !acc.isDemo,
                   let desc = self.registry.descriptor(for: acc.providerID),
                   desc.authStrategy == .qrOrPhone {
                    self.nativeProtocols.markConversationRead(account: acc, conversation: conv, messages: self.messages)
                }
            }
        }
        self.scheduleDebouncedReload()
    }

    private func enqueueNativePersistence(_ work: @escaping @MainActor () async -> Void) {
        let previous = pendingNativePersistence
        pendingNativePersistence = Task { @MainActor in
            await previous?.value
            await work()
        }
    }

    private func scheduleDebouncedReload() {
        reloadDebounceTask?.cancel()
        reloadDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self else { return }
            await self.reloadAll()
        }
    }

    private func wireNativeProtocolCallbacks(store: SQLiteStore) {
        nativeProtocols.onAccountIdentifierDetected = { [weak self] accountID, detectedID in
            Task { @MainActor in
                await self?.updateAccountIdentifier(accountID: accountID, identifier: detectedID)
            }
        }

        nativeProtocols.onConnectionStateChange = { [weak self] accountID, isConnected in
            guard let self else { return }
            if isConnected {
                self.markAccountConnected(accountID)
                let selectedIDs = self.selectedConversation.map { Set(self.joinedConversations(for: $0).map(\.id)) } ?? []
                for conversation in self.conversations where conversation.accountID == accountID
                    && (conversation.unreadCount > 0 || selectedIDs.contains(conversation.id)) {
                    self.requestConversationRefresh(conversation)
                }
                if let conversation = self.selectedConversation, conversation.accountID == accountID,
                   let account = self.account(for: accountID) {
                    self.nativeProtocols.restoreIncompleteMessages(account: account, conversation: conversation, messages: self.messages)
                }
            } else {
                self.markAccountDisconnected(accountID)
            }
        }

        nativeProtocols.onSyncStatusChange = { [weak self] accountID, isSyncingNow, errorText in
            guard let self else { return }
            let acc = self.account(for: accountID)
            let label = acc.flatMap { self.registry.descriptor(for: $0.providerID)?.displayName } ?? "Native"
            if isSyncingNow {
                self.beginAccountSync(accountID: accountID, providerID: acc?.providerID, label: label)
            } else {
                self.endAccountSync(accountID: accountID)
                if let errorText, !errorText.isEmpty {
                    if Self.isConnectionOrAuthError(errorText) {
                        self.markAccountDisconnected(accountID)
                    }
                    self.lastSyncBanner = "\(label): \(errorText)"
                }
            }
        }

        nativeProtocols.onConversationUpdate = { [weak self] update in
            guard let self else { return }
            if self.account(for: update.accountID) == nil {
                self.bufferedConversationsByAccount[update.accountID, default: []].append(update)
                return
            }
            self.enqueueNativePersistence { [weak self] in
                guard let self else { return }
                await self.persistNativeConversation(update, store: store)
            }
        }

        nativeProtocols.onMessagesReceived = { [weak self] accountID, providerID, payloads in
            guard let self, !payloads.isEmpty else { return }
            if providerID == .telegram {
                Logger(subsystem: "enotix.MultumChat", category: "TelegramDiag").info("onMessagesReceived count=\(payloads.count) firstConv=\(payloads.first?.conversationRemoteID ?? "?", privacy: .public)")
            }
            if self.account(for: accountID) == nil {
                self.bufferedMessagesByAccount[accountID, default: []].append((providerID, payloads))
                return
            }
            if let request = self.activeOlderHistoryRequest,
               self.selectedConversationID == request.conversationID,
               let selected = self.selectedConversation,
               self.joinedConversations(for: selected).contains(where: { member in
                   member.accountID == accountID && payloads.contains(where: { $0.conversationRemoteID == member.remoteID })
               }) {
                let previous = self.pendingOlderNativePersistence
                self.pendingOlderNativePersistence = Task(priority: .userInitiated) { @MainActor [weak self] in
                    await previous?.value
                    guard let self else { return }
                    await self.persistNativeMessages(accountID: accountID, providerID: providerID, payloads: payloads, store: store)
                }
            } else {
                self.enqueueNativePersistence { [weak self] in
                    guard let self else { return }
                    await self.persistNativeMessages(accountID: accountID, providerID: providerID, payloads: payloads, store: store)
                }
            }
        }

        nativeProtocols.onReactionReceived = { [weak self] accountID, payload in
            guard let self else { return }
            let reaction = payload.toMessageReaction()
            self.enqueueNativePersistence { [weak self] in
                guard let self else { return }
                if let convID = try? await store.applyReaction(
                    accountID: accountID,
                    targetMessageRemoteID: payload.targetMessageRemoteID,
                    reaction: reaction
                ) {
                    if convID == self.selectedConversationID {
                        await self.refreshSelectedMessages(conversationID: convID)
                        if self.isSelectedChatNearBottom,
                           let conv = self.selectedConversation,
                           let acc = self.account(for: conv.accountID),
                           !acc.isDemo {
                            self.nativeProtocols.markConversationRead(account: acc, conversation: conv, messages: self.messages)
                        }
                    } else if !reaction.isFromMe,
                              var conv = self.conversations.first(where: { $0.id == convID }) {
                        let preview = conv.isGroup && !reaction.senderName.isEmpty
                            ? "\(reaction.senderName): \(reaction.emoji)"
                            : "\(reaction.emoji) Reacted to your message"
                        conv.lastMessagePreview = preview
                        conv.lastMessageAt = max(conv.lastMessageAt, reaction.timestamp)
                        conv.unreadCount += 1
                        try? await store.upsertConversation(conv, authoritativePreview: true)
                        self.scheduleDebouncedReload()
                    }
                }
            }
        }

        nativeProtocols.onMessageReactionsReplaced = { [weak self] accountID, _, messageRemoteID, payloads in
            guard let self else { return }
            let reactions = payloads.map { $0.toMessageReaction() }
            self.enqueueNativePersistence { [weak self] in
                guard let self else { return }
                let existingKeys: Set<String> = Set(
                    self.recentMessagesCache.values
                        .lazy
                        .flatMap { $0 }
                        .filter { $0.accountID == accountID && $0.remoteID == messageRemoteID }
                        .flatMap(\.reactions)
                        .map { "\($0.senderID)|\($0.emoji)" }
                )
                if let convID = try? await store.replaceReactions(
                    accountID: accountID,
                    targetMessageRemoteID: messageRemoteID,
                    reactions: reactions
                ) {
                    if convID == self.selectedConversationID {
                        await self.refreshSelectedMessages(conversationID: convID)
                        if self.isSelectedChatNearBottom,
                           let conv = self.selectedConversation,
                           let acc = self.account(for: conv.accountID),
                           !acc.isDemo {
                            self.nativeProtocols.markConversationRead(account: acc, conversation: conv, messages: self.messages)
                        }
                    } else if let added = reactions.last(where: { !$0.isFromMe && !existingKeys.contains("\($0.senderID)|\($0.emoji)") }),
                              var conv = self.conversations.first(where: { $0.id == convID }) {
                        let preview = conv.isGroup && !added.senderName.isEmpty
                            ? "\(added.senderName): \(added.emoji)"
                            : "\(added.emoji) Reacted to your message"
                        conv.lastMessagePreview = preview
                        conv.lastMessageAt = max(conv.lastMessageAt, added.timestamp)
                        conv.unreadCount += 1
                        try? await store.upsertConversation(conv, authoritativePreview: true)
                        self.scheduleDebouncedReload()
                    }
                }
            }
        }

        nativeProtocols.onMessageDeleted = { [weak self] accountID, _, messageRemoteID in
            guard let self else { return }
            self.enqueueNativePersistence { [weak self] in
                guard let self else { return }
                if let convID = try? await store.deleteMessage(accountID: accountID, remoteID: messageRemoteID) {
                    // A joined chat can display this account's message under
                    // another conversation's selection. Remote deletion is explicit.
                    self.messages.removeAll { $0.accountID == accountID && $0.remoteID == messageRemoteID }
                    self.recentMessagesCache.removeValue(forKey: convID)
                    self.scheduleDebouncedReload()
                }
            }
        }

        nativeProtocols.onReceiptReceived = { [weak self] accountID, receipt in
            guard let self,
                  let status = MessageDeliveryStatus(rawValue: receipt.status) else { return }
            self.enqueueNativePersistence { [weak self] in
                guard let self else { return }
                if let affected = try? await store.updateDeliveryStatus(
                    accountID: accountID,
                    remoteIDs: receipt.messageRemoteIDs,
                    status: status
                ), let selID = self.selectedConversationID, affected.contains(selID) {
                    await self.refreshSelectedMessages(conversationID: selID)
                }
            }
        }

        nativeProtocols.onOutboxRead = { [weak self] accountID, chatRemoteID, maxMessageID in
            guard let self else { return }
            self.enqueueNativePersistence { [weak self] in
                guard let self else { return }
                if let convID = try? await store.markOutgoingReadUpTo(
                    accountID: accountID,
                    conversationRemoteID: chatRemoteID,
                    maxNumericMessageID: maxMessageID
                ), convID == self.selectedConversationID {
                    await self.refreshSelectedMessages(conversationID: convID)
                }
            }
        }

        nativeProtocols.onInboxRead = { [weak self] accountID, chatRemoteID, unreadCount in
            guard let self else { return }
            let clamped = max(0, unreadCount)
            self.enqueueNativePersistence { [weak self] in
                guard let self else { return }
                var convID = self.conversations.first(where: { $0.accountID == accountID && $0.remoteID == chatRemoteID })?.id
                if convID == nil {
                    let fetched = try? await store.fetchConversations(accountID: accountID)
                    convID = fetched?.first(where: { $0.remoteID == chatRemoteID })?.id
                }
                guard let convID else { return }
                try? await store.setConversationUnreadCount(conversationID: convID, unreadCount: clamped)
                if let idx = self.conversations.firstIndex(where: { $0.id == convID }) {
                    let previous = self.conversations[idx]
                    self.conversations[idx].unreadCount = clamped
                    if ConversationRefreshPolicy.shouldRefresh(self.conversations[idx], previous: previous) {
                        self.requestConversationRefresh(self.conversations[idx])
                    }
                }
                self.scheduleDebouncedReload()
            }
        }

        nativeProtocols.onArchiveStateChanged = { [weak self] accountID, chatRemoteID, archived in
            guard let self else { return }
            self.enqueueNativePersistence { [weak self] in
                guard let self else { return }
                try? await store.setConversationArchived(
                    accountID: accountID,
                    remoteID: chatRemoteID,
                    archived: archived
                )
                self.scheduleDebouncedReload()
            }
        }

        nativeProtocols.onPinStateChanged = { [weak self] accountID, chatRemoteID, pinned in
            guard let self else { return }
            self.enqueueNativePersistence { [weak self] in
                guard let self else { return }
                try? await store.setConversationPinned(
                    accountID: accountID,
                    remoteID: chatRemoteID,
                    pinned: pinned
                )
                self.scheduleDebouncedReload()
            }
        }

        nativeProtocols.onPresenceChanged = { [weak self] accountID, chatRemoteID, presence in
            guard let self else { return }
            if let idx = self.conversations.firstIndex(where: {
                $0.accountID == accountID && $0.remoteID == chatRemoteID
            }) {
                self.conversations[idx].presence = presence
                self.rebuildSidebarConversations()
            }
            self.enqueueNativePersistence { [weak self] in
                guard self != nil else { return }
                try? await store.updateConversationPresence(
                    accountID: accountID,
                    remoteID: chatRemoteID,
                    presence: presence
                )
            }
        }

        nativeProtocols.onIncomingCall = { [weak self] accountID, providerID, chatRemoteID, peerName, callID, isVideo in
            guard let self else { return }
            let matchedConv = self.conversations.first(where: {
                $0.accountID == accountID && $0.remoteID == chatRemoteID
            })
            let mediaKind: CallMediaKind = isVideo ? .video : .audio
            let session = CallSession(
                accountID: accountID,
                providerID: providerID,
                conversationID: matchedConv?.id ?? UUID(),
                peerName: matchedConv?.title ?? peerName,
                mediaKind: mediaKind,
                state: .ringing,
                remoteCallID: callID,
                peerRemoteID: chatRemoteID,
                isIncoming: true
            )
            self.callCoordinator.presentIncomingCall(session)

            if let acc = self.account(for: accountID) {
                let notifyConv = matchedConv ?? Conversation(
                    accountID: accountID,
                    providerID: providerID,
                    remoteID: chatRemoteID,
                    title: peerName
                )
                let callNote = Message(
                    conversationID: notifyConv.id,
                    accountID: accountID,
                    providerID: providerID,
                    remoteID: "call-notify-\(callID)",
                    senderID: chatRemoteID,
                    senderName: peerName,
                    body: isVideo ? "Incoming video call" : "Incoming voice call",
                    isOutgoing: false
                )
                let provName = self.registry.descriptor(for: providerID)?.displayName ?? providerID.rawValue
                Task {
                    _ = await self.notificationCoordinator.notifyIfAllowed(
                        account: acc,
                        conversation: notifyConv,
                        message: callNote,
                        providerName: provName
                    )
                }
            }
        }

        nativeProtocols.onCallReady = { [weak self] accountID, payload in
            guard let self else { return }
            self.remoteCallVideoFrame = nil
            self.telegramVoIP.onEmitSignalingData = { [weak self] callID, dataBase64 in
                Task { @MainActor in
                    self?.nativeProtocols.sendCallSignalingData(
                        accountID: accountID,
                        callID: callID,
                        dataBase64: dataBase64
                    )
                }
            }
            self.telegramVoIP.onRemoteVideoFrame = { [weak self] image in
                Task { @MainActor in
                    self?.remoteCallVideoFrame = image
                }
            }
            self.telegramVoIP.start(payload: payload)
        }

        nativeProtocols.onCallSignalingData = { [weak self] _, callID, dataBase64 in
            self?.telegramVoIP.receiveSignalingData(callID: callID, dataBase64: dataBase64)
        }

        nativeProtocols.onCallEnded = { [weak self] _, callID, reason in
            guard let self else { return }
            self.isJokeVoiceEnabled = false
            self.isCallAllMuted = false
            self.remoteCallVideoFrame = nil
            self.telegramVoIP.stop()
            guard let current = self.callCoordinator.activeSession,
                  current.remoteCallID == callID else { return }
            self.callCoordinator.endCall(notifyRemote: false)
            switch reason {
            case "offline":
                self.lastSyncBanner = "User is offline — call ended"
            case "missed":
                self.lastSyncBanner = "No answer — call ended"
            case "busy":
                self.lastSyncBanner = "User is busy"
            default:
                break
            }
        }
    }

    private func refreshReceiptStatuses(conversation: Conversation) async {
        guard let store, let account = account(for: conversation.accountID), !account.isDemo,
              let receipts = registry.provider(for: account.providerID) as? any MessageReceiptRefreshing else { return }
        let generation = conversationSelectionGeneration
        do {
            let local = try await store.fetchMessages(conversationID: conversation.id, limit: 500)
            let waiting = Set(local.filter { $0.isOutgoing && ($0.deliveryStatus == .sent || $0.deliveryStatus == .delivered) }.map(\.remoteID))
            guard !waiting.isEmpty else { return }
            let updated = try await receipts.refreshMessageReceipts(account: account, conversation: conversation,
                                                                      messages: local, credentials: keychain.load(for: account.id))
            let read = updated.filter { $0.isOutgoing && $0.deliveryStatus == .read && waiting.contains($0.remoteID) }.map(\.remoteID)
            guard !read.isEmpty else { return }
            _ = try await store.updateDeliveryStatus(accountID: account.id, remoteIDs: read, status: .read)
            if selectedConversationID == conversation.id, conversationSelectionGeneration == generation {
                await refreshSelectedMessages(conversationID: conversation.id)
            }
        } catch {
            // Receipts can be hidden by the recipient or unavailable independently of history.
        }
    }

    private func startLiveReceiverIfNeeded(account: Account) {
        guard !account.isDemo, liveReceiverTasks[account.id] == nil, let store,
              let provider = registry.provider(for: account.providerID) as? any LiveMessageReceiving else { return }
        let credentials = keychain.load(for: account.id)
        let notifyAfter = Date()
        liveReceiverTasks[account.id] = Task { @MainActor [weak self] in
            do {
                try await provider.startReceivingMessages(account: account, credentials: credentials, store: store) { [weak self] conversationID, fresh in
                    Task { @MainActor [weak self] in
                        await self?.didSaveLiveMessages(accountID: account.id, conversationID: conversationID, fresh: fresh, notifyAfter: notifyAfter)
                    }
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.liveReceiverTasks.removeValue(forKey: account.id)
                self.lastSyncBanner = "\(provider.descriptor.displayName) connection: \(error.localizedDescription)"
            }
        }
    }

    private func didSaveLiveMessages(accountID: UUID, conversationID: UUID, fresh: [Message], notifyAfter: Date) async {
        guard let store, let account = account(for: accountID) else { return }
        // Coalesce bursts from account-wide inbox snapshots instead of fetching
        // the full sidebar once for every changed conversation.
        scheduleDebouncedReload()
        if failedMessageLoadConversationID == conversationID {
            failedMessageLoadConversationID = nil
            lastSyncBanner = nil
        }
        if selectedConversationID == conversationID {
            isLoadingMessages = false
            await refreshSelectedMessages(conversationID: conversationID)
            if selectedConversationID == conversationID, !fresh.isEmpty {
                await markVisibleConversationRead()
            }
        } else if fresh.contains(where: { $0.timestamp >= notifyAfter }),
                  let conversation = try? await store.fetchConversations(accountID: accountID).first(where: { $0.id == conversationID }) {
            // Initial inbox snapshots may contain old messages. Save them, but do
            // not produce a burst of historical notifications when reconnecting.
            for message in fresh where message.timestamp >= notifyAfter {
                await notificationCoordinator.notifyIfAllowed(account: account, conversation: conversation, message: message,
                    providerName: registry.descriptor(for: account.providerID)?.displayName ?? account.providerID.rawValue)
            }
        }
    }

    private func shouldUseWebBridge(for account: Account, descriptor: ProviderDescriptor) -> Bool {
        if registry.provider(for: account.providerID) is any LocalClientProvider { return false }
        guard descriptor.webLoginURL != nil else { return false }
        let creds = keychain.load(for: account.id)
        if account.providerID == .teams && TeamsChatServiceClient.hasNativeToken(creds) {
            return false
        }
        let token = creds.secrets["accessToken", default: ""]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty
    }

    private func syncProviderAccount(
        _ account: Account,
        provider: any MessengerProvider,
        descriptor: ProviderDescriptor,
        credentials: AccountCredentials
    ) {
        guard let store else { return }
        startLiveReceiverIfNeeded(account: account)
        beginAccountSync(accountID: account.id, providerID: account.providerID, label: descriptor.displayName)
        Task {
            defer { self.endAccountSync(accountID: account.id) }
            do {
                let synced = try await provider.syncConversations(account: account, credentials: credentials)
                guard !self.refreshingAccountIDs.contains(account.id) else { return }
                for conv in synced {
                    try await store.upsertConversation(conv, authoritativePreview: provider is any AuthoritativeConversationPreviewProviding)
                }
                self.markAccountConnected(account.id)
                await self.reloadAll()
                if let selected = self.selectedConversation, selected.accountID == account.id {
                    let messages = try await provider.syncMessages(account: account, conversation: selected, credentials: credentials)
                    if !messages.isEmpty { try await store.upsertMessages(messages) }
                    await self.reloadAll()
                }
            } catch {
                self.markAccountDisconnected(account.id)
                self.lastSyncBanner = "\(descriptor.displayName) sync error: \(error.localizedDescription)"
            }
        }
    }

    public func syncWebAccounts() {
        let liveWebAccounts = accounts.filter { !$0.isDemo && $0.isActive }
        for acc in liveWebAccounts {
            guard let desc = registry.descriptor(for: acc.providerID),
                  shouldUseWebBridge(for: acc, descriptor: desc) else { continue }
            syncWebAccount(acc, descriptor: desc)
        }
    }

    public func syncWebAccount(id: UUID) {
        guard let acc = account(for: id),
              !acc.isDemo,
              let desc = registry.descriptor(for: acc.providerID) else { return }
        if shouldUseWebBridge(for: acc, descriptor: desc) {
            syncWebAccount(acc, descriptor: desc)
        } else if let provider = registry.provider(for: acc.providerID) {
            let creds = keychain.load(for: acc.id)
            syncProviderAccount(acc, provider: provider, descriptor: desc, credentials: creds)
        }
    }

    public func updateAccount(
        id: UUID,
        displayName: String,
        identifier: String,
        notificationsEnabled: Bool,
        config: [String: String],
        secrets: [String: String]
    ) async {
        guard let store, var acc = account(for: id) else { return }
        let keychainStore = self.keychain
        acc.displayName = displayName
        acc.accountIdentifier = identifier
        acc.notificationsEnabled = notificationsEnabled
        acc.config = config
        do {
            let creds = try await Task.detached(priority: .userInitiated) {
                try keychainStore.update(for: id) { current in
                    if let token = secrets["accessToken"], token != current.secrets["accessToken"] {
                        current.secrets.removeValue(forKey: "accessTokenExpiresAt")
                    }
                    for (key, value) in secrets {
                        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
                        if value.isEmpty { current.secrets.removeValue(forKey: key) }
                        else { current.secrets[key] = value }
                    }
                }
            }.value
            try await store.upsertAccount(acc)
            await reloadAll()

            guard !acc.isDemo, let desc = registry.descriptor(for: acc.providerID) else { return }
            if desc.authStrategy == .qrOrPhone {
                nativeProtocols.connect(account: acc)
            } else if shouldUseWebBridge(for: acc, descriptor: desc) {
                syncWebAccount(acc, descriptor: desc)
            } else if let provider = registry.provider(for: acc.providerID) {
                syncProviderAccount(acc, provider: provider, descriptor: desc, credentials: creds)
            }
        } catch {
            lastSyncBanner = "Update account error: \(error.localizedDescription)"
        }
    }

    public func updateAccountIdentifier(accountID: UUID, identifier: String) async {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let store,
              var acc = account(for: accountID),
              acc.accountIdentifier != trimmed else { return }
        acc.accountIdentifier = trimmed
        try? await store.upsertAccount(acc)
        await reloadAll()
    }

    private func beginAccountSync(
        accountID: UUID,
        providerID: ProviderID? = nil,
        label: String? = nil,
        detail: String? = nil
    ) {
        let acc = account(for: accountID)
        let resolvedProviderID = providerID ?? acc?.providerID ?? .whatsapp
        let resolvedProviderName = registry.descriptor(for: resolvedProviderID)?.displayName
            ?? label
            ?? resolvedProviderID.rawValue
        let resolvedAccountName = acc?.displayName ?? resolvedProviderName
        let resolvedDetail = detail ?? "Synchronizing \(resolvedProviderName) chats..."
        syncingAccounts[accountID] = SyncingAccountNotice(
            id: accountID,
            providerID: resolvedProviderID,
            accountName: resolvedAccountName,
            providerName: resolvedProviderName,
            detail: resolvedDetail
        )
        refreshSyncStatusMessage()
    }

    func endAccountSync(accountID: UUID) {
        syncingAccounts.removeValue(forKey: accountID)
        refreshSyncStatusMessage()
    }

    private func refreshSyncStatusMessage() {
        let labels = syncingAccounts.values.map(\.providerName).sorted()
        if labels.isEmpty {
            syncStatusMessage = nil
        } else {
            syncStatusMessage = "Syncing \(labels.joined(separator: ", ")) chats..."
        }
    }

    private func syncWebAccount(_ account: Account, descriptor: ProviderDescriptor) {
        guard let store else { return }
        beginAccountSync(accountID: account.id, providerID: descriptor.id, label: descriptor.displayName)
        let savedCookies = keychain.load(for: account.id).cookies

        webBridge.syncConversations(account: account, descriptor: descriptor, cookies: savedCookies) { [weak self] result in
            guard let self else { return }
            self.endAccountSync(accountID: account.id)
            if let note = result.statusNote {
                if Self.isConnectionOrAuthError(note) {
                    self.markAccountDisconnected(account.id)
                }
                self.lastSyncBanner = note
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(6))
                    if self?.lastSyncBanner == note {
                        self?.lastSyncBanner = nil
                    }
                }
            } else {
                self.markAccountConnected(account.id)
            }
            guard !result.conversations.isEmpty else { return }

            self.lastSyncBanner = nil
            Task {
                for conv in result.conversations {
                    var toSave = conv
                    if toSave.lastMessagePreview.isEmpty,
                       let existing = self.conversations.first(where: { $0.accountID == conv.accountID && $0.remoteID == conv.remoteID }),
                       !existing.lastMessagePreview.isEmpty {
                        toSave.lastMessageAt = existing.lastMessageAt
                        toSave.lastMessagePreview = existing.lastMessagePreview
                    }
                    try? await store.upsertConversation(toSave)
                }
                await self.reloadAll()

                if let selID = self.selectedConversationID, self.messages.isEmpty {
                    await self.selectConversation(selID)
                }
            }
        }
    }

    public func summarizeSelectedConversation() async {
        guard let conv = selectedConversation, let store, !isSummarizing else { return }
        let generation = conversationSelectionGeneration
        let now = Date()
        let interval = ChatIntelligenceContext.summaryInterval(now: now)
        let fetchStart = min(interval.start, now.addingTimeInterval(-24 * 60 * 60))
        isSummarizing = true
        defer { isSummarizing = false }
        do {
            let periodMessages = try await store.fetchMessages(
                conversationID: conv.id, limit: -1,
                beforeTimestamp: now.addingTimeInterval(0.001), sinceTimestamp: fetchStart
            )
            let result = await intelligenceEngine.summarize(
                messages: periodMessages, conversationTitle: conv.title, now: now
            )
            guard selectedConversationID == conv.id, conversationSelectionGeneration == generation else { return }
            activeSummary = result
        } catch {
            guard selectedConversationID == conv.id, conversationSelectionGeneration == generation else { return }
            lastSyncBanner = error.localizedDescription
        }
    }

    public func startCall(mediaKind: CallMediaKind, conversation targetConversation: Conversation? = nil) async {
        guard let conv = targetConversation ?? selectedConversation,
              let acc = account(for: conv.accountID) else { return }
        isJokeVoiceEnabled = false
        isCallAllMuted = false
        remoteCallVideoFrame = nil
        let provider = registry.provider(for: acc.providerID)
        let creds = keychain.load(for: acc.id)
        do {
            var remoteCallID: String?
            if !acc.isDemo, let desc = registry.descriptor(for: acc.providerID), desc.authStrategy == .qrOrPhone {
                remoteCallID = try await nativeProtocols.startCall(account: acc, conversation: conv, mediaKind: mediaKind)
            }
            try await callCoordinator.startCall(
                account: acc,
                conversation: conv,
                mediaKind: mediaKind,
                provider: provider,
                credentials: creds,
                remoteCallID: remoteCallID
            )
        } catch {
            lastSyncBanner = "\(providerDisplayName(for: conv.providerID)): \(error.localizedDescription)"
        }
    }

    public func supportsJokeVoice(for session: CallSession) -> Bool {
        #if os(macOS)
        return session.providerID == .telegram && telegramVoIP.isNativeEngineLinked
        #else
        return false
        #endif
    }

    public func toggleJokeVoice() {
        isJokeVoiceEnabled.toggle()
        telegramVoIP.setJokeVoiceEnabled(isJokeVoiceEnabled)
    }

    public func toggleCallMute() {
        callCoordinator.toggleMute()
        telegramVoIP.setMuted(callCoordinator.isMuted)
    }

    public func toggleCallCamera() {
        callCoordinator.toggleCamera()
        telegramVoIP.setCameraEnabled(callCoordinator.isCameraEnabled)
    }

    public func toggleCallSpeaker() {
        callCoordinator.toggleSpeaker()
        telegramVoIP.setSpeakerEnabled(callCoordinator.isSpeakerEnabled)
    }

    public func toggleCallAllMuted() {
        isCallAllMuted.toggle()
        telegramVoIP.setAllMuted(isCallAllMuted)
    }

    public func setSelectedChatNearBottom(_ nearBottom: Bool) {
        isSelectedChatNearBottom = nearBottom
        guard nearBottom,
              let conv = selectedConversation,
              conv.unreadCount > 0,
              ConversationReadPolicy.canMarkRead(conv, messages: messages),
              let store else { return }
        if let idx = conversations.firstIndex(where: { $0.id == conv.id }) {
            conversations[idx].unreadCount = 0
        }
        let currentMessages = messages
        Task {
            try? await store.markConversationRead(conversationID: conv.id)
        }
        if let acc = account(for: conv.accountID),
           !acc.isDemo,
           let desc = registry.descriptor(for: acc.providerID) {
            if desc.authStrategy == .qrOrPhone {
                nativeProtocols.markConversationRead(account: acc, conversation: conv, messages: currentMessages)
            } else if let provider = registry.provider(for: acc.providerID) {
                let creds = keychain.load(for: acc.id)
                Task {
                    try? await provider.markConversationRead(
                        account: acc,
                        conversation: conv,
                        messages: currentMessages,
                        credentials: creds
                    )
                }
            }
        }
    }

    @ObservationIgnored private var attachmentDownloadTasks: [UUID: Task<String?, Never>] = [:]

    public func downloadAttachment(message: Message, attachment: MessageAttachment) async -> String? {
        if let pending = attachmentDownloadTasks[attachment.id] { return await pending.value }
        // A row can be recreated while downloading. Its cancellation must not
        // cancel the shared transfer or leave subsequent callers with no result.
        let task = Task { @MainActor [weak self] in
            await self?.downloadAndPublishAttachment(message: message, attachment: attachment)
        }
        attachmentDownloadTasks[attachment.id] = task
        let path = await task.value
        attachmentDownloadTasks.removeValue(forKey: attachment.id)
        return path
    }

    private func downloadAndPublishAttachment(message: Message, attachment: MessageAttachment) async -> String? {
        // A row/prefetch task may still hold the pre-download message snapshot.
        let currentAttachment = messages.first(where: { $0.id == message.id })?.attachments.first(where: { $0.id == attachment.id }) ?? attachment
        if let existing = currentAttachment.localPath,
           !existing.isEmpty,
           FileManager.default.fileExists(atPath: existing) {
            return existing
        }
        guard let payload = attachment.remotePayload,
              !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            attachmentErrorByID[attachment.id] = "Re-link account in Settings to download older media."
            return nil
        }
        guard let store,
              let acc = account(for: message.accountID) else {
            return nil
        }
        guard !downloadingAttachmentIDs.contains(attachment.id) else {
            return nil
        }
        downloadingAttachmentIDs.insert(attachment.id)
        attachmentErrorByID.removeValue(forKey: attachment.id)
        defer {
            downloadingAttachmentIDs.remove(attachment.id)
        }

        do {
            let localPath: String
            if !acc.isDemo, let downloader = registry.provider(for: acc.providerID) as? any NativeAttachmentDownloading {
                localPath = try await downloader.downloadAttachment(account: acc, attachment: attachment, credentials: keychain.load(for: acc.id))
            } else if !acc.isDemo,
               message.providerID == .teams,
               payload.hasPrefix("https://") {
                let creds = keychain.load(for: acc.id)
                if TeamsChatServiceClient.hasNativeToken(creds) {
                    do {
                        localPath = try await TeamsChatServiceClient.downloadAttachment(
                            remoteURL: payload,
                            filename: attachment.filename,
                            credentials: creds
                        )
                    } catch {
                        let msg = error.localizedDescription
                        let isAuthError = msg.contains("401") || msg.contains("403")
                            || msg.localizedCaseInsensitiveContains("unauthorized")
                            || msg.localizedCaseInsensitiveContains("authentication")
                        guard isAuthError else { throw error }
                        let renewed = try await TeamsSessionRenewal.shared.credentials(
                            account: acc, supplied: creds, force: true, keychain: keychain
                        )
                        localPath = try await TeamsChatServiceClient.downloadAttachment(
                            remoteURL: payload,
                            filename: attachment.filename,
                            credentials: renewed
                        )
                    }
                } else {
                    localPath = try await nativeProtocols.downloadAttachment(
                        account: acc,
                        messageRemoteID: message.remoteID,
                        attachment: attachment
                    )
                }
            } else {
                localPath = try await nativeProtocols.downloadAttachment(
                    account: acc,
                    messageRemoteID: message.remoteID,
                    attachment: attachment
                )
            }
            guard !localPath.isEmpty else {
                attachmentErrorByID[attachment.id] = "Empty media file returned."
                return nil
            }
            // Other attachments may have completed while this download was suspended.
            let storedMessages = try? await store.fetchMessages(conversationID: message.conversationID)
            let currentMessage = messages.first(where: { $0.id == message.id })
                ?? storedMessages?.first(where: { $0.id == message.id })
                ?? message
            let updatedAttachments = currentMessage.attachments.map { item in
                item.matchesRemoteMedia(attachment) ? item.updatingLocalPath(localPath) : item
            }
            // Publish the completed file before waiting for the SQLite writer.
            if let idx = messages.firstIndex(where: { $0.accountID == message.accountID && $0.remoteID == message.remoteID }) {
                let visibleAttachments = messages[idx].attachments.map { item in
                    item.matchesRemoteMedia(attachment) ? item.updatingLocalPath(localPath) : item
                }
                messages[idx] = messages[idx].updatingAttachments(visibleAttachments)
                if let selectedConversationID { cacheMessages(messages, for: selectedConversationID) }
            } else {
                recentMessagesCache.removeValue(forKey: message.conversationID)
            }
            mediaDownloadRevision &+= 1
            try? await store.updateMessageAttachments(messageID: currentMessage.id, attachments: updatedAttachments)
            return localPath
        } catch {
            attachmentErrorByID[attachment.id] = error.localizedDescription
            return nil
        }
    }

    private var reactionImagePathCache: [String: String] = [:]

    public func downloadReactionImage(accountID: UUID, remoteURL: String) async -> String? {
        if let cached = reactionImagePathCache[remoteURL],
           FileManager.default.fileExists(atPath: cached) {
            return cached
        }
        guard let acc = account(for: accountID), !acc.isDemo,
              acc.providerID == .teams else {
            return nil
        }
        let creds = keychain.load(for: acc.id)
        guard TeamsChatServiceClient.hasNativeToken(creds) else { return nil }
        if let path = try? await TeamsChatServiceClient.downloadAttachment(
            remoteURL: remoteURL,
            filename: "reaction.png",
            credentials: creds
        ), !path.isEmpty {
            reactionImagePathCache[remoteURL] = path
            return path
        }
        return nil
    }

    public func refreshVisibleReactions(conversationID: UUID, visibleMessageIDs: Set<UUID>) async {
        guard selectedConversationID == conversationID,
              let conversation = selectedConversation,
              let account = account(for: conversation.accountID), !account.isDemo else { return }
        await nativeProtocols.refreshReactions(
            account: account, conversation: conversation,
            messages: messages.filter { visibleMessageIDs.contains($0.id) }
        )
    }

    // Reaction toggle moved to AppState+Reactions.swift

    public func setConversationArchived(_ conversation: Conversation, archived: Bool) async {
        await mutateConversation(conversation, field: .archived, value: archived)
    }

    public func setConversationPinned(_ conversation: Conversation, pinned: Bool) async {
        await mutateConversation(conversation, field: .pinned, value: pinned)
    }

    /// Sets or clears the per-chat auto-translate target language and persists it in SQLite.
    public func setAutoTranslateLanguage(_ language: String?, for conversation: Conversation) async {
        guard let store else { return }
        try? await store.setConversationAutoTranslate(conversationID: conversation.id, language: language)
        if let idx = conversations.firstIndex(where: { $0.id == conversation.id }) {
            conversations[idx].autoTranslateLanguage = language
        }
    }

    private func persistConversationMutation(_ conversation: Conversation, field: ConversationMutationField, value: Bool) async throws {
        guard let store else { return }
        switch field {
        case .archived: try await store.setConversationArchived(conversationID: conversation.id, archived: value)
        case .pinned: try await store.setConversationPinned(conversationID: conversation.id, pinned: value)
        }
    }

    private func mutateConversation(_ conversation: Conversation, field: ConversationMutationField, value: Bool) async {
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
                lastSyncBanner = "\(providerDisplayName(for: conversation.providerID)): Action failed: \(error.localizedDescription)"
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
                    lastSyncBanner = "\(providerDisplayName(for: conv.providerID)): Action failed: \(error.localizedDescription)"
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

    /// Load media as rows appear, including older messages outside the recent prefetch window.
    public func prefetchVisibleMedia(in message: Message) async {
        guard let selected = selectedConversation,
              joinedConversations(for: selected).contains(where: { $0.id == message.conversationID }) else { return }
        let maxVideoMB = UserDefaults.standard.object(forKey: "multum.videoPrefetchMaxMB") as? Int ?? 50
        let maxVideoBytes = Int64(max(0, maxVideoMB)) * 1_048_576
        for attachment in message.attachments {
            guard !Task.isCancelled, selectedConversationID == selected.id else { return }
            let isImage = AttachmentBubbleCard.isImageFile(attachment)
            let isAnimatedSticker = TGSStickerDecoder.isAnimatedSticker(filename: attachment.filename, mimeType: attachment.mimeType)
                && (attachment.byteSize == 0 || attachment.byteSize <= 2_000_000)
            let isVideo = AttachmentBubbleCard.isVideoFile(attachment)
                && maxVideoBytes > 0 && attachment.byteSize > 0 && attachment.byteSize <= maxVideoBytes
            guard isImage || isAnimatedSticker || isVideo,
                  attachment.remotePayload?.isEmpty == false,
                  attachmentErrorByID[attachment.id] == nil else { continue }
            _ = await downloadAttachment(message: message, attachment: attachment)
        }
    }

    private func scheduleMediaPrefetch(for conversationID: UUID) {
        if prefetchConversationID == conversationID, let existing = prefetchTask, !existing.isCancelled {
            return
        }
        prefetchTask?.cancel()
        prefetchConversationID = conversationID
        let recentMessages = Array(messages.suffix(25).reversed())
        var candidates: [(Message, MessageAttachment)] = []
        let maxVideoMB = UserDefaults.standard.object(forKey: "multum.videoPrefetchMaxMB") as? Int ?? 50
        let maxVideoBytes = Int64(max(0, maxVideoMB)) * 1_048_576
        for msg in recentMessages {
            for att in msg.attachments {
                let hasFile = att.localPath.map { !$0.isEmpty && FileManager.default.fileExists(atPath: $0) } ?? false
                let hasPayload = att.remotePayload.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
                guard !hasFile && hasPayload else { continue }
                let isImage = AttachmentBubbleCard.isImageFile(att)
                let isCompactPDF = att.mimeType.localizedCaseInsensitiveContains("pdf") && att.byteSize > 0 && att.byteSize <= 5_000_000
                let isAnimatedSticker = TGSStickerDecoder.isAnimatedSticker(filename: att.filename, mimeType: att.mimeType)
                    && (att.byteSize == 0 || att.byteSize <= 2_000_000)
                let isPrefetchableVideo = maxVideoBytes > 0
                    && AttachmentBubbleCard.isVideoFile(att)
                    && att.byteSize > 0
                    && att.byteSize <= maxVideoBytes
                if isImage || isCompactPDF || isAnimatedSticker || isPrefetchableVideo {
                    candidates.append((msg, att))
                    if candidates.count >= 8 { break }
                }
            }
            if candidates.count >= 8 { break }
        }
        guard !candidates.isEmpty else { return }

        prefetchTask = Task { @MainActor [weak self] in
            defer {
                if self?.prefetchConversationID == conversationID {
                    self?.prefetchTask = nil
                }
            }
            guard let self else { return }
            for (msg, att) in candidates {
            if Task.isCancelled || self.selectedConversationID != conversationID {
                break
            }
            _ = await self.downloadAttachment(message: msg, attachment: att)
        }
    }
}

    private func scheduleUnreadConversationsPrefetch() {
        let visibleIDs = Set(filteredConversations.prefix(20).map(\.id))
        let nowUnread = conversations
            .filter { conv in
                conv.unreadCount > 0
                    && !conv.isArchived
                    && conv.id != selectedConversationID
                    && !refreshingAccountIDs.contains(conv.accountID)
                    && unreadPrefetchTimestamps[conv.id] != conv.lastMessageAt
            }
            .sorted { lhs, rhs in
                let lhsVisible = visibleIDs.contains(lhs.id)
                let rhsVisible = visibleIDs.contains(rhs.id)
                if lhsVisible != rhsVisible { return lhsVisible }
                if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
                return lhs.lastMessageAt > rhs.lastMessageAt
            }
            .prefix(20)

        guard !nowUnread.isEmpty else { return }
        let queue = Array(nowUnread)
        let log = Logger(subsystem: "enotix.MultumChat", category: "MediaPrefetch")
        log.info("queue count=\(queue.count) titles=\(queue.prefix(5).map(\.title).joined(separator: ", "), privacy: .public)")
        unreadPrefetchTask?.cancel()
        unreadPrefetchTask = Task(priority: .medium) { @MainActor [weak self] in
            defer { self?.unreadPrefetchTask = nil }
            guard let self else { return }
            let maxVideoMB = UserDefaults.standard.object(forKey: "multum.videoPrefetchMaxMB") as? Int ?? 50
            let maxVideoBytes = Int64(max(0, maxVideoMB)) * 1_048_576
            for conv in queue {
                guard !Task.isCancelled else { break }
                // Priority 1: yield while the open chat is actively downloading media.
                while !self.downloadingAttachmentIDs.isEmpty && !Task.isCancelled {
                    log.info("yielding for downloadingAttachmentIDs count=\(self.downloadingAttachmentIDs.count)")
                    try? await Task.sleep(for: .milliseconds(300))
                }
                guard !Task.isCancelled else { break }
                if self.refreshingAccountIDs.contains(conv.accountID) {
                    log.info("skip refreshing conv=\(conv.title, privacy: .public)")
                    continue
                }
                guard let acc = self.account(for: conv.accountID), !acc.isDemo,
                      let store = self.store else { continue }

                log.info("start conv=\(conv.title, privacy: .public) unread=\(conv.unreadCount) beforeFetch")

                // Prefetch photos & compact videos for the newest unread messages in this chat.
                let recent = (try? await store.fetchMessages(conversationID: conv.id, limit: 15)) ?? []
                let totalAtts = recent.reduce(0) { $0 + $1.attachments.count }
                log.info("fetched conv=\(conv.title, privacy: .public) recent=\(recent.count) totalAtts=\(totalAtts) lastRemote=\(recent.last?.remoteID ?? "nil", privacy: .public)")
                var mediaCount = 0
                for msg in recent.reversed() {
                    guard !Task.isCancelled else { break }
                    for att in msg.attachments {
                        guard mediaCount < 6 else { break }
                        let hasFile = att.localPath.map { !$0.isEmpty && FileManager.default.fileExists(atPath: $0) } ?? false
                        let hasPayload = att.remotePayload.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
                        guard !hasFile && hasPayload else { continue }
                        let isImage = AttachmentBubbleCard.isImageFile(att)
                        let isVideo = maxVideoBytes > 0
                            && AttachmentBubbleCard.isVideoFile(att)
                            && att.byteSize > 0
                            && att.byteSize <= maxVideoBytes
                        log.info("att conv=\(conv.title, privacy: .public) msg=\(msg.remoteID, privacy: .public) file=\(att.filename, privacy: .public) isImage=\(isImage) isVideo=\(isVideo) bytes=\(att.byteSize) maxBytes=\(maxVideoBytes)")
                        if isImage || isVideo {
                            let res = await self.downloadAttachment(message: msg, attachment: att)
                            log.info("att done conv=\(conv.title, privacy: .public) msg=\(msg.remoteID, privacy: .public) ok=\(res != nil)")
                            mediaCount += 1
                        }
                    }
                }
                if !Task.isCancelled {
                    self.unreadPrefetchTimestamps[conv.id] = conv.lastMessageAt
                }

                // Yield between conversations to keep UI scrolling/input responsive.
                try? await Task.sleep(for: .milliseconds(450))
            }
        }
    }

    /// Attachments of the conversation's newest message (or latest photo/video gallery group) for chat list thumbnails.
    func latestMediaOnlyAttachments(conversationID: UUID) async -> [MessageAttachment] {
        guard let store else { return [] }
        let recent = (try? await store.fetchMessages(conversationID: conversationID, limit: 25)) ?? []
        let targetMessages: [Message]
        if let lastGroup = MediaGalleryGrouper.groupMessages(recent).last,
           lastGroup.isGallery {
            targetMessages = lastGroup.messages
        } else {
            targetMessages = recent.last.map { [$0] } ?? []
        }
        let missing = targetMessages.flatMap { msg in
            msg.attachments.compactMap { att -> (Message, MessageAttachment)? in
                let hasLocal = att.localPath.map { !$0.isEmpty && FileManager.default.fileExists(atPath: $0) } ?? false
                let hasPayload = att.remotePayload.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
                return (!hasLocal && hasPayload) ? (msg, att) : nil
            }
        }
        if !missing.isEmpty {
            Task { @MainActor [weak self] in
                guard let self else { return }
                for (msg, att) in missing.prefix(5) {
                    _ = await self.downloadAttachment(message: msg, attachment: att)
                }
            }
        }
        if let lastGroup = MediaGalleryGrouper.groupMessages(recent).last,
           lastGroup.isGallery {
            return lastGroup.messages.flatMap(\.attachments)
        }
        return (try? await store.latestMediaOnlyAttachments(conversationID: conversationID)) ?? []
    }

    public func resetDemoWorkspace() async {
        guard let store else { return }
        try? await store.clearDemoData()
        try? await DemoDataSeeder.seedDemoWorkspace(into: store)
        selectedConversationID = nil
        await reloadAll()
    }

    public func clearDemoData() async {
        guard let store else { return }
        try? await store.clearDemoData()
        selectedConversationID = nil
        await reloadAll()
    }

    // performSearch moved to AppState+Search.swift

    private static func formatGroupPreview(
        _ preview: String,
        senderName: String,
        isOutgoing: Bool,
        isGroup: Bool
    ) -> String {
        let trimmedPreview = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPreview.isEmpty else { return "" }
        guard isGroup else { return trimmedPreview }
        let sender = isOutgoing ? "You" : senderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sender.isEmpty else { return trimmedPreview }
        if trimmedPreview.hasPrefix("\(sender):") {
            return trimmedPreview
        }
        return "\(sender): \(trimmedPreview)"
    }

    // MARK: - Cache Management

    private static var attachmentsDirectoryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("MultumChat/Attachments", isDirectory: true)
    }

    public struct CacheUsage: Sendable, Equatable {
        public let attachmentsBytes: Int64
        public let sqliteBytes: Int64
    }

    public func computeCacheUsage() async -> CacheUsage {
        let attURL = Self.attachmentsDirectoryURL
        let dbPath = await store?.path
        return await Task.detached(priority: .utility) {
            let fm = FileManager.default
            var attBytes: Int64 = 0
            if let enumerator = fm.enumerator(
                at: attURL,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) {
                while let fileURL = enumerator.nextObject() as? URL {
                    guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                          values.isRegularFile == true,
                          let size = values.fileSize else { continue }
                    attBytes += Int64(size)
                }
            }

            var dbBytes: Int64 = 0
            if let dbPath {
                for candidate in [dbPath, dbPath + "-wal", dbPath + "-shm"] {
                    if let attrs = try? fm.attributesOfItem(atPath: candidate),
                       let size = attrs[.size] as? NSNumber {
                        dbBytes += size.int64Value
                    }
                }
            }
            return CacheUsage(attachmentsBytes: attBytes, sqliteBytes: dbBytes)
        }.value
    }

    public func clearAttachmentsCache() async {
        let attURL = Self.attachmentsDirectoryURL
        let prefix = attURL.path
        await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            if let items = try? fm.contentsOfDirectory(at: attURL, includingPropertiesForKeys: nil) {
                for item in items {
                    try? fm.removeItem(at: item)
                }
            }
            try? fm.createDirectory(at: attURL, withIntermediateDirectories: true)
        }.value

        try? await store?.clearLocalAttachmentPaths(under: prefix)

        // Update in-memory messages so open chats immediately drop stale file paths
        let fm = FileManager.default
        for idx in messages.indices {
            let msg = messages[idx]
            guard !msg.attachments.isEmpty else { continue }
            var changed = false
            let cleaned = msg.attachments.map { att -> MessageAttachment in
                guard let localPath = att.localPath,
                      localPath.hasPrefix(prefix) || !fm.fileExists(atPath: localPath) else {
                    return att
                }
                changed = true
                return MessageAttachment(
                    id: att.id,
                    filename: att.filename,
                    mimeType: att.mimeType,
                    byteSize: att.byteSize,
                    localPath: nil,
                    thumbnailPath: att.thumbnailPath.flatMap { path in
                        if path.hasPrefix(prefix) { return nil }
                        return fm.fileExists(atPath: path) ? path : nil
                    },
                    remotePayload: att.remotePayload,
                    isRoundVideo: att.isRoundVideo
                )
            }
            if changed {
                messages[idx] = msg.updatingAttachments(cleaned)
            }
        }
        mediaDownloadRevision &+= 1
    }

    public var activeTelegramWebApp: TelegramWebAppRequest?
    public var botAlertMessage: String?

    public func pressBotButton(
        conversation: Conversation,
        message: Message,
        button: MessageButton
    ) async {
        guard let account = accounts.first(where: { $0.id == conversation.accountID }) else { return }
        switch button.kind {
        case .callback:
            guard let dataBase64 = button.data, !dataBase64.isEmpty else { return }
            do {
                let answer = try await nativeProtocols.pressTelegramCallbackButton(
                    account: account,
                    conversation: conversation,
                    message: message,
                    dataBase64: dataBase64
                )
                if let text = answer.message, !text.isEmpty {
                    botAlertMessage = text
                }
                if let urlStr = answer.url, let url = URL(string: urlStr) {
                    #if os(macOS)
                    NSWorkspace.shared.open(url)
                    #elseif os(iOS)
                    await UIApplication.shared.open(url)
                    #endif
                }
            } catch {
                botAlertMessage = "Bot button error: \(error.localizedDescription)"
            }
        case .webApp:
            do {
                let session = try await nativeProtocols.requestTelegramWebView(
                    account: account,
                    conversation: conversation,
                    url: button.url ?? ""
                )
                if let webURL = URL(string: session.url) {
                    activeTelegramWebApp = TelegramWebAppRequest(
                        title: button.text.isEmpty ? conversation.title : button.text,
                        url: webURL,
                        botRemoteID: conversation.remoteID,
                        accountID: account.id
                    )
                }
            } catch {
                botAlertMessage = "Could not open Web App: \(error.localizedDescription)"
            }
        case .url:
            guard let urlStr = button.url, let url = URL(string: urlStr) else { return }
            #if os(macOS)
            NSWorkspace.shared.open(url)
            #elseif os(iOS)
            await UIApplication.shared.open(url)
            #endif
        case .reply:
            await sendMessage(text: button.text, targetConversation: conversation)
        case .switchInline, .unsupported:
            break
        }
    }

    public func openBotMenuWebApp(conversation: Conversation) async {
        guard let account = accounts.first(where: { $0.id == conversation.accountID }),
              account.providerID == .telegram else { return }
        do {
            let menuBtn = try await nativeProtocols.getTelegramBotMenuButton(
                account: account,
                conversation: conversation
            )
            let session = try await nativeProtocols.requestTelegramWebView(
                account: account,
                conversation: conversation,
                url: menuBtn?.url ?? ""
            )
            if let webURL = URL(string: session.url) {
                activeTelegramWebApp = TelegramWebAppRequest(
                    title: menuBtn?.text?.isEmpty == false ? (menuBtn?.text ?? conversation.title) : conversation.title,
                    url: webURL,
                    botRemoteID: conversation.remoteID,
                    accountID: account.id
                )
            }
        } catch {
            botAlertMessage = "Could not open Bot Web App: \(error.localizedDescription)"
        }
    }

    public func clearSQLiteCache() async {
        try? await store?.clearMessageCache()
        conversations = []
        messages = []
        selectedConversationID = nil
        mediaDownloadRevision &+= 1
        await syncNow()
    }

    private static func databasePath(fileName: String) -> String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("MultumChat/\(fileName)").path
    }
}
