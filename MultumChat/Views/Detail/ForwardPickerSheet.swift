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
    #if os(macOS)
    @State private var outsideClickMonitor: Any?
    #endif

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
            } else if matcher.matches(conv.title) {
                if isFav { favOtherMatches.append(conv) } else { otherMatches.append(conv) }
            }
        }
        return favPrefixMatches + favOtherMatches + prefixMatches + otherMatches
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

            if filteredConversations.isEmpty {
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
                    List(filteredConversations) { conv in
                        let isSelected = selectedRecipientIDs.contains(conv.id)
                        let desc = appState.registry.descriptor(for: conv.providerID)

                        Button {
                            if isSelected {
                                selectedRecipientIDs.remove(conv.id)
                            } else {
                                selectedRecipientIDs.insert(conv.id)
                            }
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

                                Text(conv.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                Spacer()
                            }
                            .contentShape(Rectangle())
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.plain)
                    .onChange(of: searchText) { _, _ in
                        if let firstID = filteredConversations.first?.id {
                            scrollProxy.scrollTo(firstID, anchor: .top)
                        }
                    }
                }
            }

            Divider()

            HStack {
                Text(selectedRecipientIDs.isEmpty ? "Select one or more recipients" : "\(selectedRecipientIDs.count) selected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    let chosen = appState.conversations.filter { selectedRecipientIDs.contains($0.id) }
                    onForward(chosen)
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
