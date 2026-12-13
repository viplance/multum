import SwiftUI
import MultumCore

struct ChatSidebarView: View {
    @Environment(AppState.self) private var appState
    @State private var showingArchivedChats = false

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

            if showingArchivedChats {
                HStack(spacing: 8) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            showingArchivedChats = false
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                            Text("Chats")
                        }
                        .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.borderless)
                    .hoverTooltip("Back to all active chats")

                    Spacer()

                    Label("Archived (\(appState.archivedConversations.count))", systemImage: "archivebox.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.bar)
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

                if showingArchivedChats {
                    if appState.archivedConversations.isEmpty {
                        Text("No archived chats")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 12)
                    } else {
                        ForEach(appState.archivedConversations) { conv in
                            chatRow(for: conv)
                        }
                    }
                } else {
                    if !appState.archivedConversations.isEmpty {
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                showingArchivedChats = true
                            }
                        } label: {
                            ArchivedFolderRowView(
                                archivedCount: appState.archivedConversations.count,
                                unreadCount: appState.archivedUnreadCount,
                                previewTitles: appState.archivedConversations.prefix(3).map(\.title).joined(separator: ", ")
                            )
                        }
                        .buttonStyle(.plain)
                        .hoverTooltip("Open Archived chats (\(appState.archivedConversations.count))")
                    }

                    ForEach(appState.activeConversations) { conv in
                        chatRow(for: conv)
                    }
                }
            }
            .listStyle(.sidebar)
            .onChange(of: appState.archivedConversations.count) { _, newCount in
                if newCount == 0 && showingArchivedChats && appState.searchText.isEmpty && appState.selectedProviderFilter == nil && !appState.showOnlyUnread {
                    showingArchivedChats = false
                }
            }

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

    @ViewBuilder
    private func chatRow(for conv: Conversation) -> some View {
        ChatRowView(
            conversation: conv,
            descriptor: appState.registry.descriptor(for: conv.providerID),
            accountLabel: appState.hasMultipleAccounts(for: conv.providerID)
                ? appState.account(for: conv.accountID)?.displayName
                : nil
        )
        .tag(conv.id)
        .contextMenu {
            Button {
                Task { await appState.setConversationArchived(conv, archived: !conv.isArchived) }
            } label: {
                Label(
                    conv.isArchived ? "Unarchive" : "Move to Archive",
                    systemImage: conv.isArchived ? "tray.and.arrow.up" : "archivebox"
                )
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button {
                Task { await appState.setConversationArchived(conv, archived: !conv.isArchived) }
            } label: {
                Label(
                    conv.isArchived ? "Unarchive" : "Archive",
                    systemImage: conv.isArchived ? "tray.and.arrow.up" : "archivebox"
                )
            }
            .tint(conv.isArchived ? .blue : .indigo)
        }
    }
}

private struct ArchivedFolderRowView: View {
    let archivedCount: Int
    let unreadCount: Int
    let previewTitles: String

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Circle()
                .fill(Color.secondary.opacity(0.16))
                .frame(width: 40, height: 40)
                .overlay {
                    Image(systemName: "archivebox.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.secondary)
                }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("Archived")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if unreadCount > 0 {
                        Text("\(unreadCount)")
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.accentColor))
                    } else {
                        Text("\(archivedCount)")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }

                if !previewTitles.isEmpty {
                    Text(previewTitles)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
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
