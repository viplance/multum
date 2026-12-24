import SwiftUI
import MultumCore

struct ForwardPickerSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let payload: ForwardDragPayload
    let onForward: ([Conversation]) -> Void

    @State private var searchText = ""
    @State private var selectedProvider: ProviderID? = nil
    @State private var selectedRecipientIDs: Set<UUID> = []

    private var connectedDescriptors: [ProviderDescriptor] {
        let connectedIDs = Set(appState.accounts.map(\.providerID))
        return appState.registeredDescriptors.filter { connectedIDs.contains($0.id) }
    }

    private var filteredConversations: [Conversation] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let matcher = query.isEmpty ? nil : ChatSearchMatcher(query: query)
        return appState.conversations.filter { conv in
            if let selectedProvider, conv.providerID != selectedProvider {
                return false
            }
            if let matcher {
                if !matcher.matches(title: conv.title, preview: conv.lastMessagePreview) &&
                   !matcher.matches(conv.senderAddress ?? "") &&
                   !matcher.matches(conv.subtitle ?? "") {
                    return false
                }
            }
            return true
        }
    }

    private var summarySubtitle: String {
        let msgCount = payload.messageIDs.count
        let msgSet = Set(payload.messageIDs)
        let fileCount = payload.attachments.filter { !msgSet.contains($0.messageID) }.count
        var parts: [String] = []
        if msgCount > 0 {
            parts.append(msgCount == 1 ? "1 message" : "\(msgCount) messages")
        }
        if fileCount > 0 {
            parts.append(fileCount == 1 ? "1 file" : "\(fileCount) files")
        }
        return parts.isEmpty ? "Selected items" : parts.joined(separator: ", ")
    }

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            PopupHeaderView(title: L("Forward to")) { dismiss() }
            Divider()
            #endif
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Forward to")
                        .font(.headline)
                    Text(summarySubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Search chats & emails", text: $searchText)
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

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        providerChip(title: "All", colorHex: nil, isSelected: selectedProvider == nil) {
                            selectedProvider = nil
                        }
                        ForEach(connectedDescriptors) { desc in
                            providerChip(
                                title: desc.shortName,
                                colorHex: desc.brandColorHex,
                                isSelected: selectedProvider == desc.id
                            ) {
                                selectedProvider = (selectedProvider == desc.id) ? nil : desc.id
                            }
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
                List(filteredConversations) { conv in
                    let isSelected = selectedRecipientIDs.contains(conv.id)
                    let desc = appState.registry.descriptor(for: conv.providerID)
                    let accountName = appState.hasMultipleAccounts(for: conv.providerID)
                        ? appState.account(for: conv.accountID)?.displayName
                        : nil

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

                            VStack(alignment: .leading, spacing: 2) {
                                Text(conv.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(
                                    [desc?.displayName ?? conv.providerID.rawValue, accountName]
                                        .compactMap { $0 }
                                        .joined(separator: " · ")
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            }

                            Spacer()
                        }
                        .contentShape(Rectangle())
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.plain)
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
        #endif
    }

    private func providerChip(title: String, colorHex: String?, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule(style: .continuous)
                        .fill(isSelected ? (colorHex.map { Color(hex: $0) } ?? Color.accentColor) : Color.secondary.opacity(0.14))
                )
                .foregroundStyle(isSelected ? .white : .primary)
        }
        .buttonStyle(.plain)
    }
}
