import SwiftUI
import OSLog
import UniformTypeIdentifiers
import MultumCore
import MultumProviders
#if os(macOS)
import AppKit
#else
import UIKit
#endif

private struct PendingComposerAttachment: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let filename: String
    let byteSize: Int64
    let isImage: Bool
}

private final class VisibleReactionTracker {
    var messageIDs: Set<UUID> = []

    func update(visible: Bool, ids: Set<UUID>) {
        if visible {
            messageIDs.formUnion(ids)
        } else {
            messageIDs.subtract(ids)
        }
    }

    func removeAll() {
        messageIDs.removeAll()
    }
}

private final class ScrollPerfTracer {
    static let logger = Logger(subsystem: "enotix.MultumChat", category: "ScrollTrace")
    static let signposter = OSSignposter(logger: logger)
    var scrollStartTime: CFAbsoluteTime = 0
    var activeSignpost: OSSignpostIntervalState?
    var bodyEvalCount = 0
    var rowEvalCount = 0
    var visibleIDChanges = 0
    var visibilityChanges = 0
    var nearBottomChanges = 0
    var nearTopChanges = 0
    var heightChanges = 0
    var maxHeightDelta: CGFloat = 0
    var lastHeightLogTime: CFAbsoluteTime = 0
    var isScrolling = false
    var visibleMessageGroupID: UUID?
    var isRestoringOlderHistoryAnchor = false
    var pendingPrependAnchorID: UUID?
    var pendingPrependOldHeight: CGFloat = 0
    var lastKnownContentHeight: CGFloat = 0
    var cachedMessageCount = 0
    var hasPendingRebuild = false
    private var hitchTimer: Timer?
    private var lastTickTime: CFAbsoluteTime = 0
    var hitchCount = 0
    var maxHitchMs: Double = 0

    func beginScroll(phase: String, groupCount: Int) {
        guard !isScrolling else { return }
        isScrolling = true
        scrollStartTime = CFAbsoluteTimeGetCurrent()
        lastTickTime = scrollStartTime
        resetCounters()
        activeSignpost = Self.signposter.beginInterval("ChatScroll")
        Self.logger.warning("scrollStart phase=\(phase, privacy: .public) groups=\(groupCount)")
        hitchTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self, self.isScrolling else { return }
            let now = CFAbsoluteTimeGetCurrent()
            let gapMs = (now - self.lastTickTime) * 1000.0
            self.lastTickTime = now
            if gapMs > 28.0 {
                self.hitchCount += 1
                if gapMs > self.maxHitchMs { self.maxHitchMs = gapMs }
                Self.logger.warning("hitch gapMs=\(String(format: "%.1f", gapMs), privacy: .public) rows=\(self.rowEvalCount) vis=\(self.visibilityChanges) pendingRebuild=\(self.hasPendingRebuild)")
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hitchTimer = timer
    }

    func endScroll() {
        guard isScrolling else { return }
        hitchTimer?.invalidate()
        hitchTimer = nil
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - scrollStartTime) * 1000
        if let state = activeSignpost {
            Self.signposter.endInterval("ChatScroll", state)
            activeSignpost = nil
        }
        Self.logger.warning(
            "scrollEnd ms=\(Int(elapsedMs)) bodyEvals=\(self.bodyEvalCount) rowEvals=\(self.rowEvalCount) visibleIDChanges=\(self.visibleIDChanges) visibilityChanges=\(self.visibilityChanges) heightChanges=\(self.heightChanges) maxHeightDelta=\(Int(self.maxHeightDelta)) hitches=\(self.hitchCount) maxHitchMs=\(String(format: "%.1f", self.maxHitchMs), privacy: .public) nearBottomChg=\(self.nearBottomChanges) nearTopChg=\(self.nearTopChanges)"
        )
        isScrolling = false
        resetCounters()
    }

    func resetCounters() {
        bodyEvalCount = 0
        rowEvalCount = 0
        visibleIDChanges = 0
        visibilityChanges = 0
        nearBottomChanges = 0
        nearTopChanges = 0
        heightChanges = 0
        maxHeightDelta = 0
        hitchCount = 0
        maxHitchMs = 0
    }
}

struct ChatDetailView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.scenePhase) private var scenePhase
    let conversation: Conversation

    @State private var draftText: String = ""
    @State private var draftSubject: String = ""
    @State private var previewItem: AttachmentPreviewItem?
    @State private var isEmojiPickerPresented: Bool = false
    @State private var isStickerPickerPresented: Bool = false
    @State private var isHoveringSendButton: Bool = false
    @State private var telegramStickers: [TelegramNativeSession.StickerItem] = []
    @State private var isLoadingTelegramStickers: Bool = false
    @State private var telegramStickersError: String? = nil
    @State private var isFileImporterPresented: Bool = false
    @State private var pendingAttachments: [PendingComposerAttachment] = []
    @State private var loadedStreamConversationID: UUID?
    @State private var showScrollToBottomButton = false
    @State private var bottomScrollTask: Task<Void, Never>?
    @State private var sendScrollRequest = UUID()
    @State private var visibleReactions = VisibleReactionTracker()
    @State private var reactionRevealRequest: (messageID: UUID, token: UUID)?
    @State private var isConversationInformationPresented = false
    @State private var quoteNavigationTask: Task<Void, Never>?
    @State private var isNavigatingQuote = false
    @State private var highlightedQuoteTargetID: UUID?
    @State private var selectedMessageIDs: Set<UUID> = []
    @State private var selectedAttachments: Set<ForwardAttachmentRef> = []
    @State private var pendingForwardPayload: ForwardDragPayload?
    @State private var chatAreaWidth: CGFloat = 680
    @State private var summaryContentHeight: CGFloat = 80
    @FocusState private var isComposerFocused: Bool
    @State private var composerFocusTick = 0
    @State private var overrideSendConversationID: UUID?
    @State private var isSendProviderMenuPresented = false
    @State private var cachedDisplayGroups: [MessageDisplayGroup] = []
    @State private var cachedQuoteMap: [String: Message] = [:]
    @State private var scrollPerf = ScrollPerfTracer()
    @AppStorage("multum.smartRepliesEnabled") private var smartRepliesEnabled = true
    #if os(macOS)
    @State private var pasteKeyMonitor: Any?
    #endif

    private static let composerEmojis: [String] = [
        "😀", "😂", "🥹", "😍", "🥳", "😎", "🤔", "😢",
        "👍", "👎", "❤️", "🔥", "🎉", "👏", "🙏", "💯",
        "✅", "👀", "🤝", "🚀", "✨", "💬", "📎", "☕️"
    ]

    private var isSelectionMode: Bool {
        !selectedMessageIDs.isEmpty || !selectedAttachments.isEmpty
    }

    private var totalSelectedCount: Int {
        let standaloneAttachments = selectedAttachments.filter { !selectedMessageIDs.contains($0.messageID) }.count
        return selectedMessageIDs.count + standaloneAttachments
    }

    private func currentSelectionPayload() -> ForwardDragPayload {
        ForwardDragPayload(
            messageIDs: Array(selectedMessageIDs),
            attachments: Array(selectedAttachments)
        )
    }

    private func clearSelection() {
        selectedMessageIDs.removeAll()
        selectedAttachments.removeAll()
    }

    private func consumeStagedDraftIfNeeded() {
        guard let staged = appState.pendingStagedDraft,
              staged.conversationID == conversation.id else {
            return
        }
        if !staged.text.isEmpty {
            let trimmedExisting = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
            draftText = trimmedExisting.isEmpty ? staged.text : "\(draftText)\n\(staged.text)"
        }
        if !staged.fileURLs.isEmpty {
            appendAttachments(from: staged.fileURLs)
        }
        appState.pendingStagedDraft = nil
        clearSelection()
        focusComposer()
    }

    private var displayedMessages: [Message] {
        guard let selectedProvider = appState.selectedJoinedProvider(for: conversation),
              appState.isJoinedConversation(conversation) else {
            return appState.messages
        }
        return appState.messages.filter { $0.providerID == selectedProvider }
    }

    private func rebuildMessageCaches() {
        let start = CFAbsoluteTimeGetCurrent()
        let messages = displayedMessages
        cachedQuoteMap = messagesByRemoteID
        cachedDisplayGroups = MediaGalleryGrouper.preservingIdentity(
            MediaGalleryGrouper.groupMessages(messages), from: cachedDisplayGroups,
            preferredID: scrollPerf.visibleMessageGroupID
        )
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        scrollPerf.cachedMessageCount = messages.count
        scrollPerf.hasPendingRebuild = false
        ScrollPerfTracer.logger.warning("rebuildCaches ms=\(String(format: "%.2f", elapsedMs), privacy: .public) msgs=\(messages.count) groups=\(cachedDisplayGroups.count)")
    }

    private var messagesByRemoteID: [String: Message] {
        guard appState.messages.contains(where: { $0.replyToMessageID != nil }) else {
            return [:]
        }
        var map: [String: Message] = [:]
        for msg in appState.messages where !msg.remoteID.isEmpty {
            map[msg.remoteID] = msg
        }
        return map
    }

    private var descriptor: ProviderDescriptor? {
        appState.registry.descriptor(for: conversation.providerID)
    }

    private func resolvedJoinedActionTarget() -> Conversation {
        let joinedTargets = appState.joinedConversations(for: conversation)
        if let selectedProvider = appState.selectedJoinedProvider(for: conversation),
           let match = joinedTargets.first(where: { $0.providerID == selectedProvider }) {
            return match
        }
        return overrideSendConversationID.flatMap { id in
            joinedTargets.first(where: { $0.id == id })
        } ?? appState.defaultSendConversation(for: conversation, messages: appState.messages)
    }

    private var callTargetConversation: Conversation {
        appState.isJoinedConversation(conversation) ? resolvedJoinedActionTarget() : conversation
    }

    private var callTargetDescriptor: ProviderDescriptor? {
        appState.registry.descriptor(for: callTargetConversation.providerID)
    }

    private var account: Account? {
        appState.account(for: conversation.accountID)
    }

    private var isEmailConversation: Bool {
        descriptor?.capabilities.contains(.emailThreading) ?? (conversation.providerID == .email)
    }

    private var supportsReactions: Bool {
        (descriptor?.capabilities.contains(.reactions) ?? false)
            && !(descriptor?.supportedReactions.isEmpty ?? true)
    }

    var body: some View {
        let _ = { if scrollPerf.isScrolling { scrollPerf.bodyEvalCount += 1 } }()
        GeometryReader { proxy in
            VStack(spacing: 0) {
                #if !os(macOS)
                headerBar
                Divider()
                #endif

                if let summary = appState.activeSummary {
                    aiSummaryBanner(summary, availableHeight: proxy.size.height)
                    Divider()
                }

                if !isEmailConversation, let pinnedMsg = appState.messages.last(where: \.isPinned) {
                    pinnedMessageBanner(pinnedMsg)
                    Divider()
                }

                Group {
                    if isEmailConversation && !appState.isJoinedConversation(conversation) {
                        EmailThreadView(
                            messages: appState.messages,
                            onReplyToMessage: { message in
                                appState.replyTarget = message
                                let baseSubj = EmailThreadingEngine.normalizedSubject(message.subject)
                                draftSubject = baseSubj == "(no subject)" ? "" : "Re: \(baseSubj)"
                            },
                            onDeleteMessage: { msg in
                                Task { await appState.deleteMessage(msg) }
                            },
                            onDeleteThread: { msgs in
                                Task {
                                    for msg in msgs {
                                        await appState.deleteMessage(msg)
                                    }
                                }
                            }
                        )
                    } else {
                        standardMessageStream
                            .environment(\.supportedReactions, descriptor?.supportedReactions ?? [])
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Divider()
                if isSelectionMode {
                    selectionActionBar
                        .layoutPriority(1)
                    Divider()
                }
                composerArea
                    .layoutPriority(1)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .sheet(item: $previewItem) { item in
            let gallery = mediaGalleryItems(including: item)
            AttachmentPreviewSheet(items: gallery.items, initialIndex: gallery.initialIndex, appState: appState)
        }
        .sheet(item: $pendingForwardPayload) { payload in
            ForwardPickerSheet(payload: payload) { recipients in
                Task {
                    await appState.forward(
                        messageIDs: payload.messageIDs,
                        attachmentRefs: payload.attachments,
                        to: recipients
                    )
                    clearSelection()
                }
            }
            .environment(appState)
        }
        .onAppear {
            consumeStagedDraftIfNeeded()
            focusComposer()
            #if os(macOS)
            installPasteMonitorIfNeeded()
            #endif
        }
        #if os(iOS)
        .sheet(isPresented: $isConversationInformationPresented) {
            ConversationInformationView(conversation: conversation)
                .environment(appState)
        }
        #endif
        .onChange(of: conversation.id) { _, _ in
            visibleReactions.removeAll()
            reactionRevealRequest = nil
            clearSelection()
            consumeStagedDraftIfNeeded()
            focusComposer()
        }
        .onChange(of: appState.pendingStagedDraft?.id) { _, _ in
            consumeStagedDraftIfNeeded()
        }
        .onChange(of: appState.forwardSelectionClearToken) { _, _ in
            clearSelection()
        }
        .onDisappear {
            quoteNavigationTask?.cancel()
            reactionRevealRequest = nil
        }
        .task(id: "\(conversation.id)-\(scenePhase == .active)") {
            guard scenePhase == .active, supportsReactions else { return }
            // Let scroll visibility settle before the initial request. SwiftUI
            // cancels this loop when the chat changes or the scene deactivates.
            do {
                try await Task.sleep(for: .seconds(1))
                while !Task.isCancelled {
                    await appState.refreshVisibleReactions(
                        conversationID: conversation.id, visibleMessageIDs: visibleReactions.messageIDs
                    )
                    let constrained = ProcessInfo.processInfo.isLowPowerModeEnabled
                        || ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
                    try await Task.sleep(for: .seconds(constrained ? 30 : 15))
                }
            } catch { /* View task cancellation. */ }
        }
        #if os(macOS)
        .toolbar {
            macOSHeaderToolbar
        }
        // The chat identity is the title. An empty native window title still
        // reserves toolbar space and can push every trailing action to overflow.
        .toolbar(removing: .title)
        .onDisappear {
            if let monitor = pasteKeyMonitor {
                NSEvent.removeMonitor(monitor)
                pasteKeyMonitor = nil
            }
        }
        #endif
    }

    #if os(macOS)
    @ToolbarContentBuilder
    private var macOSHeaderToolbar: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .navigation) {
                headerIdentity
                    .padding(.leading, 12)
            }
            .sharedBackgroundVisibility(.hidden)

            ToolbarSpacer(.flexible, placement: .primaryAction)

            if appState.isLoadingMessages || appState.isLoadingOlderMessages {
                ToolbarItem(placement: .primaryAction) {
                    MultumSpinnerView(height: 19)
                        .padding(.trailing, 2)
                }
                .sharedBackgroundVisibility(.hidden)
            }

            if callTargetDescriptor?.capabilities.contains(.audioCalls) == true {
                ToolbarItem(placement: .primaryAction) {
                    audioCallToolbarButton
                }
                .sharedBackgroundVisibility(.hidden)
            }

            if callTargetDescriptor?.capabilities.contains(.videoCalls) == true {
                ToolbarItem(placement: .primaryAction) {
                    videoCallToolbarButton
                }
                .sharedBackgroundVisibility(.hidden)
            }

            ToolbarItem(placement: .primaryAction) {
                archiveToolbarButton
            }
            .sharedBackgroundVisibility(.hidden)

            ToolbarItem(placement: .primaryAction) {
                summaryToolbarButton
            }
            .sharedBackgroundVisibility(.hidden)

            if !smartRepliesEnabled {
                ToolbarItem(placement: .primaryAction) {
                    smartRepliesToolbarButton
                }
                .sharedBackgroundVisibility(.hidden)
            }
        } else {
            ToolbarItem(placement: .navigation) {
                headerIdentity
                    .padding(.leading, 12)
            }

            ToolbarItem(placement: .primaryAction) {
                Spacer(minLength: 0)
            }

            if appState.isLoadingMessages || appState.isLoadingOlderMessages {
                ToolbarItem(placement: .primaryAction) {
                    MultumSpinnerView(height: 19)
                        .padding(.trailing, 2)
                }
            }

            if callTargetDescriptor?.capabilities.contains(.audioCalls) == true {
                ToolbarItem(placement: .primaryAction) {
                    audioCallToolbarButton
                }
            }

            if callTargetDescriptor?.capabilities.contains(.videoCalls) == true {
                ToolbarItem(placement: .primaryAction) {
                    videoCallToolbarButton
                }
            }

            ToolbarItem(placement: .primaryAction) {
                archiveToolbarButton
            }

            ToolbarItem(placement: .primaryAction) {
                summaryToolbarButton
            }

            if !smartRepliesEnabled {
                ToolbarItem(placement: .primaryAction) {
                    smartRepliesToolbarButton
                }
            }
        }
    }
    #endif

    private var headerBar: some View {
        HStack(spacing: 12) {
            headerIdentity
            Spacer(minLength: 8)
            headerActions
                .layoutPriority(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var headerIdentity: some View {
        Button {
            isConversationInformationPresented = true
        } label: {
            headerIdentityLabel
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("chat-header-info")
        .help(L(conversation.isGroup ? "Group info" : "Contact info"))
        #if os(macOS)
        .popover(isPresented: $isConversationInformationPresented, arrowEdge: .bottom) {
            ConversationInformationView(conversation: conversation)
                .environment(appState)
        }
        #endif
    }

    private var headerIdentityLabel: some View {
        let joinedMembers = appState.joinedConversations(for: conversation)
        let presence = appState.joinedPresence(for: conversation)
        let presenceColor: Color? = {
            guard !conversation.isGroup else { return nil }
            switch presence {
            case .busy: return Color(.sRGB, red: 1, green: 0, blue: 0, opacity: 1)
            case .online: return .green
            case .away: return .yellow
            case .offline, .unknown: return nil
            }
        }()
        let selectedProvider = appState.selectedJoinedProvider(for: conversation)
        let entries = joinedMembers.map { member in
            JoinedMessengerBadgesView.Entry(
                id: member.id,
                descriptor: appState.registry.descriptor(for: member.providerID),
                providerID: member.providerID,
                isDisconnected: appState.isAccountDisconnected(member.accountID),
                presence: conversation.isGroup ? .unknown : member.presence,
                isFilteredOut: selectedProvider != nil && member.providerID != selectedProvider
            )
        }
        return HStack(spacing: 12) {
            Group {
                if joinedMembers.count > 1 {
                    JoinedMessengerBadgesView(
                        entries: entries,
                        size: 28,
                        onSelect: { entry in
                            appState.toggleJoinedProvider(entry.providerID, for: conversation)
                        }
                    )
                } else {
                    MessengerBadgeView(
                        descriptor: descriptor,
                        fallbackID: conversation.providerID,
                        size: 32,
                        isDimmed: appState.isAccountDisconnected(conversation.accountID)
                    )
                }
            }
            .overlay {
                if let presenceColor, joinedMembers.count <= 1 {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(presenceColor, lineWidth: 2)
                }
            }

            Text(
                (conversation.isGroup && (conversation.participantCount ?? 0) > 0)
                    ? "\(conversation.title) (\(conversation.participantCount!))"
                    : conversation.title
            )
            .font(.headline)
            .lineLimit(1)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var audioCallToolbarButton: some View {
        Button {
            let target = callTargetConversation
            Task { await appState.startCall(mediaKind: .audio, conversation: target) }
        } label: {
            Label("Audio call", systemImage: "phone.fill")
                .font(.system(size: 14))
                .frame(width: 20, height: 20)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel("Audio call")
        .hoverTooltip("Start audio call")
    }

    private var videoCallToolbarButton: some View {
        Button {
            let target = callTargetConversation
            Task { await appState.startCall(mediaKind: .video, conversation: target) }
        } label: {
            Label("Video call", systemImage: "video.fill")
                .font(.system(size: 14))
                .frame(width: 20, height: 20)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel("Video call")
        .hoverTooltip("Start video call")
    }

    private var archiveToolbarButton: some View {
        Button {
            Task { await appState.setConversationArchived(conversation, archived: !conversation.isArchived) }
        } label: {
            Label(conversation.isArchived ? "Unarchive" : "Move to Archive",
                  systemImage: conversation.isArchived ? "tray.and.arrow.up" : "archivebox")
                .font(.system(size: 14))
                .frame(width: 20, height: 20)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel(conversation.isArchived ? "Unarchive" : "Move to Archive")
        .hoverTooltip(conversation.isArchived ? "Unarchive chat" : "Move to Archive")
    }

    private var summaryToolbarButton: some View {
        Button {
            Task { await appState.summarizeSelectedConversation() }
        } label: {
            Group {
                if appState.isSummarizing {
                    MultumSpinnerView(height: 14)
                } else {
                    Label("Summary", systemImage: "apple.intelligence")
                        .font(.system(size: 14))
                }
            }
            .frame(width: 20, height: 20)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderedProminent)
        .tint(.purple)
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel("Summary")
        .hoverTooltip("Summary")
        .disabled(appState.isSummarizing)
    }

    private var smartRepliesToolbarButton: some View {
        Button {
            smartRepliesEnabled = true
        } label: {
            Label(L("Show chat suggestions"), systemImage: "sparkles")
                .frame(width: 16, height: 16)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel(L("Show chat suggestions"))
        .hoverTooltip(L("Show chat suggestions"))
    }

    private var headerActions: some View {
        HStack(spacing: 8) {
            if appState.isLoadingMessages || appState.isLoadingOlderMessages {
                MultumSpinnerView(height: 19)
                    .padding(.trailing, 2)
            }
            if callTargetDescriptor?.capabilities.contains(.audioCalls) == true {
                audioCallToolbarButton
            }
            if callTargetDescriptor?.capabilities.contains(.videoCalls) == true {
                videoCallToolbarButton
            }
            archiveToolbarButton
            summaryToolbarButton
            if !smartRepliesEnabled {
                smartRepliesToolbarButton
            }
        }
        .labelStyle(.iconOnly)
    }

    private var selectionActionBar: some View {
        HStack(spacing: 10) {
            Text("\(totalSelectedCount) selected")
                .font(.subheadline.weight(.semibold))

            Spacer()

            Label(L("Drag to Chat"), systemImage: "hand.draw")
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.secondary.opacity(0.14)))
                .foregroundStyle(.secondary)
                .draggable(currentSelectionPayload().encodedString())
                .hoverTooltip(L("Drag onto any chat in the sidebar to forward"))

            Button {
                pendingForwardPayload = currentSelectionPayload()
            } label: {
                Label("Forward...", systemImage: "arrowshape.turn.up.right.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

            if !selectedMessageIDs.isEmpty {
                Button(role: .destructive) {
                    let toDelete = appState.messages.filter { selectedMessageIDs.contains($0.id) }
                    clearSelection()
                    Task {
                        await appState.deleteMessages(toDelete)
                    }
                } label: {
                    Label("Delete", systemImage: "trash")
                        .foregroundStyle(.red)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Button("Cancel") {
                clearSelection()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func pinnedMessageBanner(_ pinnedMsg: Message) -> some View {
        let snippet: String = {
            let trimmed = pinnedMsg.body.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return TGSStickerDecoder.humanReadablePreview(trimmed)
            }
            if let att = pinnedMsg.attachments.first {
                return TGSStickerDecoder.attachmentPreviewLabel(filename: att.filename, mimeType: att.mimeType)
            }
            return "Pinned message"
        }()

        return HStack(spacing: 10) {
            Image(systemName: "pin.fill")
                .font(.caption)
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 1) {
                Text(pinnedMsg.senderName)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                Text(snippet)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }

            Spacer()

            Button {
                Task { await appState.togglePinMessage(pinnedMsg) }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .hoverTooltip("Unpin message")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func aiSummaryBanner(_ summary: IntelligenceSummary, availableHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Summary", systemImage: "apple.intelligence")
                    .font(.caption.bold())
                    .foregroundStyle(.purple)
                Spacer()
                Button {
                    appState.activeSummary = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            if let period = summary.period {
                Text("\(period.start, format: .dateTime.day().month(.abbreviated).hour().minute()) – \(period.end, format: .dateTime.day().month(.abbreviated).hour().minute())")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                Text(summary.summaryText)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        summaryContentHeight = height
                    }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(summaryContentHeight, max(80, min(280, availableHeight * 0.35))))
        }
        .padding(12)
        .background(Color.purple.opacity(0.08))
    }

    private var standardMessageStream: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    VStack(spacing: 10) {
                        if !appState.messages.isEmpty { topHistoryLoader }
                        ForEach(cachedDisplayGroups) { group in
                            messageGroupRow(group: group, quoteMap: cachedQuoteMap, proxy: proxy)
                        }
                    }
                    .scrollTargetLayout()
                    .padding(16)
                    Color.clear.frame(height: 1).id("chat-bottom-anchor")
                }
            }
            .onAppear {
                rebuildMessageCaches()
            }
            .onChange(of: appState.messages) { _, _ in
                if scrollPerf.isScrolling && displayedMessages.count == scrollPerf.cachedMessageCount {
                    scrollPerf.hasPendingRebuild = true
                    return
                }
                rebuildMessageCaches()
            }
            .onChange(of: appState.selectedJoinedProvider(for: conversation)) { _, _ in
                rebuildMessageCaches()
            }
            #if os(macOS)
            .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
                let group = DispatchGroup()
                var urls: [URL] = []
                let lock = NSLock()
                for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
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
                    guard !urls.isEmpty else { return }
                    appendAttachments(from: urls)
                    focusComposer()
                }
                return true
            }
            #endif
            .onScrollPhaseChange { oldPhase, phase, context in
                let wasUserScrolling = oldPhase == .tracking || oldPhase == .interacting || oldPhase == .decelerating
                let nowScrolling = phase == .tracking || phase == .interacting || phase == .decelerating
                if nowScrolling {
                    scrollPerf.beginScroll(phase: String(describing: phase), groupCount: cachedDisplayGroups.count)
                    quoteNavigationTask?.cancel()
                    isNavigatingQuote = false
                    highlightedQuoteTargetID = nil
                }
                if phase == .idle, wasUserScrolling {
                    scrollPerf.endScroll()
                    if scrollPerf.hasPendingRebuild {
                        rebuildMessageCaches()
                    }
                }
                if phase == .idle, wasUserScrolling, !isNavigatingQuote {
                    let geometry = context.geometry
                    let nearBottom = geometry.contentSize.height - (geometry.contentOffset.y + geometry.containerSize.height) <= 140
                    appState.setSelectedChatNearBottom(nearBottom)
                    requestOlderHistoryAtTop(
                        geometry.contentOffset.y + geometry.contentInsets.top <= 400,
                        currentContentHeight: geometry.contentSize.height
                    )
                }
            }
            .scrollPosition(
                id: Binding(
                    get: { nil },
                    set: { newID in
                        guard scrollPerf.visibleMessageGroupID != newID else { return }
                        scrollPerf.visibleMessageGroupID = newID
                        if scrollPerf.isScrolling { scrollPerf.visibleIDChanges += 1 }
                    }
                )
            )
            .defaultScrollAnchor(.bottom)
            // A nil size-change anchor preserves the viewport while reading history.
            // Switching to .top here moves the viewport when lazy rows resize.
            .defaultScrollAnchor(appState.isSelectedChatNearBottom ? .bottom : nil, for: .sizeChanges)
            .onGeometryChange(for: CGFloat.self) { geo in
                geo.size.width
            } action: { _, newWidth in
                if abs(chatAreaWidth - newWidth) > 2 {
                    chatAreaWidth = newWidth
                }
            }
            .onScrollGeometryChange(for: Bool.self) { geo in
                geo.contentSize.height - (geo.contentOffset.y + geo.containerSize.height) <= 140
            } action: { _, nearBottom in
                // Only a user scroll may release the bottom anchor. Layout changes
                // (reactions, reply composer, lazy row measurement) are not scrolling intent.
                guard scrollPerf.isScrolling else { return }
                if appState.isSelectedChatNearBottom != nearBottom {
                    scrollPerf.nearBottomChanges += 1
                    appState.setSelectedChatNearBottom(nearBottom)
                }
            }
            .onScrollGeometryChange(for: Bool.self) { geo in
                let distanceFromBottom = geo.contentSize.height - (geo.contentOffset.y + geo.containerSize.height)
                return geo.containerSize.height > 0 && distanceFromBottom > geo.containerSize.height
            } action: { _, shouldShow in
                guard showScrollToBottomButton != shouldShow else { return }
                withAnimation(.easeInOut(duration: 0.18)) {
                    showScrollToBottomButton = shouldShow
                }
            }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentSize.height
            } action: { oldHeight, newHeight in
                if scrollPerf.isScrolling {
                    scrollPerf.heightChanges += 1
                    let delta = abs(newHeight - oldHeight)
                    if delta > scrollPerf.maxHeightDelta {
                        scrollPerf.maxHeightDelta = delta
                    }
                    let now = CFAbsoluteTimeGetCurrent()
                    if delta > 10, now - scrollPerf.lastHeightLogTime > 0.25 {
                        scrollPerf.lastHeightLogTime = now
                        ScrollPerfTracer.logger.warning("contentHeight \(Int(oldHeight))->\(Int(newHeight)) delta=\(Int(newHeight - oldHeight))")
                    }
                }
                let baselineHeight = scrollPerf.pendingPrependOldHeight > 0 ? scrollPerf.pendingPrependOldHeight : oldHeight
                scrollPerf.lastKnownContentHeight = newHeight
                guard let anchorID = scrollPerf.pendingPrependAnchorID,
                      newHeight > baselineHeight + 100 else { return }
                scrollPerf.pendingPrependAnchorID = nil
                scrollPerf.pendingPrependOldHeight = 0
                scroll(to: anchorID, anchor: .top, proxy: proxy, animated: false)
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top <= 400
            } action: { _, nearTop in
                guard scrollPerf.isScrolling else { return }
                scrollPerf.nearTopChanges += 1
                requestOlderHistoryAtTop(nearTop, currentContentHeight: 0)
            }
            .onAppear {
                if appState.messages.last?.id != nil {
                    loadedStreamConversationID = conversation.id
                    scheduleInitialBottomScroll(proxy: proxy)
                } else {
                    loadedStreamConversationID = nil
                }
            }
            .onChange(of: sendScrollRequest) { _, _ in
                scheduleStickyBottomScroll(proxy: proxy, animated: true)
            }
            .onChange(of: appState.messages.last) { previous, current in
                guard current != nil, !isNavigatingQuote else { return }
                let isIncrementalUpdate = loadedStreamConversationID == conversation.id && previous != nil
                loadedStreamConversationID = conversation.id
                if !isIncrementalUpdate {
                    scheduleInitialBottomScroll(proxy: proxy)
                } else if MessageStreamUpdatePolicy.hasNewTail(previous: previous, current: current),
                          appState.isSelectedChatNearBottom || current?.isOutgoing == true {
                    // Background reconciliation must not restart a scroll animation.
                    scheduleStickyBottomScroll(proxy: proxy, animated: false)
                }
            }
            .onDisappear { bottomScrollTask?.cancel() }
            .overlay(alignment: .bottomTrailing) {
                if showScrollToBottomButton {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showScrollToBottomButton = false
                        }
                        quoteNavigationTask?.cancel()
                        isNavigatingQuote = false
                        highlightedQuoteTargetID = nil
                        scheduleStickyBottomScroll(proxy: proxy, animated: true)
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 34, height: 34)
                            .background(.regularMaterial, in: Circle())
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                            )
                            .shadow(color: .black.opacity(0.16), radius: 6, x: 0, y: 2)
                    }
                    .buttonStyle(.plain)
                    .help("Scroll to bottom")
                    .accessibilityLabel("Scroll to bottom")
                    .padding(.trailing, 16)
                    .padding(.bottom, 12)
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }
            }
        }
        // Recreate the reader as well as its scroll view. A proxy and pending
        // initial layout must never carry over from the previously selected chat.
        .id(conversation.id)
    }

    private func navigateToQuote(remoteID: String, proxy: ScrollViewProxy) {
        quoteNavigationTask?.cancel()
        isNavigatingQuote = true
        highlightedQuoteTargetID = nil
        let conversationID = conversation.id
        quoteNavigationTask = Task { @MainActor in
            guard let targetID = await appState.revealQuotedMessage(remoteID: remoteID, conversationID: conversationID),
                  !Task.isCancelled, appState.selectedConversationID == conversationID else {
                if !Task.isCancelled { isNavigatingQuote = false }
                return
            }
            loadedStreamConversationID = conversationID
            // Use the displayed gallery's stable row ID, including after a
            // prepended page expands or regroups its source messages.
            rebuildMessageCaches()
            guard let groupID = cachedDisplayGroups
                .first(where: { $0.messages.contains(where: { $0.id == targetID }) })?.id else {
                isNavigatingQuote = false
                return
            }
            await Task.yield()
            guard !Task.isCancelled else { return }
            scroll(to: groupID, anchor: .center, proxy: proxy, animated: false)
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled, appState.selectedConversationID == conversationID else { return }
            scroll(to: groupID, anchor: .center, proxy: proxy, animated: false)
            highlightedQuoteTargetID = targetID
            isNavigatingQuote = false
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.3)) { highlightedQuoteTargetID = nil }
        }
    }

    private func scheduleInitialBottomScroll(proxy: ScrollViewProxy) {
        showScrollToBottomButton = false
        appState.setSelectedChatNearBottom(true)
        scheduleStickyBottomScroll(proxy: proxy, animated: false)
    }

    private func scheduleStickyBottomScroll(proxy: ScrollViewProxy, animated: Bool) {
        appState.setSelectedChatNearBottom(true)
        bottomScrollTask?.cancel()
        let targetConversationID = conversation.id
        bottomScrollTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled,
                  appState.selectedConversationID == targetConversationID,
                  !scrollPerf.isScrolling, !isNavigatingQuote,
                  appState.isSelectedChatNearBottom, !appState.messages.isEmpty else { return }
            scrollToStreamBottom(proxy: proxy, animated: animated)
        }
    }

    private func scrollToStreamBottom(proxy: ScrollViewProxy, animated: Bool) {
        var transaction = Transaction(animation: animated ? .easeOut(duration: 0.2) : nil)
        transaction.disablesAnimations = !animated
        withTransaction(transaction) {
            proxy.scrollTo("chat-bottom-anchor", anchor: .bottom)
        }
    }

    private func scroll<ID: Hashable>(to id: ID, anchor: UnitPoint, proxy: ScrollViewProxy, animated: Bool) {
        var transaction = Transaction(animation: animated ? .easeOut(duration: 0.2) : nil)
        transaction.disablesAnimations = !animated
        withTransaction(transaction) {
            proxy.scrollTo(id, anchor: anchor)
        }
    }

    private func requestOlderHistoryAtTop(_ nearTop: Bool, currentContentHeight: CGFloat) {
        guard nearTop, loadedStreamConversationID == conversation.id,
              !isNavigatingQuote, !scrollPerf.isRestoringOlderHistoryAnchor,
              !appState.messages.isEmpty else { return }
        let effectiveOldHeight = currentContentHeight > 0 ? currentContentHeight : scrollPerf.lastKnownContentHeight
        scrollPerf.pendingPrependAnchorID = scrollPerf.visibleMessageGroupID ?? cachedDisplayGroups.first?.id
        scrollPerf.pendingPrependOldHeight = effectiveOldHeight
        let anchorLabel = scrollPerf.pendingPrependAnchorID?.uuidString.prefix(6).description ?? "nil"
        ScrollPerfTracer.logger.warning("requestOlder count=\(appState.messages.count) oldH=\(Int(effectiveOldHeight)) anchor=\(anchorLabel, privacy: .public)")
        scrollPerf.isRestoringOlderHistoryAnchor = true
        appState.setSelectedChatNearBottom(false)
        appState.loadOlderMessagesForSelectedConversation()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            scrollPerf.isRestoringOlderHistoryAnchor = false
        }
    }

    @ViewBuilder
    private var topHistoryLoader: some View {
        let hasMoreLocal = appState.hasMoreLocalMessagesByConversation[conversation.id] == true
        let canLoadOlder = hasMoreLocal || (account?.isDemo == false && (
            descriptor?.authStrategy == .qrOrPhone || descriptor?.webLoginURL != nil
                || appState.registry.provider(for: conversation.providerID) is any LocalClientProvider
        ))
        if canLoadOlder, let endNote = appState.historyEndNoteByConversation[conversation.id] {
            Label(endNote, systemImage: "checkmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.bottom, 6)
                .frame(minHeight: 24)
        }
    }

    private var composerArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            if smartRepliesEnabled {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.caption)
                        .foregroundStyle(.purple)
                        .symbolEffect(.pulse, options: .repeating, isActive: appState.isGeneratingSmartReplies)
                    if !appState.smartReplies.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(appState.smartReplies, id: \.self) { reply in
                                    Button(reply) {
                                        Task {
                                            await appState.sendMessage(
                                                text: reply,
                                                explicitReplyTo: appState.replyTarget,
                                                explicitSubject: draftSubject.isEmpty ? nil : draftSubject
                                            )
                                        }
                                    }
                                    .font(.caption)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(Color.purple.opacity(0.12)))
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    } else {
                        Spacer(minLength: 0)
                    }
                    Button {
                        smartRepliesEnabled = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("Hide chat suggestions"))
                    .hoverTooltip(L("Hide chat suggestions"))
                }
                .frame(height: 28)
            }

            if let editingTarget = appState.editingTarget {
                HStack(spacing: 8) {
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: 3, height: 24)
                    Image(systemName: "pencil")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(L("Editing message"))
                            .font(.caption2.bold())
                        Text(editingTarget.body)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        appState.editingTarget = nil
                        draftText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.1)))
            }

            if let replyTarget = appState.replyTarget {
                HStack(spacing: 8) {
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: 3, height: 24)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(L("Replying to %@", replyTarget.senderName))
                            .font(.caption2.bold())
                        Text(replyTarget.body.isEmpty ? (replyTarget.attachments.first.map { "📎 \($0.filename)" } ?? "Message") : replyTarget.body)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        appState.replyTarget = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.1)))
            }

            if isEmailConversation {
                TextField(L("Email Subject (optional for new thread)"), text: $draftSubject)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
            }

            if !pendingAttachments.isEmpty {
                pendingAttachmentsStrip
            }

            HStack(alignment: .bottom, spacing: 8) {
                Button {
                    isFileImporterPresented = true
                } label: {
                    Image(systemName: "paperclip")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.secondary.opacity(0.12)))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 0.75)
                        )
                }
                .buttonStyle(.plain)
                .help("Attach files or images")
                .fileImporter(
                    isPresented: $isFileImporterPresented,
                    allowedContentTypes: [.item],
                    allowsMultipleSelection: true
                ) { result in
                    if case .success(let urls) = result {
                        appendAttachments(from: urls)
                    }
                }

                Button {
                    isEmojiPickerPresented.toggle()
                } label: {
                    Image(systemName: "face.smiling")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.secondary.opacity(0.12)))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 0.75)
                        )
                }
                .buttonStyle(.plain)
                .help("Insert emoji")
                .popover(isPresented: $isEmojiPickerPresented, arrowEdge: .top) {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(32), spacing: 6), count: 6), spacing: 6) {
                        ForEach(Self.composerEmojis, id: \.self) { emoji in
                            Button {
                                draftText += emoji
                            } label: {
                                Text(emoji)
                                    .font(.title3)
                                    .frame(width: 30, height: 30)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(12)
                }

                if conversation.providerID == .telegram || appState.joinedConversations(for: conversation).contains(where: { $0.providerID == .telegram }) {
                    Button {
                        isStickerPickerPresented.toggle()
                    } label: {
                        Image(systemName: "face.dashed")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 32, height: 32)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.secondary.opacity(0.12)))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 0.75)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(L("Stickers"))
                    .popover(isPresented: $isStickerPickerPresented, arrowEdge: .top) {
                        let target = appState.joinedConversations(for: conversation).first(where: { $0.providerID == .telegram }) ?? conversation
                        VStack(spacing: 8) {
                            if isLoadingTelegramStickers {
                                MultumSpinnerView(height: 20, showsTrack: true)
                                    .padding(20)
                            } else if let err = telegramStickersError {
                                Text(err)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            } else if telegramStickers.isEmpty {
                                Text(L("No recent Telegram stickers"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                ScrollView {
                                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(44), spacing: 6), count: 5), spacing: 6) {
                                        ForEach(telegramStickers) { sticker in
                                            Button {
                                                isStickerPickerPresented = false
                                                guard let acc = appState.account(for: target.accountID) else { return }
                                                Task {
                                                    if let msgID = try? await appState.nativeProtocols.sendTelegramSticker(
                                                        account: acc,
                                                        conversation: target,
                                                        sticker: sticker
                                                    ), msgID > 0 {
                                                        try? await appState.nativeProtocols.refreshMessages(account: acc, conversation: target)
                                                        await appState.refreshSelectedMessages(conversationID: target.id)
                                                        await appState.reloadAll()
                                                    }
                                                }
                                            } label: {
                                                TelegramStickerCellView(
                                                    sticker: sticker,
                                                    targetAccount: appState.account(for: target.accountID)
                                                )
                                                .frame(width: 44, height: 44)
                                                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.secondary.opacity(0.10)))
                                            }
                                            .buttonStyle(.plain)
                                            .help(sticker.emoji)
                                        }
                                    }
                                }
                                .frame(maxHeight: 220)
                            }
                        }
                        .padding(12)
                        .frame(width: 268, height: 244)
                        .task {
                            guard telegramStickers.isEmpty,
                                  let acc = appState.account(for: target.accountID) else { return }
                            isLoadingTelegramStickers = true
                            telegramStickersError = nil
                            do {
                                telegramStickers = try await appState.nativeProtocols.listTelegramStickers(account: acc)
                            } catch {
                                telegramStickersError = error.localizedDescription
                            }
                            isLoadingTelegramStickers = false
                        }
                    }
                }

                composerField

                let joinedSendTargets = appState.joinedConversations(for: conversation)
                let activeSendTarget = resolvedJoinedActionTarget()
                let isSendDisabled = draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && pendingAttachments.isEmpty

                Button {
                    sendCurrentDraft(targetConversation: joinedSendTargets.count > 1 ? activeSendTarget : nil)
                } label: {
                    if joinedSendTargets.count > 1 && isHoveringSendButton {
                        let activeDesc = appState.registry.descriptor(for: activeSendTarget.providerID)
                        MessengerBadgeView(descriptor: activeDesc, fallbackID: activeSendTarget.providerID, size: 32)
                    } else {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isSendDisabled ? Color.accentColor.opacity(0.4) : Color.accentColor)
                            )
                    }
                }
                .buttonStyle(.plain)
                .onHover { isHoveringSendButton = $0 }
                .accessibilityIdentifier("composerSendButton")
                .disabled(isSendDisabled)
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                        if joinedSendTargets.count > 1 {
                            isSendProviderMenuPresented = true
                        }
                    }
                )
                .popover(isPresented: $isSendProviderMenuPresented, arrowEdge: .top) {
                    HStack(spacing: 6) {
                        ForEach(joinedSendTargets) { target in
                            let targetDesc = appState.registry.descriptor(for: target.providerID)
                            Button {
                                overrideSendConversationID = target.id
                                isSendProviderMenuPresented = false
                                sendCurrentDraft(targetConversation: target)
                            } label: {
                                MessengerBadgeView(descriptor: targetDesc, fallbackID: target.providerID, size: 32)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(target.id == activeSendTarget.id ? Color.accentColor : Color.clear, lineWidth: 2)
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(targetDesc?.displayName ?? target.providerID.rawValue)
                        }
                    }
                    .padding(8)
                    .padding(6)
                    .frame(minWidth: 190)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, smartRepliesEnabled ? 6 : 12)
        .padding(.bottom, 12)
        .background(.bar)
        .modifier(ComposerPasteModifier { providers in
            handleItemProvidersPaste(providers)
        })
    }

    @ViewBuilder
    private var composerField: some View {
        #if os(macOS)
        ComposerTextView(
            text: $draftText,
            placeholder: L("Write a message"),
            focusTick: composerFocusTick,
            onSubmit: { sendCurrentDraft() }
        )
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.secondary.opacity(0.08)))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 0.75)
        )
        #else
        TextField(L("Write a message"), text: $draftText, axis: .vertical)
            .accessibilityIdentifier("composerTextField")
            .focused($isComposerFocused)
            .lineLimit(1...4)
            .textFieldStyle(.plain)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(minHeight: 32)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.secondary.opacity(0.08)))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 0.75)
            )
            .onSubmit { sendCurrentDraft() }
        #endif
    }

    @ViewBuilder
    private var pendingAttachmentsStrip: some View {
        let limits = descriptor?.attachmentLimits ?? .default
        let validItems = pendingAttachments.filter { $0.byteSize <= limits.limitBytes(isImage: $0.isImage) }
        let oversizedItems = pendingAttachments.filter { $0.byteSize > limits.limitBytes(isImage: $0.isImage) }
        let batches = limits.partitionIntoBatches(validItems, byteSize: { $0.byteSize })

        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(pendingAttachments) { item in
                        let maxBytes = limits.limitBytes(isImage: item.isImage)
                        let isOversized = item.byteSize > maxBytes
                        PendingComposerAttachmentCard(
                            item: item,
                            isOversized: isOversized,
                            onRemove: {
                                pendingAttachments.removeAll { $0.id == item.id }
                            }
                        )
                    }
                }
                .padding(.vertical, 2)
            }

            if !oversizedItems.isEmpty {
                let maxFileStr = ByteCountFormatter.string(fromByteCount: limits.maxFileSizeBytes, countStyle: .file)
                let maxImgStr = ByteCountFormatter.string(fromByteCount: limits.maxImageSizeBytes, countStyle: .file)
                Text("Exceeds \(descriptor?.displayName ?? "messenger") limit (img \(maxImgStr), file \(maxFileStr)): \(oversizedItems.map(\.filename).joined(separator: ", "))")
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            } else if batches.count > 1 {
                let batchMaxStr = ByteCountFormatter.string(fromByteCount: limits.maxBatchTotalBytes, countStyle: .file)
                Text("Will send \(validItems.count) files in \(batches.count) batches (max \(limits.maxFilesPerBatch) files / \(batchMaxStr) per batch for \(descriptor?.displayName ?? "messenger"))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.secondary.opacity(0.10)))
    }

    private func mediaGalleryItems(including tapped: AttachmentPreviewItem) -> (items: [AttachmentPreviewItem], initialIndex: Int) {
        var collected: [AttachmentPreviewItem] = []
        var seenIDs = Set<UUID>()
        for msg in appState.messages {
            for att in msg.attachments {
                guard !seenIDs.contains(att.id),
                      let localPath = att.localPath,
                      !localPath.isEmpty,
                      FileManager.default.fileExists(atPath: localPath) else { continue }
                let fileURL = URL(fileURLWithPath: localPath)
                let isMedia = AttachmentPreviewItem.isImageAttachment(att, url: fileURL)
                    || AttachmentPreviewItem.isVideoAttachment(att, url: fileURL)
                guard isMedia else { continue }
                seenIDs.insert(att.id)
                collected.append(AttachmentPreviewItem(id: att.id, attachment: att, fileURL: fileURL, timestamp: msg.timestamp, message: msg))
            }
        }
        if let existingIdx = collected.firstIndex(where: { $0.id == tapped.id || $0.fileURL == tapped.fileURL }) {
            return (collected, existingIdx)
        }
        if AttachmentPreviewItem.isImageAttachment(tapped.attachment, url: tapped.fileURL)
            || AttachmentPreviewItem.isVideoAttachment(tapped.attachment, url: tapped.fileURL) {
            collected.append(tapped)
            return (collected, collected.count - 1)
        }
        return ([tapped], 0)
    }

    private func openAttachmentPreview(_ item: AttachmentPreviewItem) {
        let gallery = mediaGalleryItems(including: item)
        #if os(macOS)
        AttachmentPreviewWindowController.shared.show(items: gallery.items, initialIndex: gallery.initialIndex, appState: appState)
        #else
        previewItem = item
        #endif
    }

    @ViewBuilder
    private func messageGroupRow(group: MessageDisplayGroup, quoteMap: [String: Message], proxy: ScrollViewProxy) -> some View {
        let _ = { if scrollPerf.isScrolling { scrollPerf.rowEvalCount += 1 } }()
        let msg = group.primaryMessage
        let attachmentSourceByID = Dictionary(
            group.galleryItems.map { ($0.attachment.id, $0.message) },
            uniquingKeysWith: { first, _ in first }
        )
        let groupMessageIDs = Set(group.messages.map(\.id))
        let isJoined = appState.isJoinedConversation(conversation)
        let msgDesc = appState.registry.descriptor(for: msg.providerID)
        MessageBubbleView(
            message: msg,
            brandHex: (isJoined ? msgDesc?.brandColorHex : descriptor?.brandColorHex) ?? "#3B82F6",
            showSenderName: conversation.isGroup && !msg.isOutgoing,
            quotedMessage: msg.replyToMessageID.flatMap { quoteMap[$0] },
            downloadingAttachmentIDs: appState.downloadingAttachmentIDs,
            attachmentErrors: appState.attachmentErrorByID,
            galleryItems: group.isGallery ? group.galleryItems : nil,
            chatAreaWidth: chatAreaWidth,
            onReply: {
                appState.editingTarget = nil
                appState.replyTarget = msg
            },
            onSenderTap: makeSenderTap(for: msg),
            onMentionTap: makeMentionTap(for: msg),
            onQuoteTap: msg.replyToMessageID.map { remoteID in { navigateToQuote(remoteID: remoteID, proxy: proxy) } },
            isQuoteTargetHighlighted: highlightedQuoteTargetID.map { groupMessageIDs.contains($0) } ?? false,
            onReact: supportsReactions ? { emoji in handleReaction(emoji, on: msg) } : nil,
            reactionRevealToken: reactionRevealRequest?.messageID == msg.id ? reactionRevealRequest?.token : nil,
            onRevealReactions: {
                guard reactionRevealRequest?.messageID == msg.id else { return }
                reactionRevealRequest = nil
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(MessageBubbleView.reactionScrollAnchor(for: msg.id))
                }
            },
            onDelete: {
                Task { await appState.deleteMessages(group.messages) }
            },
            onEdit: group.messages.count == 1 ? {
                appState.replyTarget = nil
                appState.editingTarget = msg
                draftText = msg.body
                focusComposer()
            } : nil,
            onRetry: {
                Task { for m in group.messages where m.deliveryStatus == .failed { await appState.retryMessage(m) } }
            },
            onDownloadAttachment: { att in handleDownloadAttachment(att, msg: msg, sourceByID: attachmentSourceByID) },
            onPreviewAttachment: { att, url in handlePreviewAttachment(att, url: url, msg: msg, sourceByID: attachmentSourceByID) },
            onSaveAttachment: { att, url in
                #if os(macOS)
                saveAttachmentToDisk(attachment: att, sourceURL: url)
                #endif
            },
            isSelectionMode: isSelectionMode,
            isMessageSelected: !groupMessageIDs.isDisjoint(with: selectedMessageIDs),
            selectedAttachmentIDs: selectedAttachmentIDs(in: groupMessageIDs),
            onToggleSelectMessage: { toggleSelectGroup(groupMessageIDs) },
            onForwardMessage: { forwardGroup(group, groupMessageIDs: groupMessageIDs) },
            onTogglePin: { Task { await appState.togglePinMessage(msg) } },
            onToggleSelectAttachment: { att in
                let sourceMsg = attachmentSourceByID[att.id] ?? msg
                let ref = ForwardAttachmentRef(messageID: sourceMsg.id, attachmentID: att.id)
                if selectedAttachments.contains(ref) { selectedAttachments.remove(ref) }
                else { selectedAttachments.insert(ref) }
            },
            onForwardAttachment: { att in handleForwardAttachment(att, msg: msg, sourceByID: attachmentSourceByID) },
            dragPayload: buildMessageDragPayload(for: msg, group: group, groupMessageIDs: groupMessageIDs, sourceByID: attachmentSourceByID),
            attachmentDragPayloads: buildAttachmentDragPayloads(for: msg, sourceByID: attachmentSourceByID),
            showProviderBadge: isJoined,
            providerDescriptor: msgDesc
        )
        .id(group.id)
        .onScrollVisibilityChange(threshold: 0.01) { visible in
            handleVisibilityChange(visible: visible, group: group)
        }
        .task(id: group.galleryItems.map(\.attachment)) {
            await prefetchGroupMedia(group.messages)
        }
    }

    private func handleVisibilityChange(visible: Bool, group: MessageDisplayGroup) {
        if scrollPerf.isScrolling {
            scrollPerf.visibilityChanges += 1
        }
        let ids = Set(group.messages.map(\.id))
        visibleReactions.update(visible: visible, ids: ids)
    }

    private func handleDownloadAttachment(_ att: MessageAttachment, msg: Message, sourceByID: [UUID: Message]) {
        let sourceMsg = sourceByID[att.id] ?? msg
        Task {
            if let path = await appState.downloadAttachment(message: sourceMsg, attachment: att),
               !AttachmentBubbleCard.isAudioFile(att),
               !AttachmentBubbleCard.isVideoFile(att),
               !AttachmentBubbleCard.isAnimatedSticker(att)
            {
                openAttachmentPreview(AttachmentPreviewItem(
                    id: att.id,
                    attachment: att.updatingLocalPath(path),
                    fileURL: URL(fileURLWithPath: path),
                    timestamp: sourceMsg.timestamp,
                    message: sourceMsg
                ))
            }
        }
    }

    private func handlePreviewAttachment(_ att: MessageAttachment, url: URL, msg: Message, sourceByID: [UUID: Message]) {
        let sourceMsg = sourceByID[att.id] ?? msg
        openAttachmentPreview(AttachmentPreviewItem(
            id: att.id,
            attachment: att,
            fileURL: url,
            timestamp: sourceMsg.timestamp,
            message: sourceMsg
        ))
    }

    private func toggleSelectGroup(_ groupMessageIDs: Set<UUID>) {
        if !groupMessageIDs.isDisjoint(with: selectedMessageIDs) {
            selectedMessageIDs.subtract(groupMessageIDs)
        } else {
            selectedMessageIDs.formUnion(groupMessageIDs)
        }
    }

    private func forwardGroup(_ group: MessageDisplayGroup, groupMessageIDs: Set<UUID>) {
        if isSelectionMode && !groupMessageIDs.isDisjoint(with: selectedMessageIDs) {
            pendingForwardPayload = currentSelectionPayload()
        } else {
            pendingForwardPayload = ForwardDragPayload(messageIDs: group.messages.map(\.id), attachments: [])
        }
    }

    private func handleForwardAttachment(_ att: MessageAttachment, msg: Message, sourceByID: [UUID: Message]) {
        let sourceMsg = sourceByID[att.id] ?? msg
        let ref = ForwardAttachmentRef(messageID: sourceMsg.id, attachmentID: att.id)
        if isSelectionMode && selectedAttachments.contains(ref) {
            pendingForwardPayload = currentSelectionPayload()
        } else {
            pendingForwardPayload = ForwardDragPayload(messageIDs: [], attachments: [ref])
        }
    }

    private func makeSenderTap(for msg: Message) -> (() -> Void)? {
        guard conversation.isGroup && !msg.isOutgoing else { return nil }
        return { Task { await appState.selectConversation(withParticipant: msg) } }
    }

    private func makeMentionTap(for msg: Message) -> (MessageMention) -> Void {
        return { mention in
            if mention.kind == .everyone {
                isConversationInformationPresented = true
            } else {
                Task { await appState.selectConversation(with: mention, in: msg) }
            }
        }
    }

    private func handleReaction(_ emoji: String, on msg: Message) {
        let ownEmoji = appState.messages.first(where: { $0.id == msg.id })?
            .reactions.first(where: \.isFromMe)?.emoji
        reactionRevealRequest = ownEmoji == emoji ? nil : (msg.id, UUID())
        Task { await appState.toggleReaction(emoji: emoji, on: msg) }
    }

    private func selectedAttachmentIDs(in groupMessageIDs: Set<UUID>) -> Set<UUID> {
        Set(
            selectedAttachments
                .filter { groupMessageIDs.contains($0.messageID) }
                .map(\.attachmentID)
        )
    }

    private func buildMessageDragPayload(for msg: Message, group: MessageDisplayGroup, groupMessageIDs: Set<UUID>, sourceByID: [UUID: Message]) -> String {
        if isSelectionMode && (
            !groupMessageIDs.isDisjoint(with: selectedMessageIDs)
            || msg.attachments.contains(where: { att in
                let sourceMsg = sourceByID[att.id] ?? msg
                return selectedAttachments.contains(ForwardAttachmentRef(messageID: sourceMsg.id, attachmentID: att.id))
            })
        ) {
            return currentSelectionPayload().encodedString()
        }
        return ForwardDragPayload(messageIDs: group.messages.map(\.id), attachments: []).encodedString()
    }

    private func buildAttachmentDragPayloads(for msg: Message, sourceByID: [UUID: Message]) -> [UUID: String] {
        var result: [UUID: String] = [:]
        for att in msg.attachments {
            let sourceMsg = sourceByID[att.id] ?? msg
            let ref = ForwardAttachmentRef(messageID: sourceMsg.id, attachmentID: att.id)
            if isSelectionMode && (selectedAttachments.contains(ref) || selectedMessageIDs.contains(sourceMsg.id)) {
                result[att.id] = currentSelectionPayload().encodedString()
            } else {
                result[att.id] = ForwardDragPayload(messageIDs: [], attachments: [ref]).encodedString()
            }
        }
        return result
    }

    private func prefetchGroupMedia(_ messages: [Message]) async {
        for m in messages {
            await appState.prefetchVisibleMedia(in: m)
        }
    }

    private func sendCurrentDraft(targetConversation: Conversation? = nil) {
        let resolvedTarget: Conversation? = targetConversation ?? {
            let joinedSendTargets = appState.joinedConversations(for: conversation)
            guard joinedSendTargets.count > 1 else { return nil }
            return resolvedJoinedActionTarget()
        }()
        let text = draftText
        let subj = draftSubject
        let queued = pendingAttachments
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let editingTarget = appState.editingTarget {
            guard hasText else { return }
            draftText = ""
            Task {
                await appState.editMessage(editingTarget, newBody: text)
            }
            return
        }
        guard hasText || !queued.isEmpty else { return }
        quoteNavigationTask?.cancel()
        isNavigatingQuote = false
        highlightedQuoteTargetID = nil
        appState.setSelectedChatNearBottom(true)
        sendScrollRequest = UUID()
        draftText = ""
        pendingAttachments = []
        Task {
            if !queued.isEmpty {
                await appState.sendAttachments(
                    fileURLs: queued.map(\.url),
                    caption: text,
                    explicitReplyTo: appState.replyTarget,
                    explicitSubject: subj.isEmpty ? nil : subj,
                    targetConversation: resolvedTarget
                )
            } else {
                await appState.sendMessage(
                    text: text,
                    explicitReplyTo: appState.replyTarget,
                    explicitSubject: subj.isEmpty ? nil : subj,
                    targetConversation: resolvedTarget
                )
            }
            draftSubject = ""
        }
    }

    private func appendAttachments(from urls: [URL]) {
        let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "tiff", "bmp"]
        for url in urls {
            let didAccess = url.startAccessingSecurityScopedResource()
            defer {
                if didAccess { url.stopAccessingSecurityScopedResource() }
            }

            let ext = url.pathExtension.lowercased()
            let utType = UTType(filenameExtension: ext)
            let isImage = (utType?.conforms(to: .image) == true) || imageExtensions.contains(ext)
            let filename = url.lastPathComponent.isEmpty ? "Attachment" : url.lastPathComponent
            let byteSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0

            // Stage security-scoped URL immediately into temp if needed so thumbnails & sending never lose permission
            var stagedURL = url
            if didAccess || !FileManager.default.isReadableFile(atPath: url.path) {
                if let copied = stageTempFile(from: url, filename: filename) {
                    stagedURL = copied
                }
            }

            let item = PendingComposerAttachment(
                url: stagedURL,
                filename: filename,
                byteSize: byteSize,
                isImage: isImage
            )
            pendingAttachments.append(item)
        }
    }

    private func stageTempFile(from sourceURL: URL, filename: String) -> URL? {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("multum-pasted-media", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("\(UUID().uuidString)-\(filename)")
        do {
            try FileManager.default.copyItem(at: sourceURL, to: dest)
            return dest
        } catch {
            return nil
        }
    }

    private func writePastedPNG(_ pngData: Data, prefix: String = "Clipboard Image") -> URL? {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("multum-pasted-media", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = Int(Date().timeIntervalSince1970)
        let dest = dir.appendingPathComponent("\(prefix)-\(stamp)-\(UUID().uuidString.prefix(6)).png")
        do {
            try pngData.write(to: dest, options: .atomic)
            return dest
        } catch {
            return nil
        }
    }

    private func focusComposer() {
        DispatchQueue.main.async {
            isComposerFocused = true
            composerFocusTick += 1
        }
    }

    #if os(macOS)
    private func installPasteMonitorIfNeeded() {
        guard pasteKeyMonitor == nil else { return }
        pasteKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let isVKey = event.keyCode == 9 || event.charactersIgnoringModifiers?.lowercased() == "v"
            guard flags == .command, isVKey else {
                return event
            }
            if pasteClipboardMediaIfPresent() {
                return nil
            }
            return event
        }
    }

    @discardableResult
    private func pasteClipboardMediaIfPresent() -> Bool {
        let pb = NSPasteboard.general

        // Check file URLs first (Finder puts both a file URL and an icon TIFF on the pasteboard)
        if let fileURLs = pb.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !fileURLs.isEmpty {
            appendAttachments(from: fileURLs)
            return true
        }

        // Fast path: direct PNG bytes on the pasteboard
        if let pngData = pb.data(forType: .png),
           !pngData.isEmpty,
           let url = writePastedPNG(pngData)
        {
            appendAttachments(from: [url])
            return true
        }

        // Check raw bitmap image objects or NSImage(pasteboard:) fallback (screenshots, browser "Copy Image", Preview)
        let readImages = pb.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage]
        let images: [NSImage] = (readImages?.isEmpty == false) ? (readImages ?? []) : (NSImage(pasteboard: pb).map { [$0] } ?? [])
        if !images.isEmpty {
            var addedAny = false
            for img in images {
                if let tiff = img.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]),
                   let url = writePastedPNG(png)
                {
                    appendAttachments(from: [url])
                    addedAny = true
                }
            }
            if addedAny { return true }
        }

        return false
    }
    #endif

    private func pasteFromSystemClipboard() {
        #if os(macOS)
        if pasteClipboardMediaIfPresent() {
            return
        }
        if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
            draftText += text
        }
        #else
        let pb = UIPasteboard.general
        if pb.hasImages, let images = pb.images, !images.isEmpty {
            for img in images {
                if let png = img.pngData(), let url = writePastedPNG(png) {
                    appendAttachments(from: [url])
                }
            }
        } else if pb.hasURLs, let url = pb.url, url.isFileURL {
            appendAttachments(from: [url])
        } else if let text = pb.string, !text.isEmpty {
            draftText += text
        }
        #endif
    }

    private func handleItemProvidersPaste(_ providers: [NSItemProvider]) {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let resolvedURL: URL?
                    if let data = item as? Data {
                        resolvedURL = URL(dataRepresentation: data, relativeTo: nil)
                    } else if let url = item as? URL {
                        resolvedURL = url
                    } else {
                        resolvedURL = nil
                    }
                    guard let resolvedURL else { return }
                    Task { @MainActor in
                        self.appendAttachments(from: [resolvedURL])
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.png.identifier) { data, _ in
                    if let data {
                        Task { @MainActor in
                            if let url = self.writePastedPNG(data) {
                                self.appendAttachments(from: [url])
                            }
                        }
                        return
                    }
                    provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { rawData, _ in
                        guard let rawData else { return }
                        #if os(macOS)
                        let pngData = NSImage(data: rawData).flatMap { img in
                            img.tiffRepresentation
                                .flatMap { NSBitmapImageRep(data: $0) }?
                                .representation(using: .png, properties: [:])
                        } ?? rawData
                        #else
                        let pngData = UIImage(data: rawData)?.pngData() ?? rawData
                        #endif
                        Task { @MainActor in
                            if let url = self.writePastedPNG(pngData) {
                                self.appendAttachments(from: [url])
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct PendingComposerAttachmentCard: View {
    let item: PendingComposerAttachment
    let isOversized: Bool
    let onRemove: () -> Void

    @State private var thumbnail: Image?

    var body: some View {
        Group {
            if item.isImage {
                ZStack(alignment: .topTrailing) {
                    Group {
                        if let thumbnail {
                            thumbnail
                                .resizable()
                                .scaledToFill()
                        } else {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.secondary.opacity(0.18))
                                .overlay {
                                    Image(systemName: "photo")
                                        .foregroundStyle(.secondary)
                                }
                        }
                    }
                    .frame(width: 60, height: 60)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(isOversized ? Color.red : Color.secondary.opacity(0.25), lineWidth: isOversized ? 2 : 0.75)
                    )
                    .overlay(alignment: .bottomLeading) {
                        Text(ByteCountFormatter.string(fromByteCount: item.byteSize, countStyle: .file))
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(isOversized ? Color.red.opacity(0.85) : Color.black.opacity(0.6)))
                            .padding(3)
                    }

                    Button(action: onRemove) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.black.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                    .padding(2)
                    .help("Remove \(item.filename)")
                }
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "doc.fill")
                        .font(.caption)
                        .foregroundStyle(isOversized ? .red : .accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.filename)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Text(ByteCountFormatter.string(fromByteCount: item.byteSize, countStyle: .file))
                            .font(.caption2)
                            .foregroundStyle(isOversized ? .red : .secondary)
                    }
                    Button(action: onRemove) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: 190, minHeight: 60, maxHeight: 60)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.secondary.opacity(0.12))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(isOversized ? Color.red : Color.clear, lineWidth: 1.5)
                )
            }
        }
        .task(id: item.url) {
            guard item.isImage, thumbnail == nil else { return }
            let path = item.url.path
            #if os(macOS)
            if let nsImage = NSImage(contentsOfFile: path) {
                thumbnail = Image(nsImage: nsImage)
            }
            #else
            if let uiImage = UIImage(contentsOfFile: path) {
                thumbnail = Image(uiImage: uiImage)
            }
            #endif
        }
    }
}

private struct ComposerPasteModifier: ViewModifier {
    let onPaste: ([NSItemProvider]) -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(macOS)
        content.onPasteCommand(of: [.image, .png, .tiff, .fileURL], perform: onPaste)
        #else
        content
        #endif
    }
}


private struct TelegramStickerCellView: View {
    @Environment(AppState.self) private var appState
    let sticker: TelegramNativeSession.StickerItem
    let targetAccount: Account?
    @State private var localPath: String?

    var body: some View {
        ZStack {
            if let path = localPath {
                if sticker.mimeType.lowercased() == "application/x-tgsticker" {
                    TGSAnimatedStickerPlayer(url: URL(fileURLWithPath: path), size: 38)
                        .frame(width: 38, height: 38)
                } else {
                    #if os(macOS)
                    if let nsImage = NSImage(contentsOfFile: path) {
                        Image(nsImage: nsImage)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 38, height: 38)
                    } else {
                        fallbackEmoji
                    }
                    #else
                    if let uiImage = UIImage(contentsOfFile: path) {
                        Image(uiImage: uiImage)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 38, height: 38)
                    } else {
                        fallbackEmoji
                    }
                    #endif
                }
            } else {
                fallbackEmoji
            }
        }
        .task(id: sticker.id) {
            guard localPath == nil, let account = targetAccount else { return }
            localPath = try? await appState.nativeProtocols.downloadTelegramSticker(
                account: account,
                sticker: sticker
            )
        }
    }

    private var fallbackEmoji: some View {
        Text(sticker.emoji.isEmpty ? "🏷️" : sticker.emoji)
            .font(.title2)
    }
}
