import SwiftUI
import Translation
import MultumCore
#if os(macOS)
import AppKit
#endif

extension ChatDetailView {
    var headerBar: some View {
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

    var headerIdentity: some View {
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

    var headerIdentityLabel: some View {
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

    func collapseChatSearch() {
        appState.clearChatSearch()
        isChatSearchFocused = false
        withAnimation(.easeInOut(duration: 0.16)) {
            isChatSearchExpanded = false
        }
    }

    var chatSearchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)

            #if os(macOS)
            ToolbarSearchField(
                placeholder: L("Search in chat"),
                text: Binding(
                    get: { appState.chatSearchText },
                    set: { appState.updateChatSearch(query: $0, conversation: conversation) }
                ),
                onCancel: {
                    collapseChatSearch()
                }
            )
            .frame(minWidth: 120, maxWidth: 220)
            .frame(height: 18)
            #else
            TextField(
                L("Search in chat"),
                text: Binding(
                    get: { appState.chatSearchText },
                    set: { appState.updateChatSearch(query: $0, conversation: conversation) }
                )
            )
            .textFieldStyle(.plain)
            .font(.subheadline)
            .focused($isChatSearchFocused)
            .onAppear {
                DispatchQueue.main.async {
                    isChatSearchFocused = true
                }
            }
            #endif

            if appState.isChatSearchRemoteLoading {
                MultumSpinnerView(height: 14)
            }

            Button {
                collapseChatSearch()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .hoverTooltip(L("Close search"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(minWidth: 160, maxWidth: 260)
        .background(
            Capsule(style: .continuous)
                .fill(Color.secondary.opacity(0.14))
        )
        .transition(.opacity.combined(with: .move(edge: .trailing)))
    }

    var chatSearchToolbarButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                isChatSearchExpanded = true
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                isChatSearchFocused = true
            }
        } label: {
            Label(L("Search in chat"), systemImage: "magnifyingglass")
                .font(.system(size: 14))
                .frame(width: 20, height: 20)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel(L("Search in chat"))
        .hoverTooltip(L("Search in chat"))
    }

    var audioCallToolbarButton: some View {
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
        .hoverTooltip(L("Start audio call"))
    }

    var videoCallToolbarButton: some View {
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
        .hoverTooltip(L("Start video call"))
    }

    var archiveToolbarButton: some View {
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
        .hoverTooltip(conversation.isArchived ? L("Unarchive chat") : L("Move to Archive"))
    }

    var autoTranslateToolbarButton: some View {
        let isEnabled = (conversation.autoTranslateLanguage?.isEmpty == false)
        return Button {
            showAutoTranslateSheet = true
        } label: {
            Label(isEnabled ? L("Auto-translate settings") : L("Enable auto-translate"),
                  systemImage: "globe")
                .font(.system(size: 14))
                .foregroundStyle(isEnabled ? Color.primary : Color.secondary.opacity(0.45))
                .frame(width: 20, height: 20)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel(isEnabled ? L("Auto-translate settings") : L("Enable auto-translate"))
        .hoverTooltip(isEnabled ? L("Auto-translate settings") : L("Auto-translate"))
        .popover(isPresented: $showAutoTranslateSheet, arrowEdge: .bottom) {
            ChatAutoTranslateSheet(conversation: conversation, translationError: autoTranslationError) {
                autoTranslationRetryToken = UUID()
            }
            .environment(\.locale, LocalizationManager.shared.effectiveLocale)
        }
        .overlay(alignment: .topTrailing) {
            if autoTranslationError != nil {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 8)).foregroundStyle(.orange)
                    .allowsHitTesting(false)
            }
        }
    }

    var summaryToolbarButton: some View {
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
        .hoverTooltip(L("Summary"))
        .disabled(appState.isSummarizing)
    }

    var smartRepliesToolbarButton: some View {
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

    var headerActions: some View {
        HStack(spacing: 8) {
            if appState.isLoadingMessages || appState.isLoadingOlderMessages {
                MultumSpinnerView(height: 19)
                    .padding(.trailing, 2)
            }
            if isChatSearchExpanded {
                chatSearchField
            } else {
                chatSearchToolbarButton
            }
            if callTargetDescriptor?.capabilities.contains(.audioCalls) == true {
                audioCallToolbarButton
            }
            if callTargetDescriptor?.capabilities.contains(.videoCalls) == true {
                videoCallToolbarButton
            }
            archiveToolbarButton
            autoTranslateToolbarButton
            summaryToolbarButton
            if !smartRepliesEnabled {
                smartRepliesToolbarButton
            }
        }
        .labelStyle(.iconOnly)
    }

    var chatSearchResultsView: some View {
        Group {
            if appState.chatSearchResults.isEmpty {
                if appState.isChatSearchLoading || appState.isChatSearchRemoteLoading {
                    VStack(spacing: 10) {
                        MultumSpinnerView(height: 24)
                        Text(L("Searching..."))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 28))
                            .foregroundStyle(.secondary)
                        Text(L("No messages found"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            if appState.isChatSearchRemoteLoading {
                                HStack(spacing: 8) {
                                    Spacer()
                                    MultumSpinnerView(height: 16)
                                    Text(L("Searching..."))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                }
                                .padding(.vertical, 8)
                            }
                            ForEach(appState.chatSearchResults) { message in
                                Button {
                                    pendingSearchJumpMessage = message
                                    collapseChatSearch()
                                } label: {
                                    chatSearchResultRow(message)
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 6)
                                }
                                .buttonStyle(.plain)
                                .id(message.id)
                                Divider()
                                    .padding(.leading, 16)
                            }
                            Color.clear
                                .frame(height: 1)
                                .id("chat-search-bottom")
                        }
                    }
                    .defaultScrollAnchor(.bottom)
                    .onChange(of: appState.chatSearchResults.last?.id) { _, _ in
                        proxy.scrollTo("chat-search-bottom", anchor: .bottom)
                    }
                }
            }
        }
    }

    private func chatSearchResultRow(_ message: Message) -> some View {
        let preview: String = {
            let trimmed = message.body.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let cleaned = ChatRowPreviewContent.stripHTMLPreview(trimmed)
                let readable = TGSStickerDecoder.humanReadablePreview(cleaned)
                if !readable.isEmpty {
                    return readable
                }
            }
            if let subject = message.subject?.trimmingCharacters(in: .whitespacesAndNewlines), !subject.isEmpty {
                return subject
            }
            if let att = message.attachments.first {
                return TGSStickerDecoder.attachmentPreviewLabel(filename: att.filename, mimeType: att.mimeType)
            }
            return ""
        }()

        return HStack(alignment: .top, spacing: 10) {
            if appState.isJoinedConversation(conversation) {
                MessengerBadgeView(
                    descriptor: appState.registry.descriptor(for: message.providerID),
                    fallbackID: message.providerID,
                    size: 22
                )
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(message.isOutgoing ? L("You") : message.senderName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer()
                    Text(MessageTimestampFormatter.format(message.timestamp))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let subject = message.subject?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !subject.isEmpty, subject != preview {
                    Text(subject)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(preview)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    var selectionActionBar: some View {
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

            Button(L("Cancel")) {
                clearSelection()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
    }

    func pinnedMessageBanner(_ pinnedMsg: Message) -> some View {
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
            .hoverTooltip(L("Unpin message"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
    }

    func aiSummaryBanner(_ summary: IntelligenceSummary, availableHeight: CGFloat) -> some View {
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

}

#if os(macOS)
/// Native NSTextField wrapper for macOS toolbar search fields so initial focus
/// works reliably immediately after expanding the search capsule.
private struct ToolbarSearchField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    let onCancel: () -> Void

    final class FocusingTextField: NSTextField {
        private var didRequestInitialFocus = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, !didRequestInitialFocus else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window, !self.didRequestInitialFocus else { return }
                if window.makeFirstResponder(self) {
                    self.didRequestInitialFocus = true
                }
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: ToolbarSearchField

        init(_ parent: ToolbarSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onCancel()
                return true
            }
            return false
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> FocusingTextField {
        let field = FocusingTextField()
        field.delegate = context.coordinator
        field.placeholderString = placeholder
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.lineBreakMode = .byTruncatingTail
        field.stringValue = text
        return field
    }

    func updateNSView(_ nsView: FocusingTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        nsView.placeholderString = placeholder
    }
}
#endif
