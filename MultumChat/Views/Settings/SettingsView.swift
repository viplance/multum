import SwiftUI
import MultumCore
import MultumProviders

private enum SettingsTab: String, CaseIterable, Identifiable {
    case accounts = "Accounts"
    case config = "Config"
    case cache = "Cache"
    case ai = "AI"
    case system = "System"

    var id: String { rawValue }
    @MainActor var localizedTitle: String { L(rawValue) }
}

private enum CacheClearTarget: String, Identifiable {
    case attachments
    case sqlite
    var id: String { rawValue }
}

struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(LocalizationManager.self) private var localization
    @Environment(\.dismiss) private var dismiss
    var showsDoneButton: Bool = true
    @State private var selectedTab: SettingsTab = .accounts
    @State private var showingAddAccount = false
    @State private var editingAccount: Account?
    @State private var webAuthAccount: Account?
    @State private var nativeAuthAccount: Account?
    @AppStorage("multum.smartRepliesEnabled") private var smartRepliesEnabled = true
    @AppStorage("multum.videoPrefetchMaxMB") private var videoPrefetchMaxMB = 50
    @AppStorage("collapseLongMessages") private var collapseLongMessages = true
    @AppStorage("multum.autoPlayVideosEnabled") private var autoPlayVideosEnabled = true
    @AppStorage("multum.playVideosWithSound") private var playVideosWithSound = true
    @State private var cacheUsage: AppState.CacheUsage?
    @State private var isLoadingCache = false
    @State private var isClearingCache = false
    @State private var pendingCacheClear: CacheClearTarget?
    @AppStorage(ChatMediaPreviewCache.maxDiskCacheMBKey) private var previewCacheMaxMB = ChatMediaPreviewCache.defaultMaxDiskCacheMB
    @AppStorage(ChatMediaPreviewCache.maxDiskCacheAgeDaysKey) private var previewCacheMaxAgeDays = ChatMediaPreviewCache.defaultMaxDiskCacheAgeDays

    var body: some View {
        let content = VStack(spacing: 0) {
                if showsDoneButton {
                    PopupHeaderView(title: L("Settings")) { dismiss() }
                        .accessibilityIdentifier("settingsDoneButton")
                    Divider()
                }
                Picker(L("Settings Section"), selection: $selectedTab) {
                    ForEach(SettingsTab.allCases) { tab in
                        Text(tab.localizedTitle).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                Divider()

                switch selectedTab {
                case .accounts:
                    accountsTab
                case .config:
                    configTab
                case .cache:
                    cacheTab
                case .ai:
                    aiTab
                case .system:
                    intelligenceAndPerformanceTab
                }
            }
            .navigationTitle("")
            #if !os(macOS)
            .sheet(isPresented: $showingAddAccount) {
                AddAccountSheet()
                    .environment(appState)
            }
            #endif
            .sheet(item: $editingAccount) { account in
                AddAccountSheet(editingAccount: account)
                    .environment(appState)
            }
            .sheet(item: $nativeAuthAccount) { account in
                if let desc = appState.registry.descriptor(for: account.providerID),
                   desc.authStrategy == .qrOrPhone {
                    NativeProtocolAuthSheet(
                        accountID: account.id,
                        descriptor: desc,
                        manager: appState.nativeProtocols
                    ) { _, detectedID in
                        Task {
                            if !detectedID.isEmpty,
                               account.accountIdentifier.hasSuffix("Session") || account.accountIdentifier.isEmpty {
                                await appState.updateAccountIdentifier(accountID: account.id, identifier: detectedID)
                            }
                            appState.nativeProtocols.syncConversations(account: account)
                        }
                    }
                }
            }
            .sheet(item: $webAuthAccount) { account in
                if let desc = appState.registry.descriptor(for: account.providerID),
                   let loginURL = desc.webLoginURL {
                    WebAuthSheet(account: account, descriptor: desc, loginURL: loginURL) { cookies, detectedID, webView in
                        Task {
                            do {
                                try appState.keychain.update(for: account.id) { $0.cookies = cookies }
                            } catch {
                                appState.lastSyncBanner = String(format: L("Could not save account session: %@"), error.localizedDescription)
                                return
                            }
                            if let detectedID, !detectedID.isEmpty,
                               account.accountIdentifier.hasSuffix("Session") || account.accountIdentifier.isEmpty {
                                await appState.updateAccountIdentifier(accountID: account.id, identifier: detectedID)
                            }
                            if let webView {
                                appState.webBridge.adopt(webView: webView, for: account.id)
                            }
                            if account.providerID == .teams {
                                TeamsSessionRenewal.shared.clearFailure(for: account.id)
                            }
                            appState.markAccountConnected(account.id)
                            appState.syncWebAccount(id: account.id)
                        }
                    }
                }
            }
        #if os(macOS)
        return content
        #else
        return NavigationStack { content }
        #endif
    }

    private var accountsTab: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button {
                    showingAddAccount = true
                } label: {
                    Label(L("Add account"), systemImage: "plus.circle.fill")
                        .font(.headline)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .accessibilityIdentifier("settingsAddAccountButton")
                #if os(macOS)
                .popover(isPresented: $showingAddAccount, arrowEdge: .bottom) {
                    AddAccountSheet()
                        .environment(appState)
                }
                #endif
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            List {
                Section(L("Accounts (%d)", appState.accounts.count)) {
                    if appState.accounts.isEmpty {
                        Text(L("No accounts configured yet. Tap Add above to connect Email, Telegram, WhatsApp, Teams, Zoom, and more."))
                            .foregroundStyle(.secondary)
                    } else {
                        let providerOrder = appState.favoriteChats.providerOrder
                        let sortedAccounts = appState.accounts.sorted { lhs, rhs in
                            let li = providerOrder.firstIndex(of: lhs.providerID.rawValue) ?? Int.max
                            let ri = providerOrder.firstIndex(of: rhs.providerID.rawValue) ?? Int.max
                            if li != ri { return li < ri }
                            return lhs.displayName < rhs.displayName
                        }
                        ForEach(sortedAccounts) { account in
                            accountRow(account)
                        }
                    }
                }
            }
        }
    }

    private func accountRow(_ account: Account) -> some View {
        let descriptor = appState.registry.descriptor(for: account.providerID)
        return HStack(spacing: 12) {
            MessengerBadgeView(
                descriptor: descriptor,
                fallbackID: account.providerID,
                size: 32,
                isDimmed: !account.isActive || appState.isAccountDisconnected(account.id)
            )
            .saturation(account.isActive ? 1.0 : 0.0)
            .hoverTooltip(descriptor?.displayName ?? account.providerID.rawValue)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(account.displayName)
                        .font(.headline)
                    if account.isDemo {
                        Text("DEMO")
                            .font(.caption2.bold())
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.orange.opacity(0.2)))
                            .foregroundStyle(.orange)
                    }
                }
                Text("\(descriptor?.displayName ?? account.providerID.rawValue) · \(account.accountIdentifier)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            // Temporarily enable/disable the account while preserving its authorization
            Toggle(L("Active"), isOn: Binding(
                get: { account.isActive },
                set: { newValue in
                    Task {
                        await appState.setAccountActive(accountID: account.id, active: newValue)
                    }
                }
            ))
            #if os(macOS)
            .toggleStyle(.switch)
            .controlSize(.mini)
            #endif
            .labelsHidden()
            .hoverTooltip(account.isActive ? "Temporarily disable \(account.displayName) (keeps authorization)" : "Enable \(account.displayName)")

            if descriptor?.authStrategy == .qrOrPhone {
                Button {
                    Task { await appState.prepareAccountForNativeRelink(accountID: account.id) }
                    nativeAuthAccount = account
                } label: {
                    Image(systemName: "qrcode")
                }
                .buttonStyle(.borderless)
                .hoverTooltip(L("Connect or re-link %@ via QR code", descriptor?.displayName ?? L("account")))
            } else if descriptor?.webLoginURL != nil {
                Button {
                    webAuthAccount = account
                } label: {
                    Image(systemName: "globe")
                }
                .buttonStyle(.borderless)
                .hoverTooltip(L("Sign in or refresh %@ session", descriptor?.displayName ?? L("account")))
                .accessibilityIdentifier("accountWebSignIn.\(account.providerID.rawValue).\(account.id.uuidString)")
            } else if account.providerID == .email {
                Button {
                    editingAccount = account
                } label: {
                    Image(systemName: "person.badge.key")
                }
                .buttonStyle(.borderless)
                .hoverTooltip(L("Sign in again to %@", account.displayName))
                .accessibilityIdentifier("accountEmailSignIn.\(account.id.uuidString)")
            }

            Button {
                Task { await appState.refreshAccount(id: account.id) }
            } label: {
                if appState.refreshingAccountIDs.contains(account.id) {
                    MultumSpinnerView(height: 13)
                } else {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                }
            }
            .buttonStyle(.borderless)
            .disabled(account.isDemo || appState.refreshingAccountIDs.contains(account.id)
                      || appState.callCoordinator.activeSession?.accountID == account.id)
            .hoverTooltip(L("Clear local chat history and reload this account. Messages on the service are kept."))

            Button {
                editingAccount = account
            } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .hoverTooltip(L("Edit %@", account.displayName))

            Button(role: .destructive) {
                Task { await appState.deleteAccount(id: account.id) }
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .hoverTooltip(L("Remove %@ account", account.displayName))
        }
        .padding(.vertical, 4)
        .disabled(appState.refreshingAccountIDs.contains(account.id))
    }

    private var configTab: some View {
        @Bindable var loc = localization
        return Form {
            Section(L("Language")) {
                Picker(L("App Language"), selection: $loc.selectedLanguage) {
                    ForEach(AppLanguage.allCases) { lang in
                        Text(lang == .system ? L("System Default") : lang.nativeDisplayName)
                            .tag(lang)
                    }
                }
                Text(L("Choose the interface language or follow your macOS/iOS system language automatically."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(L("Messages")) {
                Toggle(L("Collapse long messages"), isOn: $collapseLongMessages)
                Text(L("Automatically collapse HTML emails and long messages to a compact preview."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(L("Video")) {
                HStack {
                    Text(L("Preload videos smaller than"))
                    Spacer()
                    TextField(
                        "",
                        text: Binding(
                            get: { String(videoPrefetchMaxMB) },
                            set: { newValue in
                                let digits = newValue.filter { $0.isASCII && $0.isNumber }
                                if digits.isEmpty {
                                    videoPrefetchMaxMB = 0
                                } else if let parsed = Int(digits) {
                                    videoPrefetchMaxMB = min(max(0, parsed), 500)
                                }
                            }
                        )
                    )
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 56)
                    #if os(macOS)
                    .textFieldStyle(.roundedBorder)
                    #else
                    .keyboardType(.numberPad)
                    #endif
                    Text(videoPrefetchMaxMB == 0 ? L("Off") : L("MB"))
                        .foregroundStyle(.secondary)
                    Stepper("", value: $videoPrefetchMaxMB, in: 0...500, step: 5)
                        .labelsHidden()
                }
                Text(L("Videos smaller than this size download automatically in chat. Set to 0 MB to disable."))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle(L("Auto-play videos"), isOn: $autoPlayVideosEnabled)
                Text(L("Automatically start playing downloaded videos inline and in the viewer."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle(L("Play immediately with sound"), isOn: $playVideosWithSound)
                Text(L("When disabled, automatic playback starts muted."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var cacheTab: some View {
        Form {
            Section(L("Local Cache")) {
                cacheRow(
                    title: L("Attachments"),
                    subtitle: L("Downloaded images, videos, and files. Deleted items will re-download when needed."),
                    bytes: cacheUsage?.attachmentsBytes,
                    target: .attachments
                )
                cacheRow(
                    title: L("SQLite Database"),
                    subtitle: L("Locally cached messages, conversations, and search index. Accounts stay signed in and re-sync automatically."),
                    bytes: cacheUsage?.sqliteBytes,
                    target: .sqlite
                )
            }
            Section(L("HEIC Preview Cache")) {
                Stepper(
                    "\(L("Max Size")): \(previewCacheMaxMB) MB",
                    value: $previewCacheMaxMB,
                    in: 64...2048,
                    step: 64
                )
                Stepper(
                    "\(L("Retention")): \(previewCacheMaxAgeDays) d",
                    value: $previewCacheMaxAgeDays,
                    in: 1...365,
                    step: 1
                )
                Button(L("Prune Expired Previews")) {
                    Task {
                        await ChatMediaPreviewCache.shared.pruneDiskCache()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task {
            await refreshCacheUsage()
        }
        .confirmationDialog(
            pendingCacheClear == .attachments ? L("Clear Attachments Cache?") : L("Clear SQLite Database?"),
            isPresented: Binding(
                get: { pendingCacheClear != nil },
                set: { if !$0 { pendingCacheClear = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = pendingCacheClear {
                Button(L("Clear"), role: .destructive) {
                    pendingCacheClear = nil
                    Task {
                        isClearingCache = true
                        switch target {
                        case .attachments:
                            await ChatMediaPreviewCache.shared.clearCache()
                            await appState.clearAttachmentsCache()
                        case .sqlite:
                            await appState.clearSQLiteCache()
                        }
                        await refreshCacheUsage()
                        isClearingCache = false
                    }
                }
            }
            Button(L("Cancel"), role: .cancel) {
                pendingCacheClear = nil
            }
        } message: {
            if pendingCacheClear == .attachments {
                Text(L("All downloaded media files will be removed from disk. Messages stay intact and media will re-download when opened."))
            } else {
                Text(L("All locally stored messages and conversations will be deleted and re-synced from your connected accounts. Your accounts remain signed in."))
            }
        }
    }

    private func cacheRow(title: String, subtitle: String, bytes: Int64?, target: CacheClearTarget) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.body.weight(.medium))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            if isLoadingCache || bytes == nil {
                MultumSpinnerView(height: 16)
                    .controlSize(.small)
            } else if let bytes {
                Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                    .font(.body.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Button(L("Clear"), role: .destructive) {
                pendingCacheClear = target
            }
            .buttonStyle(.bordered)
            .disabled(isClearingCache || (bytes ?? 0) == 0)
        }
        .padding(.vertical, 4)
    }

    private func refreshCacheUsage() async {
        isLoadingCache = true
        cacheUsage = await appState.computeCacheUsage()
        isLoadingCache = false
    }

    private var aiTab: some View {
        let activeID = appState.aiProviders.activeProviderID
        return Form {
            Section {
                Toggle(L("Show Smart Reply Chips"), isOn: $smartRepliesEnabled)
                    .onChange(of: smartRepliesEnabled) { _, enabled in
                        if enabled, let convID = appState.selectedConversationID, !appState.messages.isEmpty {
                            Task { await appState.updateSmartReplies(for: appState.messages, conversationID: convID) }
                        }
                    }
            }

            Section(L("On-Device AI")) {
                LabeledContent(L("AI Engine"), value: appState.engineStatusText)
                Text(L("When no cloud provider is active, all conversation summaries and quick-reply suggestions run 100% locally on your Apple device."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(L("Cloud AI Providers")) {
                ForEach(AIProviderID.allCases) { provider in
                    aiProviderCard(provider, isActive: activeID == provider, isDimmed: activeID != provider)
                }
                Text(L("When a cloud provider is active, selected chat text is sent to that provider for Summaries and Smart Replies. API keys are stored securely in your Keychain."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func aiProviderCard(_ provider: AIProviderID, isActive: Bool, isDimmed: Bool) -> some View {
        let manager = appState.aiProviders
        let state = manager.validationState(for: provider)
        let canActivate = manager.canActivate(provider)
        let keyBinding = Binding<String>(
            get: { manager.apiKey(for: provider) },
            set: { manager.updateAPIKey($0, for: provider) }
        )
        let modelBinding = Binding<String>(
            get: { manager.model(for: provider) },
            set: { manager.updateModel($0, for: provider) }
        )
        let activeBinding = Binding<Bool>(
            get: { isActive },
            set: { manager.setActiveProvider(provider, active: $0) }
        )

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                AIProviderBadgeView(provider: provider, size: 32, isDimmed: isDimmed)
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.displayName)
                        .font(.headline)
                    aiValidationStatusLabel(state)
                }
                Spacer()
                Toggle(L("Active"), isOn: activeBinding)
                    #if os(macOS)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    #endif
                    .labelsHidden()
                    .disabled(!isActive && !canActivate)
                    .hoverTooltip(
                        isActive
                            ? L("Disable %@", provider.displayName)
                            : (canActivate ? L("Enable %@", provider.displayName) : L("Enter a valid API key first"))
                    )
            }

            HStack(spacing: 8) {
                SecureField(L("API Key (%@)", provider.apiKeyPlaceholder), text: keyBinding)
                    #if os(macOS)
                    .textFieldStyle(.roundedBorder)
                    #endif
                Button {
                    manager.revalidateNow(for: provider)
                } label: {
                    if state == .validating {
                        MultumSpinnerView(height: 14)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.borderless)
                .disabled(manager.apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || state == .validating)
                .hoverTooltip(L("Validate API Key"))
            }

            Picker(L("Model"), selection: modelBinding) {
                ForEach(provider.availableModels) { option in
                    Text(option.label).tag(option.id)
                }
            }
        }
        .padding(.vertical, 6)
        .opacity(isDimmed ? 0.55 : 1.0)
        .saturation(isDimmed ? 0.0 : 1.0)
    }

    @ViewBuilder
    private func aiValidationStatusLabel(_ state: AIKeyValidationState) -> some View {
        switch state {
        case .idle:
            Text(L("Not configured"))
                .font(.caption)
                .foregroundStyle(.secondary)
        case .validating:
            HStack(spacing: 4) {
                MultumSpinnerView(height: 10)
                Text(L("Validating API key..."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .valid:
            Label(L("API key valid"), systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(2)
        }
    }

    private var intelligenceAndPerformanceTab: some View {
        Form {
            Section(L("Energy & Local Storage")) {
                LabeledContent(L("Database Profile"), value: appState.storageProfile.displayLabel)
                LabeledContent(L("Low Power Mode"), value: ProcessInfo.processInfo.isLowPowerModeEnabled ? "Active (60s sync)" : "Normal (15s sync)")
                LabeledContent(L("SQLite Mode"), value: "WAL + FTS5 Local Index")
                LabeledContent(L("Cached Records"), value: "\(appState.dbStats.accounts) accounts · \(appState.dbStats.conversations) chats · \(appState.dbStats.messages) msgs")
            }

            if appState.storageProfile == .demo || appState.accounts.contains(where: \.isDemo) {
                Section(L("Demo Workspace")) {
                    if appState.storageProfile == .demo {
                        Button(L("Reset / Load Demo Accounts & Chats")) {
                            Task { await appState.resetDemoWorkspace() }
                        }
                    }
                    Button(L("Remove Demo Data"), role: .destructive) {
                        Task { await appState.clearDemoData() }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
