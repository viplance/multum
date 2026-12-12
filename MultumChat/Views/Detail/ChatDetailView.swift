import SwiftUI
import MultumCore

struct ChatDetailView: View {
    @Environment(AppState.self) private var appState
    let conversation: Conversation

    @State private var draftText: String = ""
    @State private var draftSubject: String = ""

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
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            MessengerBadgeView(descriptor: descriptor, fallbackID: conversation.providerID, size: 32)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(conversation.title)
                        .font(.headline)
                    if let acc = account {
                        Text(acc.displayName)
                            .font(.caption2.weight(.medium))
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
                }
            }

            Spacer()

            if descriptor?.capabilities.contains(.audioCalls) == true {
                Button {
                    Task { await appState.startCall(mediaKind: .audio) }
                } label: {
                    Label("Audio", systemImage: "phone.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if descriptor?.capabilities.contains(.videoCalls) == true {
                Button {
                    Task { await appState.startCall(mediaKind: .video) }
                } label: {
                    Label("Video", systemImage: "video.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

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
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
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
                        ForEach(appState.messages) { msg in
                            MessageBubbleView(
                                message: msg,
                                brandHex: descriptor?.brandColorHex ?? "#3B82F6",
                                showSenderName: conversation.isGroup && !msg.isOutgoing,
                                onReply: {
                                    appState.replyTarget = msg
                                }
                            )
                            .id(msg.id)
                        }
                    }
                    .padding(16)
                }
            }
            .onChange(of: appState.messages.last?.id) { _, lastID in
                if let lastID {
                    withAnimation {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }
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
                        Text(replyTarget.body)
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

            HStack(spacing: 8) {
                TextField("Write a message...", text: $draftText, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        sendCurrentDraft()
                    }

                Button {
                    sendCurrentDraft()
                } label: {
                    Image(systemName: "paperplane.fill")
                        .padding(8)
                }
                .buttonStyle(.borderedProminent)
                .disabled(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
        .background(.bar)
    }

    private func sendCurrentDraft() {
        let text = draftText
        let subj = draftSubject
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        draftText = ""
        Task {
            await appState.sendMessage(
                text: text,
                explicitReplyTo: appState.replyTarget,
                explicitSubject: subj.isEmpty ? nil : subj
            )
            draftSubject = ""
        }
    }
}
