import SwiftUI
import MultumCore

struct JoinContactsSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let primaryConversation: Conversation

    @State private var searchText = ""
    @State private var selectedProvider: ProviderID? = nil
    @State private var selectedIDs: Set<UUID> = []

    private var connectedDescriptors: [ProviderDescriptor] {
        let connectedIDs = Set(appState.accounts.map(\.providerID))
        return appState.registeredDescriptors.filter { connectedIDs.contains($0.id) }
    }

    private var candidateConversations: [Conversation] {
        let activeAccountIDs = Set(appState.accounts.filter(\.isActive).map(\.id))
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let matcher = query.isEmpty ? nil : ChatSearchMatcher(query: query)
        return appState.conversations.filter { conv in
            guard activeAccountIDs.contains(conv.accountID) else { return false }
            guard conv.id != primaryConversation.id else { return false }
            if let selectedProvider, conv.providerID != selectedProvider { return false }
            if let matcher {
                if !matcher.matches(title: conv.title, preview: conv.lastMessagePreview)
                    && !matcher.matches(conv.senderAddress ?? "")
                    && !matcher.matches(conv.subtitle ?? "") {
                    return false
                }
            }
            return true
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            PopupHeaderView(title: L("Join Contacts")) { dismiss() }
            Divider()
            #endif
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Join Contacts"))
                        .font(.headline)
                    Text(primaryConversation.title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button(L("Cancel")) {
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
                    TextField(L("Search chats & emails"), text: $searchText)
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

                HStack(spacing: 6) {
                    FilterChip(
                        title: L("All"),
                        isSelected: selectedProvider == nil
                    ) {
                        selectedProvider = nil
                    }
                    .hoverTooltip(L("All chats"))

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
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            if candidateConversations.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "person.2")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text(L("No matching chats"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { scrollProxy in
                    List(candidateConversations) { conv in
                        let isSelected = selectedIDs.contains(conv.id)
                        let desc = appState.registry.descriptor(for: conv.providerID)
                        Button {
                            if isSelected {
                                selectedIDs.remove(conv.id)
                            } else {
                                selectedIDs.insert(conv.id)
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
                                    Text(desc?.displayName ?? conv.providerID.rawValue)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .onChange(of: searchText) { _, _ in
                        if let firstID = candidateConversations.first?.id {
                            scrollProxy.scrollTo(firstID, anchor: .top)
                        }
                    }
                }
            }

            Divider()

            HStack {
                if appState.isJoinedConversation(primaryConversation) {
                    Button(L("Separate All"), role: .destructive) {
                        dismiss()
                        Task {
                            await appState.separateJoinedGroup(containing: primaryConversation)
                        }
                    }
                }
                Spacer()
                Button(selectedIDs.isEmpty ? L("Join") : L("Join (\(selectedIDs.count))")) {
                    let chosen = appState.conversations.filter { selectedIDs.contains($0.id) }
                    guard !chosen.isEmpty else {
                        dismiss()
                        return
                    }
                    dismiss()
                    Task {
                        await appState.joinConversations(primaryConversation, with: chosen)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedIDs.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 380, minHeight: 460)
    }
}
