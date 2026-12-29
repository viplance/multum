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
    @State private var participantSearch = ""
    @State private var participantVisibleLimit = 20
    @State private var isHoveringHeaderAvatar = false
    @State private var autoForwardRules: [AutoForwardRule] = []
    @State private var autoTranslateEnabled = false
    @State private var autoTranslateTarget = MessageTranslationHelper.defaultTargetLanguageCode

    private var filteredParticipants: [ContactInformation] {
        let query = participantSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return details.participants }
        return details.participants.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    private var joinedMembers: [Conversation] { appState.joinedConversations(for: conversation) }
    private var activeConversation: Conversation {
        if let activeConversationID,
           let matched = joinedMembers.first(where: { $0.id == activeConversationID }) {
            return matched
        }
        if let selectedProvider = appState.selectedJoinedProvider(for: conversation),
           let selectedMember = joinedMembers.first(where: { $0.providerID == selectedProvider }) {
            return selectedMember
        }
        let activeAccountIDs = Set(appState.accounts.filter(\.isActive).map(\.id))
        return joinedMembers.first(where: { activeAccountIDs.contains($0.accountID) })
            ?? joinedMembers.first
            ?? conversation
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
                                        .saturation(isSelected ? 1.0 : 0.0)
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
                        Group {
                            if !activeConversation.isGroup, let peer = details.participants.first {
                                ContactInformationAvatar(
                                    contact: peer,
                                    conversation: activeConversation,
                                    size: 80,
                                    fallbackAvatarURL: details.avatarURL ?? activeConversation.avatarURL
                                )
                            } else {
                                ConversationAvatarView(
                                    avatarURL: details.avatarURL ?? activeConversation.avatarURL,
                                    title: details.title,
                                    isGroup: activeConversation.isGroup,
                                    brandColorHex: appState.registry.descriptor(for: activeConversation.providerID)?.brandColorHex ?? "#3B82F6",
                                    size: 80
                                )
                            }
                        }
                        .onTapGesture { isHoveringHeaderAvatar.toggle() }
                        .popover(isPresented: $isHoveringHeaderAvatar, arrowEdge: .bottom) {
                            Group {
                                if !activeConversation.isGroup, let peer = details.participants.first {
                                    ContactInformationAvatar(
                                        contact: peer,
                                        conversation: activeConversation,
                                        size: 160,
                                        fallbackAvatarURL: details.avatarURL ?? activeConversation.avatarURL
                                    )
                                } else {
                                    ConversationAvatarView(
                                        avatarURL: details.avatarURL ?? activeConversation.avatarURL,
                                        title: details.title,
                                        isGroup: activeConversation.isGroup,
                                        brandColorHex: appState.registry.descriptor(for: activeConversation.providerID)?.brandColorHex ?? "#3B82F6",
                                        size: 160
                                    )
                                }
                            }
                            .padding(8)
                            .allowsHitTesting(false)
                        }
                        Text(details.title).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity).padding(.top, 4)
                    .listRowSeparator(.hidden)
                    if !details.fields.isEmpty {
                        InformationFieldsView(fields: details.fields)
                            .listRowSeparator(.hidden)
                    }
                }
                if conversation.isGroup {
                    Section {
                        if details.participants.count > 10 {
                            TextField(L("Search participants"), text: $participantSearch)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: participantSearch) { _, _ in
                                    participantVisibleLimit = 20
                                }
                                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 4, trailing: 0))
                                .listRowSeparator(.hidden)
                        }
                        if loading && details.participants.isEmpty {
                            HStack {
                                Spacer()
                                DebouncedMultumSpinner(isActive: loading, height: 12)
                                Spacer()
                            }
                            .listRowSeparator(.hidden)
                        }
                        let allFiltered = filteredParticipants
                        let visibleParticipants = details.participants.count > 10
                            ? Array(allFiltered.prefix(participantVisibleLimit))
                            : allFiltered
                        ForEach(visibleParticipants) { participant in
                            let row = HStack(spacing: 12) {
                                ContactInformationAvatar(contact: participant, conversation: conversation, size: 36)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(participant.name)
                                    if let role = participant.fields.first(where: { $0.label == "Role" })?.value {
                                        Text(L(role)).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 0)
                                if participant.isSelf { Text(L("You")).font(.caption).foregroundStyle(.secondary) }
                            }
                            Group {
                                if participant.isSelf {
                                    row
                                } else {
                                    Button {
                                        message(participant)
                                    } label: {
                                        row
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .onAppear {
                                if details.participants.count > 10,
                                   participant.id == visibleParticipants.last?.id,
                                   participantVisibleLimit < allFiltered.count {
                                    participantVisibleLimit += 20
                                }
                            }
                        }
                        if details.participants.count > 10 && participantVisibleLimit < allFiltered.count {
                            HStack {
                                Spacer()
                                MultumSpinnerView(height: 12)
                                Spacer()
                            }
                        }
                        if allFiltered.isEmpty && !loading {
                            Text(L("No participant information available")).foregroundStyle(.secondary)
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
                    Section { MultumSpinnerView(height: 18, showsTrack: true) }
                }
                Section(L("Translation")) {
                    Toggle(L("Auto-translate messages"), isOn: $autoTranslateEnabled)
                        .onChange(of: autoTranslateEnabled) { _, enabled in
                            let target = enabled ? autoTranslateTarget : nil
                            Task {
                                await appState.setAutoTranslateLanguage(target, for: activeConversation)
                            }
                        }
                    if autoTranslateEnabled {
                        Picker(L("Target language"), selection: $autoTranslateTarget) {
                            ForEach(MessageTranslationHelper.supportedLanguages) { option in
                                Text(option.localizedName).tag(option.code)
                            }
                        }
                        .onChange(of: autoTranslateTarget) { _, newLang in
                            Task {
                                await appState.setAutoTranslateLanguage(newLang, for: activeConversation)
                            }
                        }
                    }
                }
                if !autoForwardRules.isEmpty {
                    Section(L("Forward to")) {
                        ForEach(autoForwardRules) { rule in
                            let targetConv = appState.targetConversation(for: rule)
                            let desc = appState.registry.descriptor(for: rule.toProvider)
                            HStack(spacing: 10) {
                                MessengerBadgeView(descriptor: desc, fallbackID: rule.toProvider, size: 22)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(targetConv?.title ?? rule.toID)
                                        .font(.subheadline)
                                        .lineLimit(1)
                                    Text(desc?.displayName ?? rule.toProvider.rawValue)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                                Button {
                                    Task {
                                        await appState.deleteAutoForwardRule(rule)
                                        autoForwardRules.removeAll { $0.id == rule.id }
                                    }
                                } label: {
                                    Image(systemName: "trash")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help(L("Remove auto-forward rule"))
                            }
                        }
                    }
                }
            }
            #if os(macOS)
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    PopupHeaderView(title: L(conversation.isGroup ? "Group info" : "Contact info")) {
                        dismiss()
                    }
                    Divider()
                }
            }
            #else
            .navigationTitle(L(conversation.isGroup ? "Group info" : "Contact info"))
            #endif
            .navigationDestination(for: ContactInformation.self) { contact in
                ContactInformationView(contact: contact, conversation: activeConversation, onMessage: message)
            }
            .task(id: attempt) {
                loading = true
                error = nil
                autoForwardRules = await appState.autoForwardRules(for: activeConversation)
                if let lang = activeConversation.autoTranslateLanguage, !lang.isEmpty {
                    autoTranslateEnabled = true
                    autoTranslateTarget = lang
                } else {
                    autoTranslateEnabled = false
                    autoTranslateTarget = MessageTranslationHelper.defaultTargetLanguageCode
                }
                do {
                    let loaded = try await appState.loadConversationInformation(activeConversation)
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
        .frame(minWidth: 374, idealWidth: 425, minHeight: activeConversation.isGroup ? 500 : 380, idealHeight: activeConversation.isGroup ? 600 : 440, maxHeight: 720)
        #endif
    }

    private func message(_ contact: ContactInformation) {
        dismiss()
        Task { await appState.selectConversation(with: contact, from: activeConversation) }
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
            if loading { Section { DebouncedMultumSpinner(isActive: loading, height: 18, showsTrack: true) } }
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
        ForEach(Array(Set(fields.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })).sorted { $0.label == $1.label ? $0.value < $1.value : $0.label < $1.label }) { field in
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(L(field.label))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                Text(field.value)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }
}

private struct ContactInformationAvatar: View {
    @Environment(AppState.self) private var appState
    let contact: ContactInformation
    let conversation: Conversation
    let size: CGFloat
    var fallbackAvatarURL: String? = nil
    @State private var resolved: String?
    var body: some View {
        ConversationAvatarView(avatarURL: resolved ?? contact.avatarURL ?? fallbackAvatarURL, title: contact.name, isGroup: false,
            brandColorHex: appState.registry.descriptor(for: conversation.providerID)?.brandColorHex ?? "#3B82F6", size: size)
            .task(id: contact.id + (contact.avatarURL ?? "")) {
                let avatar = await appState.loadContactAvatar(contact, in: conversation)
                guard !Task.isCancelled, let avatar, !avatar.isEmpty else { return }
                resolved = avatar
            }
    }
}
