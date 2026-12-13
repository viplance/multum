import SwiftUI
import MultumCore

struct ChatSidebarView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var state = appState

        VStack(spacing: 0) {
            // Provider filter strip
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    FilterChip(
                        title: "All",
                        isSelected: appState.selectedProviderFilter == nil && !appState.showOnlyUnread
                    ) {
                        appState.selectedProviderFilter = nil
                        appState.showOnlyUnread = false
                    }
                    .hoverTooltip("All chats")

                    FilterChip(
                        title: "Unread",
                        isSelected: appState.showOnlyUnread
                    ) {
                        appState.showOnlyUnread.toggle()
                    }
                    .hoverTooltip("Unread chats")

                    ForEach(appState.registeredDescriptors) { desc in
                        FilterChip(
                            title: desc.shortName,
                            colorHex: desc.brandColorHex,
                            isSelected: appState.selectedProviderFilter == desc.id
                        ) {
                            appState.selectedProviderFilter = (appState.selectedProviderFilter == desc.id) ? nil : desc.id
                        }
                        .hoverTooltip(desc.displayName)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }

            Divider()

            if let note = appState.lastSyncBanner {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.orange)
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                    Spacer()
                    Button {
                        appState.lastSyncBanner = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.08))
                Divider()
            }

            List(selection: Binding(
                get: { appState.selectedConversationID },
                set: { newID in
                    Task { await appState.selectConversation(newID) }
                }
            )) {
                ForEach(appState.visibleSyncingNotices) { notice in
                    SyncingAccountRowView(
                        notice: notice,
                        descriptor: appState.registry.descriptor(for: notice.providerID)
                    )
                    .listRowBackground(Color.accentColor.opacity(0.08))
                }

                ForEach(appState.filteredConversations) { conv in
                    ChatRowView(
                        conversation: conv,
                        descriptor: appState.registry.descriptor(for: conv.providerID),
                        accountLabel: appState.hasMultipleAccounts(for: conv.providerID)
                            ? appState.account(for: conv.accountID)?.displayName
                            : nil
                    )
                    .tag(conv.id)
                }
            }
            .listStyle(.sidebar)

            Divider()

            HStack(spacing: 10) {
                Image(systemName: "apple.intelligence")
                    .foregroundStyle(.purple)
                    .font(.caption)
                Text(appState.engineStatusText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button {
                    Task { await appState.syncNow() }
                } label: {
                    if appState.isSyncing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                    }
                }
                .buttonStyle(.borderless)
                .hoverTooltip("Sync all live accounts")

                Button {
                    appState.isSettingsPresented = true
                } label: {
                    Image(systemName: "gearshape.fill")
                }
                .buttonStyle(.borderless)
                .hoverTooltip("Accounts & Settings")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)
        }
        .navigationTitle("Multum Chat")
        .searchable(text: $state.searchText, prompt: "Search chats & emails (FTS5)")
    }
}

private struct FilterChip: View {
    let title: String
    var colorHex: String? = nil
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let colorHex {
                    Circle()
                        .fill(Color(hex: colorHex))
                        .frame(width: 7, height: 7)
                }
                Text(title)
                    .font(.caption.weight(.medium))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                Capsule(style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.12))
            )
            .overlay(
                Capsule(style: .continuous)
                    .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

private struct SyncingAccountRowView: View {
    let notice: SyncingAccountNotice
    let descriptor: ProviderDescriptor?

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                Circle()
                    .fill(Color(hex: descriptor?.brandColorHex ?? "#64748B").opacity(0.16))
                    .frame(width: 40, height: 40)
                    .overlay {
                        ProgressView()
                            .controlSize(.small)
                    }

                MessengerBadgeView(descriptor: descriptor, fallbackID: notice.providerID, size: 17)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(.background, lineWidth: 1.5)
                    )
                    .offset(x: 3, y: 3)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("Syncing \(notice.accountName)…")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                }
                Text(notice.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Syncing \(notice.accountName), \(notice.detail)")
    }
}
