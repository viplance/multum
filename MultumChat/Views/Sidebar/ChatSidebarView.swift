import OSLog
import SwiftUI
import MultumCore
import MultumProviders
import UniformTypeIdentifiers

private let forwardDropLog = Logger(subsystem: "enotix.MultumChat", category: "ForwardDrop")
#if os(macOS)
import AppKit
#endif

private final class SidebarInteractionState {
    var hoveredConversationID: UUID?
}

struct ChatSidebarView: View {
    private struct RecoveryTarget: Identifiable {
        let account: Account
        let conversation: Conversation
        var id: UUID { conversation.id }
    }
    @State private var recoveryTarget: RecoveryTarget?
    @Environment(AppState.self) private var appState
    @State private var showingArchivedChats = false
    @State private var activeParentConversation: Conversation?
    @State private var joinTargetConversation: Conversation? = nil
    @State private var isSearchExpanded = false
    @State private var showingCalendar = false
    @State private var dropTargetedConversationID: UUID? = nil
    @State private var swipedConversationID: UUID? = nil
    @State private var visibleChatLimit = 80
    @State private var interactionState = SidebarInteractionState()
    @State private var swipeScrollMonitor: Any? = nil
    @State private var showSyncSpinner = false
    @State private var syncSpinnerShownAt: Date? = nil
    @State private var syncSpinnerHideTask: Task<Void, Never>? = nil
    @FocusState private var isSearchFocused: Bool

    @State private var draggingProviderID: String?
    @State private var draggingFavoriteKey: String?

    private var connectedDescriptors: [ProviderDescriptor] {
        let connectedIDs = Set(
            appState.accounts
                .filter { $0.isActive && !appState.isAccountDisconnected($0.id) }
                .map(\.providerID)
        )
        let order = appState.favoriteChats.providerOrder
        return appState.registeredDescriptors
            .filter { connectedIDs.contains($0.id) }
            .sorted { lhs, rhs in
                let li = order.firstIndex(of: lhs.id.rawValue) ?? Int.max
                let ri = order.firstIndex(of: rhs.id.rawValue) ?? Int.max
                if li != ri { return li < ri }
                return lhs.displayName < rhs.displayName
            }
    }

    var body: some View {
        @Bindable var state = appState

        ScrollViewReader { scrollProxy in
            List(selection: Binding(
                get: { appState.selectedConversationID },
                set: { newID in
                    // List may transiently drop selection while sync reorders rows
                    // or changes the representative of a joined conversation.
                    // Only an actual chat selection should replace the detail pane.
                    guard let newID else { return }
                    Task { await appState.selectConversation(newID) }
                }
            )) {
                if let opening = appState.openingPersonalConversation {
                    HStack(spacing: 10) {
                        Text(opening.title).lineLimit(1)
                        Spacer()
                        if appState.personalConversationOpeningError == nil {
                            MultumSpinnerView(height: 12)
                        } else {
                            Image(systemName: "exclamationmark.circle").foregroundStyle(.secondary)
                        }
                    }
                    .tag(opening.id)
                }
                if let parent = activeParentConversation {
                    let topics = appState.subchats(for: parent)
                    if topics.isEmpty && appState.isLoadingSubchats {
                        HStack(spacing: 8) {
                            MultumSpinnerView(height: 12)
                            Text("Loading topics...")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 12)
                    } else if topics.isEmpty {
                        Text("No topics")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 12)
                    } else {
                        ForEach(topics) { topic in
                            chatRow(for: topic)
                        }
                    }
                } else if showingArchivedChats {
                    if appState.archivedConversations.isEmpty {
                        Text(L("No archived chats"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 12)
                    } else {
                        ForEach(appState.archivedConversations) { conv in
                            chatRow(for: conv)
                        }
                    }
                } else {
                    if !appState.archivedConversations.isEmpty && !appState.showOnlyUnread && appState.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                showingArchivedChats = true
                                appState.isSearchingArchived = true
                            }
                        } label: {
                            ArchivedFolderRowView(
                                archivedCount: appState.archivedConversations.count,
                                unreadCount: appState.archivedUnreadCount,
                                previewTitles: appState.archivedConversations.prefix(3).map(\.title).joined(separator: ", ")
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    let active = appState.activeConversations
                    let visibleActive = Array(active.prefix(visibleChatLimit))
                    ForEach(visibleActive) { conv in
                        chatRow(for: conv)
                            .onAppear {
                                if conv.id == visibleActive.last?.id, visibleChatLimit < active.count {
                                    visibleChatLimit += 50
                                }
                            }
                    }
                }
            }
            .listStyle(.sidebar)
            .safeAreaInset(edge: .top, spacing: 0) {
                sidebarHeaderControls
            }
            .onChange(of: showingArchivedChats) { _, isArchived in
                appState.isSearchingArchived = isArchived
            }
            .onAppear {
                appState.isSearchingArchived = showingArchivedChats
                updateSyncSpinnerVisibility(isSyncing: !appState.visibleSyncingNotices.isEmpty)
                #if os(macOS)
                if swipeScrollMonitor == nil {
                    swipeScrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
                        guard let rowID = interactionState.hoveredConversationID else { return event }
                        let dx = event.scrollingDeltaX
                        let dy = event.scrollingDeltaY
                        guard abs(dx) > abs(dy) * 0.9, abs(dx) > 4 else { return event }
                        if dx < 0, swipedConversationID != rowID {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                swipedConversationID = rowID
                            }
                            return nil
                        } else if dx > 0, swipedConversationID == rowID {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                swipedConversationID = nil
                            }
                            return nil
                        }
                        return event
                    }
                }
                #endif
            }
            .onDisappear {
                #if os(macOS)
                if let monitor = swipeScrollMonitor {
                    NSEvent.removeMonitor(monitor)
                    swipeScrollMonitor = nil
                }
                #endif
            }
            .onChange(of: appState.visibleSyncingNotices.isEmpty) { _, isEmpty in
                updateSyncSpinnerVisibility(isSyncing: !isEmpty)
            }
            .onChange(of: appState.selectedConversationID) { _, _ in
                dropTargetedConversationID = nil
            }
            .onChange(of: appState.archivedConversations.count) { _, newCount in
                if newCount == 0 && showingArchivedChats && appState.searchText.isEmpty && appState.selectedProviderFilter == nil && !appState.showOnlyUnread {
                    showingArchivedChats = false
                }
            }
            .onChange(of: appState.searchText) { _, _ in
                let firstID: UUID?
                if let parent = activeParentConversation {
                    firstID = appState.subchats(for: parent).first?.id
                } else if showingArchivedChats {
                    firstID = appState.archivedConversations.first?.id
                } else {
                    firstID = appState.activeConversations.first?.id
                }
                if let firstID {
                    scrollProxy.scrollTo(firstID, anchor: .top)
                }
            }
        }
        .sheet(item: $joinTargetConversation) { target in
            JoinContactsSheet(primaryConversation: target)
        }
        .sheet(item: $recoveryTarget) { target in
            if let provider = appState.registry.provider(for: target.account.providerID) as? any WebAccountRecoveryProviding,
               let descriptor = appState.registry.descriptor(for: target.account.providerID) {
                let recovery = provider.makeWebRecovery(account: target.account, conversation: target.conversation)
                WebAuthSheet(account: target.account, descriptor: descriptor, loginURL: recovery.url, recoverySession: recovery) { _, _, _ in
                    Task { await appState.retrySelectedMessageLoad() }
                }
            }
        }
        .navigationTitle("")
        .toolbar {
            syncToolbarContent
        }
    }

    private func collapseSearch() {
        appState.searchText = ""
        isSearchFocused = false
        withAnimation(.easeInOut(duration: 0.16)) {
            isSearchExpanded = false
        }
    }

    @ViewBuilder
    private var sidebarHeaderControls: some View {
        @Bindable var state = appState

        VStack(spacing: 0) {
            if isSearchExpanded {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    TextField(L("Search chats & emails"), text: $state.searchText)
                        .textFieldStyle(.plain)
                        .font(.subheadline)
                        .focused($isSearchFocused)
                        #if os(macOS)
                        .onExitCommand {
                            collapseSearch()
                        }
                        #endif

                    Button {
                        collapseSearch()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .hoverTooltip(L("Close search"))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.secondary.opacity(0.14))
                )
                .padding(.horizontal, 12)
                .padding(.top, 3)
                .padding(.bottom, 7)
                .transition(.opacity.combined(with: .move(edge: .trailing)))
            } else {
                HStack(spacing: 6) {
                    HStack(spacing: 6) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                isSearchExpanded = true
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                isSearchFocused = true
                            }
                        } label: {
                            Image(systemName: "magnifyingglass")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(appState.searchText.isEmpty ? Color.primary : Color.white)
                                .frame(width: 26, height: 24)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(appState.searchText.isEmpty ? Color.secondary.opacity(0.14) : Color.accentColor)
                                )
                        }
                        .buttonStyle(.plain)
                        .hoverTooltip(L("Search chats & emails"))

                        FilterChip(
                            title: L("All"),
                            isSelected: appState.selectedProviderFilter == nil && !appState.showOnlyUnread
                        ) {
                            appState.selectedProviderFilter = nil
                            appState.showOnlyUnread = false
                        }
                        .hoverTooltip(L("All chats"))

                        FilterChip(
                            title: L("Unread"),
                            isSelected: appState.showOnlyUnread
                        ) {
                            appState.showOnlyUnread.toggle()
                        }
                        .hoverTooltip(L("Unread chats"))
                    }
                    .padding(.leading, 12)
                    .padding(.top, 4)
                    .padding(.bottom, 8)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(connectedDescriptors) { desc in
                                let isSelected = appState.selectedProviderFilter == desc.id
                                Button {
                                    appState.selectedProviderFilter = isSelected ? nil : desc.id
                                } label: {
                                    MessengerBadgeView(
                                        descriptor: desc,
                                        fallbackID: desc.id,
                                        size: 24,
                                        isDimmed: appState.isProviderDisconnected(desc.id)
                                    )
                                    .saturation(appState.selectedProviderFilter == nil || isSelected ? 1.0 : 0.0)
                                    .opacity(appState.selectedProviderFilter == nil || isSelected ? 1.0 : 0.65)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(desc.displayName)
                                .hoverTooltip(desc.displayName)
                                .onLongPressGesture(minimumDuration: 2.0) {
                                    draggingProviderID = desc.id.rawValue
                                }
                                .onDrag {
                                    let id = desc.id.rawValue
                                    draggingProviderID = id
                                    return NSItemProvider(object: "provider:\(id)" as NSString)
                                }
                                .onDrop(
                                    of: [.text],
                                    delegate: SidebarReorderDropDelegate(
                                        targetID: desc.id.rawValue,
                                        getDraggingID: { draggingProviderID },
                                        clearDragging: { draggingProviderID = nil },
                                        onMove: { fromID, toID in
                                            let currentOrder = connectedDescriptors.map { $0.id.rawValue }
                                            withAnimation(.easeInOut(duration: 0.16)) {
                                                appState.favoriteChats.moveProvider(fromID: fromID, toID: toID, currentOrder: currentOrder)
                                            }
                                        }
                                    )
                                )
                            }
                        }
                        .padding(.trailing, 12)
                        .padding(.top, 4)
                        .padding(.bottom, 8)
                    }
                }
                .accessibilityIdentifier("sidebarFilterBar")
            }

            if !appState.favoriteConversations.isEmpty {
                Divider()
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        let selectedFavID = appState.selectedConversationID
                        let hasSelectedFavorite = selectedFavID.map { id in
                            appState.favoriteConversations.contains(where: { $0.id == id })
                        } ?? false
                        ForEach(appState.favoriteConversations) { fav in
                            let desc = appState.registry.descriptor(for: fav.providerID)
                            let isSelected = selectedFavID == fav.id
                            let isDimmedBySelection = hasSelectedFavorite && !isSelected
                            let isDisconnected = appState.isAccountDisconnected(fav.accountID)
                            let presenceColor: Color? = {
                                guard !isDisconnected, !fav.isGroup else { return nil }
                                switch appState.joinedPresence(for: fav) {
                                case .online: return .green
                                case .away: return .yellow
                                case .busy: return Color(.sRGB, red: 1, green: 0, blue: 0, opacity: 1)
                                case .offline, .unknown: return nil
                                }
                            }()
                            Button {
                                Task { await appState.selectConversation(fav.id) }
                            } label: {
                                ConversationAvatarView(
                                    avatarURL: fav.avatarURL,
                                    title: fav.title,
                                    isGroup: fav.isGroup,
                                    brandColorHex: desc?.brandColorHex ?? "#6E7781",
                                    size: 32
                                )
                                .saturation(isDimmedBySelection ? 0.0 : 1.0)
                                .overlay {
                                    if let ringColor = presenceColor {
                                        Circle()
                                            .strokeBorder(ringColor, lineWidth: 2.5)
                                    }
                                }
                                .overlay {
                                    if dropTargetedConversationID == fav.id {
                                        Circle()
                                            .strokeBorder(Color.accentColor, lineWidth: 2.5)
                                    }
                                }
                                .opacity(isDimmedBySelection ? 0.55 : 1.0)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(fav.title)
                            .hoverTooltip(fav.title)
                            .onDrag {
                                let key = "\(fav.providerID.rawValue):\(fav.remoteID)"
                                draggingFavoriteKey = key
                                return NSItemProvider(object: "favorite:\(key)" as NSString)
                            }
                            .onDrop(
                                of: [UTType.text, UTType.plainText, UTType.utf8PlainText],
                                delegate: SidebarReorderDropDelegate(
                                    targetID: "\(fav.providerID.rawValue):\(fav.remoteID)",
                                    getDraggingID: { draggingFavoriteKey },
                                    clearDragging: { draggingFavoriteKey = nil },
                                    onMove: { fromKey, toKey in
                                        withAnimation(.easeInOut(duration: 0.16)) {
                                            appState.favoriteChats.move(fromKey: fromKey, toKey: toKey)
                                        }
                                    },
                                    onTargetChanged: { targeted in
                                        if targeted {
                                            dropTargetedConversationID = fav.id
                                        } else if dropTargetedConversationID == fav.id {
                                            dropTargetedConversationID = nil
                                        }
                                    },
                                    onForwardDrop: { payload, sendImmediately in
                                        Task {
                                            await appState.stageForwardDraft(
                                                messageIDs: payload.messageIDs,
                                                attachmentRefs: payload.attachments,
                                                into: fav,
                                                sendImmediately: sendImmediately
                                            )
                                        }
                                    }
                                )
                            )
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
                .accessibilityIdentifier("sidebarFavoritesBar")
            }

            Divider()

            if let note = appState.lastSyncBanner {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle")
                            .foregroundStyle(.orange)
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .layoutPriority(1)
                        Spacer()
                        Button {
                            appState.lastSyncBanner = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    if let conversation = appState.selectedConversation,
                       appState.messageRecoveryConversationID == conversation.id,
                       let account = appState.account(for: conversation.accountID),
                       appState.registry.provider(for: account.providerID) is any WebAccountRecoveryProviding {
                        Button(L("Unlock messages")) { recoveryTarget = RecoveryTarget(account: account, conversation: conversation) }
                            .font(.caption)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.08))
                .accessibilityIdentifier("sidebarSyncBanner")
                Divider()
            }

            if let parent = activeParentConversation {
                HStack(spacing: 8) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            activeParentConversation = nil
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                            Text(showingArchivedChats ? "Archived" : "Chats")
                        }
                        .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.borderless)

                    Spacer()

                    Text(parent.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.bar)
                Divider()
            } else if showingArchivedChats {
                HStack(spacing: 8) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            showingArchivedChats = false
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                            Text("Chats")
                        }
                        .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.borderless)

                    Spacer()

                    Label(L("Archived (%d)", appState.archivedConversations.count), systemImage: "archivebox.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.bar)
                Divider()
            }
        }
        .background(.bar)
    }

    @ToolbarContentBuilder
    private var syncToolbarContent: some ToolbarContent {
        #if os(macOS)
        if #available(macOS 26.0, *) {
            if showSyncSpinner {
                ToolbarItem(placement: .automatic) {
                    syncActivityBadge
                }
                .sharedBackgroundVisibility(.hidden)
            }
            ToolbarItem(placement: .automatic) {
                actionToolbarButtons
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            if showSyncSpinner {
                ToolbarItem(placement: .automatic) {
                    syncActivityBadge
                }
            }
            ToolbarItem(placement: .automatic) {
                actionToolbarButtons
            }
        }
        #else
        if #available(iOS 26.0, *) {
            if showSyncSpinner {
                ToolbarItem(placement: .topBarTrailing) {
                    syncActivityBadge
                }
                .sharedBackgroundVisibility(.hidden)
            }
            ToolbarItem(placement: .topBarTrailing) {
                actionToolbarButtons
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            if showSyncSpinner {
                ToolbarItem(placement: .topBarTrailing) {
                    syncActivityBadge
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                actionToolbarButtons
            }
        }
        #endif
    }

    private var syncActivityBadge: some View {
        let tooltip = appState.visibleSyncingNotices
            .map(\.detail)
            .joined(separator: "\n")
        return MultumSpinnerView(height: 17)
            .frame(height: 20)
            .padding(.trailing, 8)
            .hoverTooltip(tooltip)
    }

    private func updateSyncSpinnerVisibility(isSyncing: Bool) {
        if isSyncing {
            syncSpinnerHideTask?.cancel()
            syncSpinnerHideTask = nil
            if !showSyncSpinner {
                showSyncSpinner = true
                syncSpinnerShownAt = Date()
            }
        } else if showSyncSpinner, syncSpinnerHideTask == nil {
            let cycleDuration: TimeInterval = 2.4
            let elapsed = Date().timeIntervalSince(syncSpinnerShownAt ?? Date())
            let remainder = elapsed.truncatingRemainder(dividingBy: cycleDuration)
            // Land in the blank gap (0.90..1.0 of the cycle) so the next loop never peeks through.
            let delay = max(0, cycleDuration * 0.95 - remainder)
            syncSpinnerHideTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                if appState.visibleSyncingNotices.isEmpty {
                    showSyncSpinner = false
                    syncSpinnerShownAt = nil
                }
                syncSpinnerHideTask = nil
            }
        }
    }

    private var actionToolbarButtons: some View {
        HStack(spacing: 10) {
            Button { showingCalendar.toggle() } label: {
                Image(systemName: "calendar")
                    .font(.system(size: 16))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .fixedSize()
            .accessibilityLabel(L("Calendar"))
            .accessibilityIdentifier("sidebarCalendarButton")
            .hoverTooltip(L("Calendar"))
            .popover(isPresented: $showingCalendar, arrowEdge: .bottom) {
                CalendarAgendaView()
                    .environment(appState)
                    .environment(\.locale, LocalizationManager.shared.effectiveLocale)
                    #if os(macOS)
                    .frame(width: 440, height: 560)
                    #else
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    #endif
            }
            Button {
                appState.isSettingsPresented = true
            } label: {
                Image(systemName: "gearshape.fill")
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.borderless)
            .fixedSize()
            #if os(macOS)
            .popover(isPresented: Bindable(appState).isSettingsPresented, arrowEdge: .bottom) {
                SettingsView()
                    .environment(appState)
                    .frame(width: 490, height: 560)
            }
            #endif
            .accessibilityIdentifier("sidebarSettingsButton")
            .hoverTooltip(L("Accounts & Settings"))
        }
        .fixedSize()
    }

    @ViewBuilder
    private func chatRow(for conv: Conversation) -> some View {
        let joinedMembers = appState.joinedConversations(for: conv)
        let selectedProvider = appState.selectedJoinedProvider(for: conv)
        let displayConv = appState.joinedDisplayConversation(for: conv)
        let selectionID = appState.selectedConversationID.flatMap { selected in
            joinedMembers.contains(where: { $0.id == selected }) ? selected : nil
        } ?? conv.id
        let badges = joinedMembers.map { member in
            JoinedMessengerBadgesView.Entry(
                id: member.id,
                descriptor: appState.registry.descriptor(for: member.providerID),
                providerID: member.providerID,
                isDisconnected: appState.isAccountDisconnected(member.accountID),
                presence: .unknown,
                isFilteredOut: selectedProvider != nil && member.providerID != selectedProvider
            )
        }
        let rowContent = ChatRowView(
            conversation: displayConv,
            descriptor: appState.registry.descriptor(for: conv.providerID),
            accountLabel: appState.hasMultipleAccounts(for: conv.providerID)
                ? appState.account(for: conv.accountID)?.displayName
                : nil,
            isDisconnected: appState.isAccountDisconnected(conv.accountID),
            joinedBadges: badges,
            combinedPresence: appState.joinedPresence(for: conv),
            isSwiped: swipedConversationID == conv.id,
            isFavorite: appState.isFavoriteConversation(conv),
            hasUnreadMention: appState.hasUnreadMention(for: conv),
            onFavorite: {
                appState.toggleFavoriteConversation(conv)
            },
            onPin: {
                Task { await appState.setConversationPinned(conv, pinned: !conv.isPinned) }
            },
            onArchive: {
                Task { await appState.setConversationArchived(conv, archived: !conv.isArchived) }
            },
            onJoin: {
                joinTargetConversation = conv
            },
            onSeparate: appState.isJoinedConversation(conv) ? {
                Task { await appState.separateJoinedGroup(containing: conv) }
            } : nil,
            onCloseSwipe: {
                withAnimation(.easeOut(duration: 0.16)) {
                    if swipedConversationID == conv.id { swipedConversationID = nil }
                }
            }
        )

        // Give List a constant row count without inspecting every row body.
        HStack(spacing: 0) {
            if conv.hasSubchats {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        activeParentConversation = conv
                    }
                    Task { await appState.loadSubchats(for: conv) }
                } label: {
                    rowContent
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                rowContent
                    .tag(selectionID)
            }
        }
        .tag(selectionID)
        .contextMenu {
            Button {
                appState.toggleFavoriteConversation(conv)
            } label: {
                Label(
                    appState.isFavoriteConversation(conv) ? L("Remove from Favorites") : L("Add to Favorites"),
                    systemImage: appState.isFavoriteConversation(conv) ? "star.slash" : "star"
                )
            }

            Button {
                Task { await appState.setConversationPinned(conv, pinned: !conv.isPinned) }
            } label: {
                Label(
                    conv.isPinned ? L("Unpin Chat") : L("Pin Chat"),
                    systemImage: conv.isPinned ? "pin.slash" : "pin"
                )
            }

            Button {
                joinTargetConversation = conv
            } label: {
                Label(L("Join"), systemImage: "person.2.badge.plus")
            }

            if appState.isJoinedConversation(conv) {
                Button(role: .destructive) {
                    Task { await appState.separateJoinedGroup(containing: conv) }
                } label: {
                    Label(L("Separate Chats"), systemImage: "link.badge.plus")
                }
            }

            Divider()

            Button {
                Task { await appState.setConversationArchived(conv, archived: !conv.isArchived) }
            } label: {
                Label(
                    conv.isArchived ? "Unarchive" : "Move to Archive",
                    systemImage: conv.isArchived ? "tray.and.arrow.up" : "archivebox"
                )
            }
        }
        .onHover { hovering in
            if hovering {
                interactionState.hoveredConversationID = conv.id
            } else if interactionState.hoveredConversationID == conv.id {
                interactionState.hoveredConversationID = nil
            }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 18)
                .onEnded { value in
                    let dx = value.translation.width
                    let dy = value.translation.height
                    guard abs(dx) > abs(dy) * 1.5, abs(dx) > 28 else { return }
                    withAnimation(.easeOut(duration: 0.16)) {
                        if dx < 0 {
                            swipedConversationID = conv.id
                        } else if swipedConversationID == conv.id {
                            swipedConversationID = nil
                        }
                    }
                }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    dropTargetedConversationID == conv.id ? Color.accentColor : Color.clear,
                    lineWidth: 2
                )
        )
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(dropTargetedConversationID == conv.id ? Color.accentColor.opacity(0.12) : Color.clear)
        )
        #if os(macOS)
        .onDrop(of: [UTType.fileURL, UTType.text], delegate: ForwardChatDropDelegate(
            isTargeted: Binding(
                get: { dropTargetedConversationID == conv.id },
                set: { targeted in
                    if targeted { dropTargetedConversationID = conv.id }
                    else if dropTargetedConversationID == conv.id { dropTargetedConversationID = nil }
                }
            ),
            onDrop: { payload, immediately in
                Task {
                    await appState.stageForwardDraft(
                        messageIDs: payload.messageIDs,
                        attachmentRefs: payload.attachments,
                        into: conv,
                        sendImmediately: immediately
                    )
                }
            },
            onDropFiles: { urls in
                guard !urls.isEmpty else { return }
                Task {
                    await appState.selectConversation(conv.id)
                    appState.pendingStagedDraft = StagedForwardDraft(
                        conversationID: conv.id,
                        text: "",
                        fileURLs: urls
                    )
                }
            }
        ))
        #else
        .dropDestination(for: String.self) { items, _ in
            guard let raw = items.first,
                  let payload = ForwardDragPayload.decode(from: raw) else {
                return false
            }
            #if os(macOS)
            let sendImmediately = NSEvent.modifierFlags.contains(.shift)
            #else
            let sendImmediately = false
            #endif
            Task {
                await appState.stageForwardDraft(
                    messageIDs: payload.messageIDs,
                    attachmentRefs: payload.attachments,
                    into: conv,
                    sendImmediately: sendImmediately
                )
            }
            return true
        } isTargeted: { targeted in
            if targeted {
                dropTargetedConversationID = conv.id
            } else if dropTargetedConversationID == conv.id {
                dropTargetedConversationID = nil
            }
        }
        #endif
    }
}

private struct ArchivedFolderRowView: View {
    let archivedCount: Int
    let unreadCount: Int
    let previewTitles: String

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Circle()
                .fill(Color.secondary.opacity(0.16))
                .frame(width: 40, height: 40)
                .overlay {
                    Image(systemName: "archivebox.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.secondary)
                }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(archivedCount > 1 ? "Archived (\(archivedCount))" : "Archived")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if unreadCount > 0 {
                        Text("\(unreadCount)")
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.gray.opacity(0.6)))
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }

                if !previewTitles.isEmpty {
                    Text(previewTitles)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

struct FilterChip: View {
    let title: String
    var colorHex: String? = nil
    let isSelected: Bool
    var isDimmed: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(colorHex != nil ? .white : .primary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill(backgroundColor)
                )
                .overlay {
                    if isDimmed {
                        Capsule(style: .continuous)
                            .fill(Color.black.opacity(0.45))
                    }
                }
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 1.5)
                )
        }
        .buttonStyle(.plain)
    }

    private var backgroundColor: Color {
        if let colorHex {
            return Color(hex: colorHex).opacity(isSelected ? 1.0 : 0.72)
        }
        return isSelected ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.12)
    }
}

#if os(macOS)
private struct ForwardChatDropDelegate: DropDelegate {
    @Binding var isTargeted: Bool
    let onDrop: (ForwardDragPayload, Bool) -> Void
    var onDropFiles: (([URL]) -> Void)? = nil

    private static let instantCursor: NSCursor = {
        let arrow = NSCursor.arrow
        let image = NSImage(size: NSSize(width: 40, height: 40))
        image.lockFocus()
        arrow.image.draw(
            at: NSPoint(x: 0, y: image.size.height - arrow.image.size.height),
            from: .zero, operation: .sourceOver, fraction: 1
        )
        if let bolt = NSImage(systemSymbolName: "bolt.circle.fill", accessibilityDescription: "Send immediately") {
            let coloredBolt = bolt.withSymbolConfiguration(
                NSImage.SymbolConfiguration(paletteColors: [.white, .systemOrange])
            ) ?? bolt
            coloredBolt.draw(in: NSRect(x: 16, y: 0, width: 20, height: 20))
        }
        image.unlockFocus()
        return NSCursor(image: image, hotSpot: arrow.hotSpot)
    }()

    func dropEntered(info: DropInfo) {
        isTargeted = true
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let immediately = NSEvent.modifierFlags.contains(.shift)
        if immediately { Self.instantCursor.set() }
        else { NSCursor.dragCopy.set() }
        // A move proposal suppresses the system's copy badge; forwarding still copies the content.
        return DropProposal(operation: immediately ? .move : .copy)
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
        NSCursor.arrow.set()
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        let immediately = NSEvent.modifierFlags.contains(.shift)
        NSCursor.arrow.set()
        let textProviders = info.itemProviders(for: [UTType.text, UTType.plainText, UTType.utf8PlainText])
        let fileProviders = info.itemProviders(for: [UTType.fileURL])
        forwardDropLog.info("performDrop chat row: textProviders=\(textProviders.count), fileProviders=\(fileProviders.count), immediately=\(immediately)")

        let handleFiles = {
            guard !fileProviders.isEmpty, let onDropFiles = self.onDropFiles else { return }
            let group = DispatchGroup()
            var urls: [URL] = []
            let lock = NSLock()
            for provider in fileProviders {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    defer { group.leave() }
                    let url: URL?
                    if let data = item as? Data {
                        url = URL(dataRepresentation: data, relativeTo: nil)
                    } else if let direct = item as? URL {
                        url = direct
                    } else {
                        url = nil
                    }
                    if let url, url.isFileURL {
                        lock.lock()
                        urls.append(url)
                        lock.unlock()
                    }
                }
            }
            group.notify(queue: .main) {
                if !urls.isEmpty { onDropFiles(urls) }
            }
        }

        if let provider = textProviders.first, provider.canLoadObject(ofClass: NSString.self) {
            provider.loadObject(ofClass: NSString.self) { value, error in
                if let value = value as? String,
                   let payload = ForwardDragPayload.decode(from: value) {
                    forwardDropLog.info("performDrop chat row: decoded payload messageIDs=\(payload.messageIDs.count), attachments=\(payload.attachments.count), immediately=\(immediately)")
                    Task { @MainActor in onDrop(payload, immediately) }
                } else {
                    if let error {
                        forwardDropLog.warning("performDrop chat row: text loadObject error=\(error.localizedDescription), falling back to fileURL")
                    }
                    handleFiles()
                }
            }
            return true
        }

        if !fileProviders.isEmpty, onDropFiles != nil {
            handleFiles()
            return true
        }
        forwardDropLog.warning("performDrop chat row: no usable text or fileURL provider found")
        return false
    }
}
#endif

private struct SidebarReorderDropDelegate: DropDelegate {
    let targetID: String
    let getDraggingID: () -> String?
    let clearDragging: () -> Void
    let onMove: (String, String) -> Void
    var onTargetChanged: ((Bool) -> Void)? = nil
    var onForwardDrop: ((ForwardDragPayload, Bool) -> Void)? = nil

    func dropEntered(info: DropInfo) {
        if let fromID = getDraggingID(), fromID != targetID {
            onMove(fromID, targetID)
        } else if getDraggingID() == nil, onForwardDrop != nil {
            onTargetChanged?(true)
        }
    }

    func dropExited(info: DropInfo) {
        onTargetChanged?(false)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        if getDraggingID() != nil {
            return DropProposal(operation: .move)
        }
        return onForwardDrop != nil ? DropProposal(operation: .copy) : DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        onTargetChanged?(false)
        let textProviders = info.itemProviders(for: [UTType.text, UTType.plainText, UTType.utf8PlainText])
        guard let onForwardDrop,
              let provider = textProviders.first,
              provider.canLoadObject(ofClass: NSString.self) else {
            if getDraggingID() != nil {
                clearDragging()
                return true
            }
            return false
        }
        #if os(macOS)
        let sendImmediately = NSEvent.modifierFlags.contains(.shift)
        #else
        let sendImmediately = false
        #endif
        provider.loadObject(ofClass: NSString.self) { item, error in
            if let error {
                forwardDropLog.error("performDrop favorite: loadObject error=\(error.localizedDescription)")
            }
            if let raw = item as? String,
               let payload = ForwardDragPayload.decode(from: raw) {
                forwardDropLog.info("performDrop favorite \(self.targetID): decoded messageIDs=\(payload.messageIDs.count), attachments=\(payload.attachments.count), immediately=\(sendImmediately)")
                Task { @MainActor in
                    self.clearDragging()
                    onForwardDrop(payload, sendImmediately)
                }
                return
            }
            if self.getDraggingID() != nil {
                Task { @MainActor in
                    self.clearDragging()
                }
                return
            }
            forwardDropLog.warning("performDrop favorite: failed to decode ForwardDragPayload")
        }
        return true
    }
}
