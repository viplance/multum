import SwiftUI
import UniformTypeIdentifiers
import MultumCore

struct ChatDetailView: View {
    @Environment(AppState.self) private var appState
    let conversation: Conversation

    @State private var draftText: String = ""
    @State private var draftSubject: String = ""
    @State private var previewItem: AttachmentPreviewItem?
    @State private var isEmojiPickerPresented: Bool = false
    @State private var isFileImporterPresented: Bool = false
    @State private var pendingAttachmentURL: URL?
    @State private var loadedStreamConversationID: UUID?

    private static let composerEmojis: [String] = [
        "😀", "😂", "🥹", "😍", "🥳", "😎", "🤔", "😢",
        "👍", "👎", "❤️", "🔥", "🎉", "👏", "🙏", "💯",
        "✅", "👀", "🤝", "🚀", "✨", "💬", "📎", "☕️"
    ]

    private var messagesByRemoteID: [String: Message] {
        var map: [String: Message] = [:]
        for msg in appState.messages where !msg.remoteID.isEmpty {
            map[msg.remoteID] = msg
        }
        return map
    }

    private var descriptor: ProviderDescriptor? {
        appState.registry.descriptor(for: conversation.providerID)
    }

    private var account: Account? {
        appState.account(for: conversation.accountID)
    }

    private var isEmailConversation: Bool {
        descriptor?.capabilities.contains(.emailThreading) ?? (conversation.providerID == .email)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if let summary = appState.activeSummary {
                aiSummaryBanner(summary)
                Divider()
            }

            if isEmailConversation {
                EmailThreadView(
                    messages: appState.messages,
                    onReplyToMessage: { message in
                        appState.replyTarget = message
                        let baseSubj = EmailThreadingEngine.normalizedSubject(message.subject)
                        draftSubject = baseSubj == "(no subject)" ? "" : "Re: \(baseSubj)"
                    }
                )
            } else {
                standardMessageStream
            }

            Divider()
            composerArea
        }
        .sheet(item: $previewItem) { item in
            AttachmentPreviewSheet(item: item)
        }
    }

    private var headerBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                headerIdentity
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 12)
                headerActions(compact: false)
            }

            VStack(alignment: .leading, spacing: 8) {
                headerIdentity
                HStack(spacing: 8) {
                    headerActions(compact: false)
                    Spacer(minLength: 0)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                headerIdentity
                HStack(spacing: 8) {
                    headerActions(compact: true)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var headerIdentity: some View {
        HStack(spacing: 12) {
            MessengerBadgeView(descriptor: descriptor, fallbackID: conversation.providerID, size: 32)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(conversation.title)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let acc = account {
                        Text(acc.displayName)
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.secondary.opacity(0.14)))
                            .foregroundStyle(.secondary)
                    }
                }
                if let subtitle = conversation.subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
    }

    @ViewBuilder
    private func headerActions(compact: Bool) -> some View {
        HStack(spacing: 8) {
            if descriptor?.capabilities.contains(.audioCalls) == true {
                Button {
                    Task { await appState.startCall(mediaKind: .audio) }
                } label: {
                    Label("Audio", systemImage: "phone.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .help("Start audio call")
            }

            if descriptor?.capabilities.contains(.videoCalls) == true {
                Button {
                    Task { await appState.startCall(mediaKind: .video) }
                } label: {
                    Label("Video", systemImage: "video.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .help("Start video call")
            }

            Button {
                Task { await appState.setConversationArchived(conversation, archived: !conversation.isArchived) }
            } label: {
                Label(
                    conversation.isArchived ? "Unarchive" : "Move to Archive",
                    systemImage: conversation.isArchived ? "tray.and.arrow.up" : "archivebox"
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
            .hoverTooltip(conversation.isArchived ? "Unarchive chat" : "Move to Archive")

            Button {
                Task { await appState.summarizeSelectedConversation() }
            } label: {
                if appState.isSummarizing {
                    ProgressView().controlSize(.small)
                } else {
                    Label("AI Summary", systemImage: "apple.intelligence")
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.purple)
            .controlSize(.small)
            .fixedSize()
            .help("Summarize conversation with Apple On-Device Intelligence")
        }
        .modifier(HeaderActionLabelStyleModifier(compact: compact))
    }

    private func aiSummaryBanner(_ summary: IntelligenceSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(summary.engineLabel, systemImage: "apple.intelligence")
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
            Text(summary.summaryText)
                .font(.caption)
                .foregroundStyle(.primary)
        }
        .padding(12)
        .background(Color.purple.opacity(0.08))
    }

    private var standardMessageStream: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if appState.messages.isEmpty && appState.isLoadingMessages {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Loading messages...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 240)
                } else {
                    LazyVStack(spacing: 10) {
                        if !appState.messages.isEmpty {
                            topHistoryLoader
                        }
                        let quoteMap = messagesByRemoteID
                        ForEach(appState.messages) { msg in
                            MessageBubbleView(
                                message: msg,
                                brandHex: descriptor?.brandColorHex ?? "#3B82F6",
                                showSenderName: conversation.isGroup && !msg.isOutgoing,
                                quotedMessage: msg.replyToMessageID.flatMap { quoteMap[$0] },
                                downloadingAttachmentIDs: appState.downloadingAttachmentIDs,
                                attachmentErrors: appState.attachmentErrorByID,
                                onReply: {
                                    appState.replyTarget = msg
                                },
                                onReact: { emoji in
                                    Task { await appState.toggleReaction(emoji: emoji, on: msg) }
                                },
                                onDelete: {
                                    Task { await appState.deleteMessage(msg) }
                                },
                                onDownloadAttachment: { att in
                                    Task {
                                        if let path = await appState.downloadAttachment(message: msg, attachment: att),
                                           !AttachmentBubbleCard.isAudioFile(att)
                                        {
                                            openAttachmentPreview(AttachmentPreviewItem(
                                                id: att.id,
                                                attachment: att.updatingLocalPath(path),
                                                fileURL: URL(fileURLWithPath: path)
                                            ))
                                        }
                                    }
                                },
                                onPreviewAttachment: { att, url in
                                    openAttachmentPreview(AttachmentPreviewItem(
                                        id: att.id,
                                        attachment: att,
                                        fileURL: url
                                    ))
                                },
                                onSaveAttachment: { att, url in
                                    #if os(macOS)
                                    saveAttachmentToDisk(attachment: att, sourceURL: url)
                                    #endif
                                }
                            )
                            .id(msg.id)
                        }
                        Color.clear
                            .frame(height: 1)
                            .id("chat-bottom-anchor")
                    }
                    .padding(16)
                }
            }
            .defaultScrollAnchor(.bottom)
            .id(conversation.id)
            .onAppear {
                loadedStreamConversationID = nil
                if !appState.messages.isEmpty {
                    loadedStreamConversationID = conversation.id
                    scrollToBottom(proxy: proxy, animated: false)
                }
            }
            .onChange(of: conversation.id) { _, _ in
                loadedStreamConversationID = nil
            }
            .onChange(of: appState.messages.last?.id) { oldID, lastID in
                guard lastID != nil else { return }
                let isIncrementalUpdate = loadedStreamConversationID == conversation.id && oldID != nil
                loadedStreamConversationID = conversation.id
                scrollToBottom(proxy: proxy, animated: isIncrementalUpdate)
            }
            .onChange(of: appState.smartReplies.count) { _, _ in
                if loadedStreamConversationID == conversation.id && !appState.messages.isEmpty {
                    scrollToBottom(proxy: proxy, animated: false)
                }
            }
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        if animated {
            withAnimation(.easeOut(duration: 0.18)) {
                proxy.scrollTo("chat-bottom-anchor", anchor: .bottom)
            }
        } else {
            proxy.scrollTo("chat-bottom-anchor", anchor: .bottom)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(70))
            proxy.scrollTo("chat-bottom-anchor", anchor: .bottom)
        }
    }

    @ViewBuilder
    private var topHistoryLoader: some View {
        let canLoadOlder = descriptor?.webLoginURL != nil && account?.isDemo == false
        if canLoadOlder {
            if let endNote = appState.historyEndNoteByConversation[conversation.id] {
                Label(endNote, systemImage: "checkmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 6)
            } else {
                Group {
                    if appState.isLoadingOlderMessages {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Loading earlier messages...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Button {
                            appState.loadOlderMessagesForSelectedConversation(force: true)
                        } label: {
                            Label("Load earlier messages", systemImage: "arrow.up.circle")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.bottom, 6)
                .onAppear {
                    if !appState.isLoadingMessages && !appState.isLoadingOlderMessages {
                        appState.loadOlderMessagesForSelectedConversation()
                    }
                }
            }
        }
    }

    private var composerArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !appState.smartReplies.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.caption)
                            .foregroundStyle(.purple)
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
            }

            if let replyTarget = appState.replyTarget {
                HStack(spacing: 8) {
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: 3, height: 24)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Replying to \(replyTarget.senderName)")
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
                TextField("Email Subject (optional for new thread)", text: $draftSubject)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
            }

            if let pendingURL = pendingAttachmentURL {
                HStack(spacing: 6) {
                    Image(systemName: "doc.fill")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                    Text(pendingURL.lastPathComponent)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Spacer()
                    Button {
                        pendingAttachmentURL = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.12)))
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
                .help("Attach file")
                .fileImporter(
                    isPresented: $isFileImporterPresented,
                    allowedContentTypes: [.item],
                    allowsMultipleSelection: false
                ) { result in
                    if case .success(let urls) = result, let picked = urls.first {
                        pendingAttachmentURL = picked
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

                TextField("Write a message...", text: $draftText, axis: .vertical)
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
                    .onSubmit {
                        sendCurrentDraft()
                    }

                Button {
                    sendCurrentDraft()
                } label: {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(
                                    (draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && pendingAttachmentURL == nil)
                                    ? Color.accentColor.opacity(0.4)
                                    : Color.accentColor
                                )
                        )
                }
                .buttonStyle(.plain)
                .disabled(
                    draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && pendingAttachmentURL == nil
                )
            }
        }
        .padding(12)
        .background(.bar)
    }

    private func openAttachmentPreview(_ item: AttachmentPreviewItem) {
        #if os(macOS)
        AttachmentPreviewWindowController.shared.show(item: item)
        #else
        previewItem = item
        #endif
    }

    private func sendCurrentDraft() {
        let text = draftText
        let subj = draftSubject
        let attachmentURL = pendingAttachmentURL
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasText || attachmentURL != nil else { return }
        draftText = ""
        pendingAttachmentURL = nil
        Task {
            if let attachmentURL {
                await appState.sendAttachment(
                    fileURL: attachmentURL,
                    caption: text,
                    explicitReplyTo: appState.replyTarget,
                    explicitSubject: subj.isEmpty ? nil : subj
                )
            } else {
                await appState.sendMessage(
                    text: text,
                    explicitReplyTo: appState.replyTarget,
                    explicitSubject: subj.isEmpty ? nil : subj
                )
            }
            draftSubject = ""
        }
    }
}

private struct HeaderActionLabelStyleModifier: ViewModifier {
    let compact: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if compact {
            content.labelStyle(.iconOnly)
        } else {
            content.labelStyle(.titleAndIcon)
        }
    }
}
