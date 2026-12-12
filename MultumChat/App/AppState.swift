import Foundation
import Observation
import MultumCore
import MultumProviders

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

@MainActor
@Observable
public final class AppState {
    public private(set) var accounts: [Account] = []
    public private(set) var conversations: [Conversation] = []
    public var selectedConversationID: UUID?
    public private(set) var messages: [Message] = []
    public private(set) var ftsMatchIDs: Set<UUID>?

    public var searchText: String = "" {
        didSet {
            Task { await performSearch() }
        }
    }
    public var selectedProviderFilter: ProviderID? = nil
    public var showOnlyUnread: Bool = false

    public var replyTarget: Message?
    public var activeSummary: IntelligenceSummary?
    public var smartReplies: [String] = []
    public var isSummarizing: Bool = false
    public var isLoadingMessages: Bool = false
    public var isLoadingOlderMessages: Bool = false
    public private(set) var historyEndNoteByConversation: [UUID: String] = [:]
    public var isSyncing: Bool = false
    public var syncStatusMessage: String?
    public var lastSyncBanner: String?
    public var engineStatusText: String = "Apple On-Device Intelligence"
    public var dbStats: (accounts: Int, conversations: Int, messages: Int) = (0, 0, 0)
    public var isSettingsPresented: Bool = false

    public let storageProfile: StorageProfile
    public let callCoordinator = CallCoordinator()
    public let intelligenceEngine = LocalIntelligenceEngine()
    public let notificationCoordinator = NotificationCoordinator()
    public let webBridge = WebSessionBridge()
    public let registry = ProviderRegistry.shared
    public let keychain: KeychainStore

    private var store: SQLiteStore?
    private var syncCoordinator: SyncCoordinator?
    private var didBootstrap = false
    private var syncingAccountLabels: [UUID: String] = [:]
    private var lastOlderLoadByConversation: [UUID: Date] = [:]
    private var activeOlderLoadToken: UUID?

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

        do {
            let dbPath = Self.databasePath(fileName: storageProfile.databaseFileName)
            let sqlite = try SQLiteStore(path: dbPath)
            self.store = sqlite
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

            if selectedConversationID == nil, let first = filteredConversations.first {
                await selectConversation(first.id)
            }

            if storageProfile == .personal, accounts.contains(where: { !$0.isDemo }) {
                syncWebAccounts()
            }

            await syncCoordinator?.startPeriodicSync { [weak self] summary in
                Task { @MainActor in
                    guard let self else { return }
                    if summary.newMessages > 0 {
                        await self.reloadAll()
                    }
                }
            }
        } catch {
            lastSyncBanner = "Storage error: \(error.localizedDescription)"
        }
    }

    public var registeredDescriptors: [ProviderDescriptor] {
        registry.allDescriptors()
    }

    public var filteredConversations: [Conversation] {
        conversations.filter { conv in
            if let filter = selectedProviderFilter, conv.providerID != filter {
                return false
            }
            if showOnlyUnread && conv.unreadCount == 0 {
                return false
            }
            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !q.isEmpty {
                let inTitle = conv.title.localizedCaseInsensitiveContains(q)
                let inPreview = conv.lastMessagePreview.localizedCaseInsensitiveContains(q)
                let inFTS = ftsMatchIDs?.contains(conv.id) ?? false
                return inTitle || inPreview || inFTS
            }
            return true
        }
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

    public func reloadAll() async {
        guard let store else { return }
        do {
            accounts = try await store.fetchAccounts()
            conversations = try await store.fetchConversations()
            dbStats = try await store.statsSummary()
            if let selID = selectedConversationID {
                messages = try await store.fetchMessages(conversationID: selID, limit: 500)
                smartReplies = await intelligenceEngine.quickReplies(for: messages)
            }
        } catch {
            lastSyncBanner = error.localizedDescription
        }
    }

    public func selectConversation(_ id: UUID?) async {
        selectedConversationID = id
        replyTarget = nil
        activeSummary = nil
        isLoadingMessages = false
        isLoadingOlderMessages = false
        guard let id, let store else {
            messages = []
            smartReplies = []
            return
        }
        do {
            try await store.markConversationRead(conversationID: id)
            if let idx = conversations.firstIndex(where: { $0.id == id }) {
                conversations[idx].unreadCount = 0
            }
            messages = try await store.fetchMessages(conversationID: id, limit: 500)
            smartReplies = await intelligenceEngine.quickReplies(for: messages)

            if let conv = conversations.first(where: { $0.id == id }),
               let acc = account(for: conv.accountID),
               !acc.isDemo,
               let desc = registry.descriptor(for: acc.providerID) {
                if desc.webLoginURL != nil {
                    isLoadingMessages = true
                    webBridge.syncMessages(account: acc, conversation: conv, descriptor: desc) { [weak self] fetched in
                        guard let self else { return }
                        if self.selectedConversationID == id {
                            self.isLoadingMessages = false
                        }
                        guard !fetched.isEmpty else { return }
                        Task {
                            try? await store.upsertMessages(fetched)
                            if self.selectedConversationID == id {
                                self.messages = (try? await store.fetchMessages(conversationID: id, limit: 500)) ?? fetched
                                self.smartReplies = await self.intelligenceEngine.quickReplies(for: self.messages)
                            }
                        }
                    }
                } else if let provider = registry.provider(for: acc.providerID) {
                    isLoadingMessages = true
                    let creds = keychain.load(for: acc.id)
                    Task {
                        defer {
                            if self.selectedConversationID == id {
                                self.isLoadingMessages = false
                            }
                        }
                        do {
                            let fetched = try await provider.syncMessages(account: acc, conversation: conv, credentials: creds)
                            if !fetched.isEmpty {
                                try await store.upsertMessages(fetched)
                                if self.selectedConversationID == id {
                                    self.messages = (try? await store.fetchMessages(conversationID: id, limit: 500)) ?? fetched
                                    self.smartReplies = await self.intelligenceEngine.quickReplies(for: self.messages)
                                }
                            }
                        } catch {
                            self.lastSyncBanner = "\(desc.displayName) messages error: \(error.localizedDescription)"
                        }
                    }
                }
            }
        } catch {
            lastSyncBanner = error.localizedDescription
        }
    }

    public func loadOlderMessagesForSelectedConversation(force: Bool = false) {
        guard !isLoadingOlderMessages,
              !isLoadingMessages,
              let id = selectedConversationID,
              let store,
              let conv = conversations.first(where: { $0.id == id }),
              let acc = account(for: conv.accountID),
              !acc.isDemo,
              let desc = registry.descriptor(for: acc.providerID),
              desc.webLoginURL != nil else {
            return
        }

        if !force, let lastAttempt = lastOlderLoadByConversation[id],
           Date().timeIntervalSince(lastAttempt) < 2.5 {
            return
        }
        lastOlderLoadByConversation[id] = Date()
        isLoadingOlderMessages = true
        let token = UUID()
        activeOlderLoadToken = token

        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) { [weak self] in
            guard let self, self.activeOlderLoadToken == token else { return }
            self.isLoadingOlderMessages = false
            self.activeOlderLoadToken = nil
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
                    self.smartReplies = await self.intelligenceEngine.quickReplies(for: updated)
                    if updated.count > previousCount {
                        self.historyEndNoteByConversation.removeValue(forKey: id)
                    } else if result.reachedBeginning {
                        self.historyEndNoteByConversation[id] = result.note ?? "Beginning of synced history on this device."
                    }
                }
            }
        }
    }

    public func sendMessage(text: String, explicitReplyTo: Message? = nil, explicitSubject: String? = nil) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let conv = selectedConversation,
              let acc = account(for: conv.accountID),
              let store else { return }

        let targetReply = explicitReplyTo ?? replyTarget
        let credentials = keychain.load(for: acc.id)
        let provider = registry.provider(for: acc.providerID)

        do {
            let newMessage: Message
            if let provider {
                newMessage = try await provider.sendMessage(
                    account: acc,
                    conversation: conv,
                    body: trimmed,
                    replyTo: targetReply,
                    subject: explicitSubject,
                    credentials: credentials
                )
            } else {
                newMessage = Message(
                    conversationID: conv.id,
                    accountID: acc.id,
                    providerID: conv.providerID,
                    remoteID: UUID().uuidString,
                    senderID: acc.accountIdentifier,
                    senderName: "You",
                    senderAddress: conv.senderAddress,
                    body: trimmed,
                    subject: explicitSubject,
                    timestamp: Date(),
                    isOutgoing: true,
                    replyToMessageID: targetReply?.remoteID
                )
            }

            if !acc.isDemo, let desc = registry.descriptor(for: acc.providerID), desc.webLoginURL != nil {
                webBridge.sendMessage(account: acc, conversation: conv, body: trimmed, descriptor: desc) { _ in }
            }

            try await store.upsertMessages([newMessage])
            var updatedConv = conv
            updatedConv.lastMessageAt = newMessage.timestamp
            updatedConv.lastMessagePreview = trimmed
            try await store.upsertConversation(updatedConv)

            replyTarget = nil
            await reloadAll()
        } catch {
            lastSyncBanner = "Send failed: \(error.localizedDescription)"
        }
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
            await Task.detached(priority: .userInitiated) {
                try? keychainStore.save(creds, for: account.id)
            }.value

            try await store.upsertAccount(account)
            await reloadAll()

            if let desc = registry.descriptor(for: providerID), desc.webLoginURL != nil {
                syncWebAccount(account, descriptor: desc)
            } else if let provider = registry.provider(for: providerID) {
                let label = registry.descriptor(for: providerID)?.displayName ?? providerID.rawValue
                beginAccountSync(accountID: account.id, label: label)
                Task {
                    defer { self.endAccountSync(accountID: account.id) }
                    do {
                        let synced = try await provider.syncConversations(account: account, credentials: creds)
                        for conv in synced {
                            try await store.upsertConversation(conv)
                        }
                        await self.reloadAll()
                        if self.selectedConversationID == nil, let first = self.filteredConversations.first {
                            await self.selectConversation(first.id)
                        }
                    } catch {
                        self.lastSyncBanner = "\(label) sync error: \(error.localizedDescription)"
                    }
                }
            }
        } catch {
            lastSyncBanner = "Add account error: \(error.localizedDescription)"
        }
    }

    public func setNotificationsEnabled(accountID: UUID, enabled: Bool) async {
        guard let store else { return }
        do {
            try await store.setNotificationsEnabled(accountID: accountID, enabled: enabled)
            if let idx = accounts.firstIndex(where: { $0.id == accountID }) {
                accounts[idx].notificationsEnabled = enabled
            }
        } catch {
            lastSyncBanner = error.localizedDescription
        }
    }

    public func deleteAccount(id: UUID) async {
        guard let store else { return }
        endAccountSync(accountID: id)
        webBridge.evict(accountID: id)
        if let acc = account(for: id), let provider = registry.provider(for: acc.providerID) {
            await provider.disconnect(account: acc)
        }
        keychain.delete(for: id)
        try? await store.deleteAccount(id: id)
        if selectedConversation?.accountID == id {
            selectedConversationID = nil
            messages = []
        }
        await reloadAll()
    }

    public func syncNow() async {
        guard let syncCoordinator else { return }
        isSyncing = true
        defer { isSyncing = false }
        let summary = await syncCoordinator.syncAllAccounts()
        syncWebAccounts()
        await reloadAll()
        if !summary.errors.isEmpty {
            lastSyncBanner = summary.errors.joined(separator: "; ")
        }
    }

    public func syncWebAccounts() {
        let liveWebAccounts = accounts.filter { !$0.isDemo }
        for acc in liveWebAccounts {
            guard let desc = registry.descriptor(for: acc.providerID), desc.webLoginURL != nil else { continue }
            syncWebAccount(acc, descriptor: desc)
        }
    }

    public func syncWebAccount(id: UUID) {
        guard let acc = account(for: id),
              !acc.isDemo,
              let desc = registry.descriptor(for: acc.providerID),
              desc.webLoginURL != nil else { return }
        syncWebAccount(acc, descriptor: desc)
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

    private func beginAccountSync(accountID: UUID, label: String) {
        syncingAccountLabels[accountID] = label
        refreshSyncStatusMessage()
    }

    private func endAccountSync(accountID: UUID) {
        syncingAccountLabels.removeValue(forKey: accountID)
        refreshSyncStatusMessage()
    }

    private func refreshSyncStatusMessage() {
        let labels = Array(syncingAccountLabels.values).sorted()
        if labels.isEmpty {
            syncStatusMessage = nil
        } else {
            syncStatusMessage = "Syncing \(labels.joined(separator: ", ")) chats..."
        }
    }

    private func syncWebAccount(_ account: Account, descriptor: ProviderDescriptor) {
        guard let store else { return }
        beginAccountSync(accountID: account.id, label: descriptor.displayName)

        webBridge.syncConversations(account: account, descriptor: descriptor) { [weak self] result in
            guard let self else { return }
            self.endAccountSync(accountID: account.id)
            if let note = result.statusNote {
                self.lastSyncBanner = note
            }
            guard !result.conversations.isEmpty else { return }

            self.lastSyncBanner = nil
            Task {
                for conv in result.conversations {
                    try? await store.upsertConversation(conv)
                }
                await self.reloadAll()

                if self.selectedConversationID == nil, let first = self.filteredConversations.first {
                    await self.selectConversation(first.id)
                } else if let selID = self.selectedConversationID, self.messages.isEmpty {
                    await self.selectConversation(selID)
                }
            }
        }
    }

    public func summarizeSelectedConversation() async {
        guard let conv = selectedConversation else { return }
        isSummarizing = true
        defer { isSummarizing = false }
        let result = await intelligenceEngine.summarize(messages: messages, conversationTitle: conv.title)
        activeSummary = result
        smartReplies = result.suggestedReplies
    }

    public func startCall(mediaKind: CallMediaKind) async {
        guard let conv = selectedConversation,
              let acc = account(for: conv.accountID) else { return }
        let provider = registry.provider(for: acc.providerID)
        let creds = keychain.load(for: acc.id)
        do {
            try await callCoordinator.startCall(
                account: acc,
                conversation: conv,
                mediaKind: mediaKind,
                provider: provider,
                credentials: creds
            )
        } catch {
            lastSyncBanner = error.localizedDescription
        }
    }

    public func resetDemoWorkspace() async {
        guard let store else { return }
        try? await store.clearDemoData()
        try? await DemoDataSeeder.seedDemoWorkspace(into: store)
        selectedConversationID = nil
        await reloadAll()
        if let first = filteredConversations.first {
            await selectConversation(first.id)
        }
    }

    public func clearDemoData() async {
        guard let store else { return }
        try? await store.clearDemoData()
        selectedConversationID = nil
        await reloadAll()
    }

    private func performSearch() async {
        guard let store else { return }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty {
            ftsMatchIDs = nil
            return
        }
        ftsMatchIDs = try? await store.searchConversationIDs(query: q)
    }

    private static func databasePath(fileName: String) -> String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("MultumChat/\(fileName)").path
    }
}
