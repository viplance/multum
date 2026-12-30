import SwiftUI
import MultumCore
#if os(macOS)
import AppKit
#endif

struct ForwardPickerSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let payload: ForwardDragPayload
    let onForward: ([Conversation]) -> Void

    @State private var searchText = ""
    @State private var selectedProvider: ProviderID? = nil
    @State private var selectedRecipientIDs: Set<UUID> = []
    @State private var customEmailConversations: [UUID: Conversation] = [:]
    @State private var autoForwardAllIncoming = false
    @State private var existingAutoForwardTargetKeys: Set<String> = []
    #if os(macOS)
    @State private var outsideClickMonitor: Any?
    #endif

    private var sourceConversation: Conversation? {
        if let firstMsg = forwardedMessages.first {
            return appState.conversations.first(where: { $0.id == firstMsg.conversationID })
        }
        return appState.selectedConversation
    }

    private func recipientTargetKey(_ conv: Conversation) -> String {
        AutoForwardRule.targetKey(toProvider: conv.providerID, toID: conv.remoteID)
    }

    private func selectedRecipients() -> [Conversation] {
        var byID: [UUID: Conversation] = Dictionary(uniqueKeysWithValues: appState.conversations.map { ($0.id, $0) })
        for (id, conv) in customEmailConversations {
            byID[id] = conv
        }
        return selectedRecipientIDs.compactMap { byID[$0] }
    }

    private func syncAutoForwardCheckbox() {
        let chosen = selectedRecipients()
        guard !chosen.isEmpty else {
            autoForwardAllIncoming = false
            return
        }
        autoForwardAllIncoming = chosen.allSatisfy { existingAutoForwardTargetKeys.contains(recipientTargetKey($0)) }
    }

    private var activeEmailAccounts: [Account] {
        appState.accounts.filter { $0.isActive && $0.providerID == .email }
    }

    private var normalizedTypedEmail: String? {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty,
              !trimmed.contains(where: { $0.isWhitespace }),
              let atIndex = trimmed.firstIndex(of: "@"),
              atIndex == trimmed.lastIndex(of: "@"),
              atIndex != trimmed.startIndex else {
            return nil
        }
        let domain = trimmed[trimmed.index(after: atIndex)...]
        guard domain.contains("."), !domain.hasPrefix("."), !domain.hasSuffix(".") else {
            return nil
        }
        return trimmed
    }

    private var emailRecipientCandidates: [Conversation] {
        guard let email = normalizedTypedEmail,
              selectedProvider == nil || selectedProvider == .email else {
            return []
        }
        let remoteID = "sender:\(email)"
        var candidates: [Conversation] = []
        for account in activeEmailAccounts {
            let existsInConversations = appState.conversations.contains { conv in
                conv.accountID == account.id &&
                (conv.remoteID.lowercased() == remoteID || conv.senderAddress?.lowercased() == email)
            }
            if existsInConversations { continue }
            if let cached = customEmailConversations.values.first(where: {
                $0.accountID == account.id && $0.remoteID.lowercased() == remoteID
            }) {
                candidates.append(cached)
            } else {
                candidates.append(Conversation(
                    accountID: account.id,
                    providerID: .email,
                    remoteID: remoteID,
                    title: email,
                    senderAddress: email,
                    isGroup: false
                ))
            }
        }
        return candidates
    }

    private var connectedDescriptors: [ProviderDescriptor] {
        let connectedIDs = Set(appState.accounts.filter(\.isActive).map(\.providerID))
        return appState.registeredDescriptors.filter { connectedIDs.contains($0.id) }
    }

    private var filteredConversations: [Conversation] {
        let activeAccountIDs = Set(appState.accounts.filter(\.isActive).map(\.id))
        let archivedParentRemoteIDs = Set(appState.conversations.filter(\.isArchived).map(\.remoteID))
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = appState.conversations.filter { conv in
            guard activeAccountIDs.contains(conv.accountID), !conv.isArchived else { return false }
            if let parentID = conv.parentRemoteID, archivedParentRemoteIDs.contains(parentID) { return false }
            if let selectedProvider, conv.providerID != selectedProvider {
                return false
            }
            return true
        }
        guard !query.isEmpty else {
            let favorites = base.filter { appState.isFavoriteConversation($0) }
            let others = base.filter { !appState.isFavoriteConversation($0) }
            return favorites + others
        }

        let lowerQuery = query.lowercased()
        let matcher = ChatSearchMatcher(query: query)
        var favPrefixMatches: [Conversation] = []
        var favOtherMatches: [Conversation] = []
        var prefixMatches: [Conversation] = []
        var otherMatches: [Conversation] = []
        for conv in base {
            let isFav = appState.isFavoriteConversation(conv)
            let hasWordPrefixMatch = conv.title
                .lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .contains(where: { $0.hasPrefix(lowerQuery) })
            if hasWordPrefixMatch {
                if isFav { favPrefixMatches.append(conv) } else { prefixMatches.append(conv) }
            } else if matcher.matches(conv.title) || (conv.senderAddress?.lowercased().contains(lowerQuery) == true) {
                if isFav { favOtherMatches.append(conv) } else { otherMatches.append(conv) }
            }
        }
        return favPrefixMatches + favOtherMatches + prefixMatches + otherMatches
    }

    private var displayedConversations: [Conversation] {
        emailRecipientCandidates + filteredConversations
    }

    private var forwardedMessages: [Message] {
        let ids = Set(payload.messageIDs)
        return appState.messages.filter { ids.contains($0.id) }
    }

    private var forwardedAttachments: [MessageAttachment] {
        let msgSet = Set(payload.messageIDs)
        let standaloneRefs = payload.attachments.filter { !msgSet.contains($0.messageID) }
        var result: [MessageAttachment] = []
        let messagesByID = Dictionary(uniqueKeysWithValues: appState.messages.map { ($0.id, $0) })
        for msg in forwardedMessages {
            result.append(contentsOf: msg.attachments)
        }
        for ref in standaloneRefs {
            if let att = messagesByID[ref.messageID]?.attachments.first(where: { $0.id == ref.attachmentID }) {
                result.append(att)
            }
        }
        return result
    }

    private var previewText: String {
        for msg in forwardedMessages {
            let trimmed = msg.body.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        if let firstAtt = forwardedAttachments.first {
            return firstAtt.filename.isEmpty ? firstAtt.mimeType : firstAtt.filename
        }
        return ""
    }

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            PopupHeaderView(title: L("Forward to")) { dismiss() }
            Divider()
            #endif

            forwardPreviewBar

            Divider()

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(L("Search chats"), text: $searchText)
                        .textFieldStyle(.plain)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.secondary.opacity(0.12)))
                .frame(minWidth: 140)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(connectedDescriptors) { desc in
                            let isSelected = selectedProvider == desc.id
                            Button {
                                selectedProvider = isSelected ? nil : desc.id
                            } label: {
                                MessengerBadgeView(
                                    descriptor: desc,
                                    fallbackID: desc.id,
                                    size: 24,
                                    isDimmed: appState.isProviderDisconnected(desc.id)
                                )
                                .saturation(selectedProvider == nil || isSelected ? 1.0 : 0.0)
                                .opacity(selectedProvider == nil || isSelected ? 1.0 : 0.65)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(desc.displayName)
                            .hoverTooltip(desc.displayName)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            if displayedConversations.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("No matching chats")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { scrollProxy in
                    List(displayedConversations) { conv in
                        let isSelected = selectedRecipientIDs.contains(conv.id)
                        let desc = appState.registry.descriptor(for: conv.providerID)

                        Button {
                            if isSelected {
                                selectedRecipientIDs.remove(conv.id)
                            } else {
                                if !appState.conversations.contains(where: { $0.id == conv.id }) {
                                    customEmailConversations[conv.id] = conv
                                }
                                selectedRecipientIDs.insert(conv.id)
                            }
                            syncAutoForwardCheckbox()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)

                                ZStack(alignment: .bottomTrailing) {
                                    ConversationAvatarView(
                                        avatarURL: conv.avatarURL,
                                        title: conv.title,
                                        isGroup: conv.isGroup,
                                        brandColorHex: desc?.brandColorHex ?? "#64748B",
                                        size: 34
                                    )
                                    MessengerBadgeView(descriptor: desc, fallbackID: conv.providerID, size: 14)
                                        .offset(x: 2, y: 2)
                                }

                                VStack(alignment: .leading, spacing: 1) {
                                    Text(conv.title)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if let address = conv.senderAddress,
                                       !address.isEmpty,
                                       address.lowercased() != conv.title.lowercased() {
                                        Text(address)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }

                                Spacer()
                            }
                            .contentShape(Rectangle())
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.plain)
                    .onChange(of: searchText) { _, _ in
                        if let firstID = displayedConversations.first?.id {
                            scrollProxy.scrollTo(firstID, anchor: .top)
                        }
                    }
                }
            }

            Divider()

            HStack(spacing: 12) {
                Text(selectedRecipientIDs.isEmpty ? "Select one or more recipients" : "\(selectedRecipientIDs.count) selected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if sourceConversation != nil {
                    Toggle(
                        L("all incoming messages"),
                        isOn: Binding(
                            get: { autoForwardAllIncoming },
                            set: { newValue in
                                autoForwardAllIncoming = newValue
                                guard let source = sourceConversation else { return }
                                let rawChosen = selectedRecipients()
                                guard !rawChosen.isEmpty else { return }
                                Task {
                                    var resolved: [Conversation] = []
                                    for c in rawChosen {
                                        resolved.append(await appState.ensureForwardRecipientConversation(c))
                                    }
                                    if newValue {
                                        await appState.addAutoForwardRules(from: source, to: resolved)
                                        for c in resolved {
                                            existingAutoForwardTargetKeys.insert(recipientTargetKey(c))
                                        }
                                    } else {
                                        await appState.removeAutoForwardRules(from: source, to: resolved)
                                        for c in resolved {
                                            existingAutoForwardTargetKeys.remove(recipientTargetKey(c))
                                        }
                                    }
                                }
                            }
                        )
                    )
                    #if os(macOS)
                    .toggleStyle(.checkbox)
                    #endif
                    .font(.caption)
                    .disabled(selectedRecipientIDs.isEmpty)
                    .fixedSize()
                }
                Button {
                    let rawChosen = selectedRecipients()
                    let shouldAutoForward = autoForwardAllIncoming
                    let source = sourceConversation
                    let forwardAction = onForward
                    Task {
                        var resolved: [Conversation] = []
                        for c in rawChosen {
                            resolved.append(await appState.ensureForwardRecipientConversation(c))
                        }
                        if let source {
                            if shouldAutoForward {
                                await appState.addAutoForwardRules(from: source, to: resolved)
                            } else {
                                await appState.removeAutoForwardRules(from: source, to: resolved)
                            }
                        }
                        forwardAction(resolved)
                    }
                    dismiss()
                } label: {
                    Label(
                        selectedRecipientIDs.isEmpty ? "Forward" : "Forward (\(selectedRecipientIDs.count))",
                        systemImage: "arrowshape.turn.up.right.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedRecipientIDs.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)
        }
        .task {
            if let source = sourceConversation {
                let rules = await appState.autoForwardRules(for: source)
                existingAutoForwardTargetKeys = Set(rules.map(\.targetKey))
                syncAutoForwardCheckbox()
            }
        }
        #if os(macOS)
        .frame(width: 440, height: 520)
        .onAppear {
            if outsideClickMonitor == nil {
                outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
                    if let window = event.window, window.attachedSheet != nil {
                        dismiss()
                    }
                    return event
                }
            }
        }
        .onDisappear {
            if let monitor = outsideClickMonitor {
                NSEvent.removeMonitor(monitor)
                outsideClickMonitor = nil
            }
        }
        #endif
    }

    private var forwardPreviewBar: some View {
        HStack(spacing: 10) {
            if !forwardedAttachments.isEmpty {
                HStack(spacing: 4) {
                    ForEach(Array(forwardedAttachments.prefix(3))) { att in
                        attachmentPreviewThumbnail(att)
                    }
                }
            }
            if !previewText.isEmpty {
                Text(previewText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func attachmentPreviewThumbnail(_ att: MessageAttachment) -> some View {
        let isImage = att.mimeType.hasPrefix("image/")
        let thumbPath = att.thumbnailPath ?? (isImage ? att.localPath : nil)
        #if os(macOS)
        if let path = thumbPath, let image = NSImage(contentsOfFile: path) {
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else {
            attachmentIconPlaceholder(for: att.mimeType)
        }
        #else
        if let path = thumbPath, let image = UIImage(contentsOfFile: path) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else {
            attachmentIconPlaceholder(for: att.mimeType)
        }
        #endif
    }

    private func attachmentIconPlaceholder(for mimeType: String) -> some View {
        let symbol: String = {
            if mimeType.hasPrefix("image/") { return "photo" }
            if mimeType.hasPrefix("video/") { return "film" }
            if mimeType.hasPrefix("audio/") { return "waveform" }
            return "doc"
        }()
        return Image(systemName: symbol)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(width: 32, height: 32)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.secondary.opacity(0.14)))
    }
}
