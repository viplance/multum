import SwiftUI
import MultumCore
import MultumProviders

struct ConversationInformationView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    let conversation: Conversation
    @State private var activeConversationID: UUID?
    @State private var information: ConversationInformation?
    @State private var error: String?
    @State private var loading = true
    @State private var attempt = 0

    private var joinedMembers: [Conversation] { appState.joinedConversations(for: conversation) }
    private var activeConversation: Conversation {
        joinedMembers.first(where: { $0.id == activeConversationID }) ?? conversation
    }
    private var details: ConversationInformation { information ?? appState.localConversationInformation(activeConversation) }

    var body: some View {
        NavigationStack {
            List {
                if joinedMembers.count > 1 {
                    Section {
                        HStack(spacing: 10) {
                            Spacer(minLength: 0)
                            ForEach(joinedMembers) { member in
                                let desc = appState.registry.descriptor(for: member.providerID)
                                let isSelected = member.id == activeConversation.id
                                Button {
                                    guard member.id != activeConversation.id else { return }
                                    activeConversationID = member.id
                                    information = nil
                                    error = nil
                                    loading = true
                                    attempt += 1
                                } label: {
                                    MessengerBadgeView(descriptor: desc, fallbackID: member.providerID, size: 28)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
                                        )
                                        .opacity(isSelected ? 1.0 : 0.6)
                                }
                                .buttonStyle(.plain)
                                .help(desc?.displayName ?? member.providerID.rawValue)
                                .accessibilityLabel(desc?.displayName ?? member.providerID.rawValue)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 4)
                    }
                }
                Section {
                    VStack(spacing: 12) {
                        if !activeConversation.isGroup, let peer = details.participants.first {
                            ContactInformationAvatar(contact: peer, conversation: activeConversation, size: 80)
                        } else {
                            ConversationAvatarView(avatarURL: details.avatarURL, title: details.title, isGroup: activeConversation.isGroup,
                                brandColorHex: appState.registry.descriptor(for: activeConversation.providerID)?.brandColorHex ?? "#3B82F6", size: 80)
                        }
                        Text(details.title).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
                        if let name = appState.registry.descriptor(for: activeConversation.providerID)?.displayName {
                            Text(name).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    if !activeConversation.isGroup, let peer = details.participants.first, !peer.isSelf {
                        Button { message(peer) } label: { Label(L("Message"), systemImage: "bubble.left") }
                    }
                }
                if !details.fields.isEmpty {
                    Section(L("Information")) { InformationFieldsView(fields: details.fields) }
                }
                if conversation.isGroup {
                    Section {
                        ForEach(details.participants) { participant in
                            NavigationLink(value: participant) {
                                HStack(spacing: 12) {
                                    ContactInformationAvatar(contact: participant, conversation: conversation, size: 36)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(participant.name)
                                        if let role = participant.fields.first(where: { $0.label == "Role" })?.value {
                                            Text(L(role)).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    if participant.isSelf { Text(L("You")).font(.caption).foregroundStyle(.secondary) }
                                }
                            }
                        }
                        if details.participants.isEmpty && !loading {
                            Text(L("No participant information available")).foregroundStyle(.secondary)
                        }
                    } header: {
                        HStack {
                            Text(L("Participants"))
                            if loading { ProgressView().controlSize(.small) }
                        }
                    }
                }
                if let warning = details.warning { Section { Text(L(warning)).foregroundStyle(.secondary) } }
                if let error {
                    Section {
                        Text(error).foregroundStyle(.secondary)
                        Button(L("Try again")) { attempt += 1 }
                    }
                } else if loading && !conversation.isGroup {
                    Section { ProgressView() }
                }
            }
            .navigationTitle(L(conversation.isGroup ? "Group info" : "Contact info"))
            .navigationDestination(for: ContactInformation.self) { contact in
                ContactInformationView(contact: contact, conversation: conversation, onMessage: message)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(L("Done")) { dismiss() } }
            }
            .task(id: attempt) {
                loading = true
                error = nil
                do {
                    let loaded = try await appState.loadConversationInformation(conversation)
                    guard !Task.isCancelled else { return }
                    information = loaded
                } catch {
                    guard !Task.isCancelled else { return }
                    self.error = error.localizedDescription
                }
                loading = false
            }
        }
        .accessibilityIdentifier("conversation-information")
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 500, minHeight: 480, idealHeight: 640)
        #endif
    }

    private func message(_ contact: ContactInformation) {
        dismiss()
        Task { await appState.selectConversation(with: contact, from: conversation) }
    }
}

private struct ContactInformationView: View {
    @Environment(AppState.self) private var appState
    let contact: ContactInformation
    let conversation: Conversation
    let onMessage: (ContactInformation) -> Void
    @State private var enriched: ContactInformation?
    @State private var error: String?
    @State private var loading = true
    @State private var attempt = 0

    private var details: ContactInformation { enriched ?? contact }

    var body: some View {
        List {
            Section {
                VStack(spacing: 12) {
                    ContactInformationAvatar(contact: details, conversation: conversation, size: 80)
                    Text(details.name).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
                }.frame(maxWidth: .infinity).padding(.vertical, 12)
                if !details.isSelf {
                    Button { onMessage(details) } label: { Label(L("Message"), systemImage: "bubble.left") }
                }
            }
            if !details.fields.isEmpty {
                Section(L("Information")) { InformationFieldsView(fields: details.fields) }
            }
            if loading { Section { ProgressView() } }
            if let error {
                Section {
                    Text(error).foregroundStyle(.secondary)
                    Button(L("Try again")) { attempt += 1 }
                }
            }
        }
        .navigationTitle(L("Contact info"))
        .task(id: attempt) {
            loading = true
            error = nil
            do {
                let loaded = try await appState.loadContactInformation(contact, in: conversation)
                guard !Task.isCancelled else { return }
                enriched = loaded
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            loading = false
        }
    }
}

private struct InformationFieldsView: View {
    let fields: [InformationField]
    var body: some View {
        ForEach(Array(Set(fields)).sorted { $0.label == $1.label ? $0.value < $1.value : $0.label < $1.label }) { field in
            LabeledContent {
                Text(field.value).textSelection(.enabled).multilineTextAlignment(.trailing)
            } label: { Text(L(field.label)) }
        }
    }
}

private struct ContactInformationAvatar: View {
    @Environment(AppState.self) private var appState
    let contact: ContactInformation
    let conversation: Conversation
    let size: CGFloat
    @State private var resolved: String?
    var body: some View {
        ConversationAvatarView(avatarURL: resolved, title: contact.name, isGroup: false,
            brandColorHex: appState.registry.descriptor(for: conversation.providerID)?.brandColorHex ?? "#3B82F6", size: size)
            .task(id: contact.id + (contact.avatarURL ?? "")) {
                let avatar = await appState.loadContactAvatar(contact, in: conversation)
                guard !Task.isCancelled else { return }
                resolved = avatar
            }
    }
}
