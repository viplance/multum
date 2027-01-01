import SwiftUI
import UniformTypeIdentifiers
import MultumCore
import MultumProviders
#if os(macOS)
import AppKit
#endif

extension ChatDetailView {
    var composerArea: some View {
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
                .help(L("Attach files or images"))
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
                .help(L("Insert emoji"))
                .popover(isPresented: $isEmojiPickerPresented, arrowEdge: .top) {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(32), spacing: 6), count: 6), spacing: 6) {
                        ForEach(Self.composerEmojis, id: \.self) { emoji in
                            Button {
                                insertEmojiIntoComposer(emoji)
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
                } else if conversation.providerID == .teams || appState.joinedConversations(for: conversation).contains(where: { $0.providerID == .teams }) {
                    Button {
                        isTeamsStickerPickerPresented.toggle()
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
                    .popover(isPresented: $isTeamsStickerPickerPresented, arrowEdge: .top) {
                        teamsStickerPickerPopover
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
    var composerField: some View {
        #if os(macOS)
        ComposerTextView(
            text: $draftText,
            placeholder: L("Write a message"),
            focusTick: composerFocusTick,
            selection: $composerSelection,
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
    var pendingAttachmentsStrip: some View {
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

    @ViewBuilder
    private var teamsStickerPickerPopover: some View {
        let target = appState.joinedConversations(for: conversation).first(where: { $0.providerID == .teams }) ?? conversation
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(44), spacing: 6), count: 5), spacing: 6) {
                ForEach(TeamsChatServiceClient.builtInStickers) { sticker in
                    Button {
                        isTeamsStickerPickerPresented = false
                        guard let acc = appState.account(for: target.accountID) else { return }
                        Task {
                            let creds = KeychainStore.shared.load(for: acc.id)
                            if let sent = try? await TeamsChatServiceClient.sendSticker(
                                account: acc,
                                conversation: target,
                                sticker: sticker,
                                credentials: creds
                            ) {
                                try? await appState.store?.upsertMessages([sent])
                                await appState.refreshSelectedMessages(conversationID: target.id)
                                await appState.reloadAll()
                            }
                        }
                    } label: {
                        Group {
                            if let urlString = sticker.imageURL, let url = URL(string: urlString) {
                                AsyncImage(url: url) { phase in
                                    if let image = phase.image {
                                        image
                                            .resizable()
                                            .interpolation(.high)
                                            .scaledToFit()
                                            .padding(4)
                                    } else {
                                        Text(sticker.emoji)
                                            .font(.system(size: 24))
                                    }
                                }
                            } else {
                                Text(sticker.emoji)
                                    .font(.system(size: 24))
                            }
                        }
                        .frame(width: 44, height: 44)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.secondary.opacity(0.10)))
                    }
                    .buttonStyle(.plain)
                    .help(sticker.label)
                }
            }
        }
        .padding(12)
        .frame(width: 268, height: 244)
    }

    func insertEmojiIntoComposer(_ emoji: String) {
        #if os(macOS)
        let current = draftText as NSString
        let loc = min(max(0, composerSelection.location), current.length)
        let len = min(max(0, composerSelection.length), current.length - loc)
        let range = NSRange(location: loc, length: len)
        let updated = current.replacingCharacters(in: range, with: emoji)
        let newLoc = loc + (emoji as NSString).length
        composerSelection = NSRange(location: newLoc, length: 0)
        draftText = updated
        #else
        draftText += emoji
        #endif
    }
}
