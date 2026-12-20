import SwiftUI
import WebKit
import MultumCore

struct AddAccountSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    var editingAccount: Account? = nil

    private struct NativeAuthTarget: Identifiable {
        let id: UUID
        let descriptor: ProviderDescriptor
    }

    @State private var draftAccountID = UUID()
    @State private var didLoadEditingAccount = false
    @State private var authenticatedNativeAccountID: UUID?
    @State private var selectedProviderID: ProviderID = .whatsapp
    @State private var displayName: String = ""
    @State private var identifier: String = ""
    @State private var notificationsEnabled: Bool = true
    @State private var fieldValues: [String: String] = [:]
    @State private var initialSecrets: [String: String] = [:]
    @State private var didCaptureWebSession = false
    @State private var capturedCookies: [String: String] = [:]
    @State private var capturedWebView: WKWebView?
    @State private var showWebLogin = false
    @State private var didFreshWebSignIn = false
    @State private var nativeAuthTarget: NativeAuthTarget?
    @State private var isNativeAuthenticated = false
    @State private var isSaving = false

    private var descriptors: [ProviderDescriptor] {
        appState.registeredDescriptors
    }

    private var currentDescriptor: ProviderDescriptor? {
        appState.registry.descriptor(for: selectedProviderID) ?? descriptors.first
    }

    private var connectionFields: [AuthFieldDescriptor] {
        (currentDescriptor?.authFields ?? []).filter { !$0.isPrimaryIdentifier }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(L("Messenger Platform")) {
                    Picker(L("Service"), selection: $selectedProviderID) {
                        ForEach(descriptors) { desc in
                            HStack {
                                if let assetName = desc.assetIconName {
                                    Image(assetName)
                                        .renderingMode(.template)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: 16, height: 16)
                                } else {
                                    Image(systemName: desc.sfSymbolName)
                                }
                                Text(desc.displayName)
                            }
                            .tag(desc.id)
                        }
                    }
                    .disabled(editingAccount != nil)
                    .accessibilityIdentifier("accountProviderPicker")

                    if let note = currentDescriptor?.unofficialProtocolNote {
                        Label(note, systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let desc = currentDescriptor, desc.authStrategy == .qrOrPhone {
                    Section {
                        Button {
                            nativeAuthTarget = NativeAuthTarget(id: draftAccountID, descriptor: desc)
                        } label: {
                            Label("Sign In with \(desc.displayName)", systemImage: "qrcode.viewfinder")
                        }
                        if isNativeAuthenticated && !(editingAccount.map { appState.isAccountDisconnected($0.id) } ?? false) {
                            Label("Connected natively to \(desc.displayName)", systemImage: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                                .font(.caption)
                        } else if editingAccount != nil && isNativeAuthenticated {
                            Label("Disconnected from \(desc.displayName) — Sign In again", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .font(.caption)
                        } else {
                            Text("Connect directly via native \(desc.displayName) protocol (scan QR code, no browser needed).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if let desc = currentDescriptor, let loginURL = desc.webLoginURL {
                    Section {
                        Button {
                            showWebLogin = true
                        } label: {
                            Label("Sign In with \(desc.displayName)", systemImage: "qrcode.viewfinder")
                        }
                        .accessibilityIdentifier("accountWebSignIn.\(desc.id.rawValue)")
                        let isDisconnected = editingAccount.map { appState.isAccountDisconnected($0.id) } ?? false
                        if hasValidWebSession(for: desc.id) && (!isDisconnected || didFreshWebSignIn) {
                            Label("Signed in to \(desc.displayName)", systemImage: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                                .font(.caption)
                        } else if editingAccount != nil && (!capturedCookies.isEmpty || isDisconnected) {
                            Label("Not connected to \(desc.displayName) — Sign In again", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .font(.caption)
                        } else {
                            Text("Sign in via \(loginURL.host ?? desc.displayName) (QR code or account login).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section(L("Account Identity")) {
                    TextField(currentDescriptor?.accountLabelPlaceholder ?? "Account Label", text: $displayName)
                    if currentDescriptor?.identifierRequired == true {
                        TextField(currentDescriptor?.identifierFieldLabel ?? "Account Identifier", text: $identifier)
                    } else if !identifier.isEmpty {
                        LabeledContent("Account", value: identifier)
                    }
                    Toggle(L("Enable Notifications for this Account"), isOn: $notificationsEnabled)
                }

                if !connectionFields.isEmpty {
                    Section("Connection & Credentials (Stored in Keychain)") {
                        ForEach(connectionFields) { field in
                            if field.isSecret {
                                SecureField(field.label, text: binding(for: field.key, defaultVal: field.defaultValue))
                            } else {
                                TextField(field.label, text: binding(for: field.key, defaultVal: field.defaultValue))
                            }
                        }

                        if connectionFields.contains(where: { $0.key == "accessToken" }) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Personal Gmail: leave token empty and use 'Sign In with \(currentDescriptor?.displayName ?? "Google Chat")' below.")
                                Text("Google Workspace API: get an OAuth2 accessToken with scopes chat.spaces.readonly & chat.messages.")
                                if let playgroundURL = URL(string: "https://developers.google.com/oauthplayground/") {
                                    Link("Open Google OAuth Playground", destination: playgroundURL)
                                        .font(.caption.weight(.medium))
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                }

            }
            .formStyle(.grouped)
            .navigationTitle(editingAccount == nil ? "Add Account" : "Edit Account")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("Cancel")) {
                        if editingAccount == nil {
                            appState.clearBufferedNativeEvents(for: draftAccountID)
                            appState.nativeProtocols.disconnect(accountID: draftAccountID)
                        }
                        dismiss()
                    }
                    .accessibilityIdentifier("accountDraftCancelButton")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(
                        editingAccount == nil
                            ? (isSaving ? "Adding..." : "Add Account")
                            : (isSaving ? "Saving..." : "Save Changes")
                    ) {
                        saveAccount()
                    }
                    .disabled(!canSaveAccount || isSaving)
                }
            }
            .sheet(item: $nativeAuthTarget) { target in
                NativeProtocolAuthSheet(
                    accountID: target.id,
                    descriptor: target.descriptor,
                    manager: appState.nativeProtocols
                ) { authID, detectedID in
                    authenticatedNativeAccountID = authID
                    draftAccountID = authID
                    isNativeAuthenticated = true
                    if identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       !detectedID.isEmpty {
                        identifier = detectedID
                    }
                }
            }
            .sheet(isPresented: $showWebLogin) {
                if let desc = currentDescriptor, let url = desc.webLoginURL {
                    let previewAccount = Account(
                        id: draftAccountID,
                        providerID: desc.id,
                        displayName: effectiveDisplayName,
                        accountIdentifier: effectiveIdentifier.isEmpty ? "New Account" : effectiveIdentifier
                    )
                    WebAuthSheet(account: previewAccount, descriptor: desc, loginURL: url) { cookies, detectedID, webView in
                        didCaptureWebSession = true
                        didFreshWebSignIn = true
                        capturedCookies = cookies
                        capturedWebView = webView
                        if identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           let detectedID, !detectedID.isEmpty {
                            identifier = detectedID
                        }
                    }
                }
            }
        }
        .onAppear {
            loadEditingAccountIfNeeded()
        }
        .onChange(of: selectedProviderID) { _, _ in
            guard editingAccount == nil else { return }
            appState.clearBufferedNativeEvents(for: draftAccountID)
            appState.nativeProtocols.disconnect(accountID: draftAccountID)
            draftAccountID = UUID()
            authenticatedNativeAccountID = nil
            identifier = ""
            fieldValues = [:]
            capturedCookies = [:]
            initialSecrets = [:]
            didCaptureWebSession = false
            capturedWebView = nil
            isNativeAuthenticated = false
        }
        #if os(macOS)
        .frame(width: 500, height: 520)
        #endif
    }

    private func hasValidWebSession(for providerID: ProviderID) -> Bool {
        switch providerID {
        case .teams:
            let skype = (capturedCookies["_teams_skypetoken"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let token = (fieldValues["accessToken"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return !skype.isEmpty || !token.isEmpty
        case .linkedin:
            return !(capturedCookies["li_at"] ?? "").isEmpty && !(capturedCookies["JSESSIONID"] ?? "").isEmpty
        case .facebook:
            return !(capturedCookies["c_user"] ?? "").isEmpty
        case .googleChat:
            let token = (fieldValues["accessToken"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return capturedCookies["_session_verified"] == "1" || !token.isEmpty
        default:
            return !capturedCookies.isEmpty
        }
    }

    private var effectiveDisplayName: String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let base = currentDescriptor?.displayName ?? selectedProviderID.rawValue
        let existingCount = appState.accounts.filter { $0.providerID == selectedProviderID }.count
        return existingCount == 0 ? base : "\(base) #\(existingCount + 1)"
    }

    private var effectiveIdentifier: String {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let primaryKey = currentDescriptor?.authFields.first(where: \.isPrimaryIdentifier)?.key,
           let val = fieldValues[primaryKey], !val.isEmpty {
            return val
        }
        return fieldValues["email"] ?? fieldValues["phone"] ?? fieldValues["handle"] ?? fieldValues["username"] ?? ""
    }

    private var hasConnectionFieldValue: Bool {
        connectionFields.contains { field in
            let val = (fieldValues[field.key] ?? field.defaultValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return !val.isEmpty
        }
    }

    private var canSaveAccount: Bool {
        if editingAccount != nil {
            return !effectiveDisplayName.isEmpty || !effectiveIdentifier.isEmpty
        }
        if !effectiveIdentifier.isEmpty {
            return true
        }
        return (currentDescriptor?.identifierRequired == false)
            && (isNativeAuthenticated || !capturedCookies.isEmpty || hasConnectionFieldValue)
    }

    private func loadEditingAccountIfNeeded() {
        guard !didLoadEditingAccount, let existing = editingAccount else { return }
        didLoadEditingAccount = true
        draftAccountID = existing.id
        selectedProviderID = existing.providerID
        displayName = existing.displayName
        identifier = existing.accountIdentifier
        notificationsEnabled = existing.notificationsEnabled

        let creds = appState.keychain.load(for: existing.id)
        var merged = existing.config
        for (k, v) in creds.secrets {
            merged[k] = v
        }
        fieldValues = merged
        capturedCookies = creds.cookies
        initialSecrets = creds.secrets
    }

    private var resolvedIdentifierForSave: String {
        let id = effectiveIdentifier
        if !id.isEmpty { return id }
        return "\(currentDescriptor?.displayName ?? "Account") Session"
    }

    private func binding(for key: String, defaultVal: String?) -> Binding<String> {
        Binding(
            get: { fieldValues[key] ?? defaultVal ?? "" },
            set: { fieldValues[key] = $0 }
        )
    }

    private func saveAccount() {
        guard !isSaving, let desc = currentDescriptor else { return }
        isSaving = true
        var config: [String: String] = [:]
        var secrets: [String: String] = [:]
        for field in desc.authFields {
            let val: String
            if field.isPrimaryIdentifier {
                val = effectiveIdentifier
            } else {
                val = fieldValues[field.key] ?? field.defaultValue ?? ""
            }
            if editingAccount != nil, field.isSecret {
                // Only submit edits, so an open Settings sheet cannot roll back
                // tokens rotated by a background request after the sheet opened.
                if val != (initialSecrets[field.key] ?? "") { secrets[field.key] = val }
                continue
            }
            guard !val.isEmpty else { continue }
            if field.isSecret {
                secrets[field.key] = val
            } else {
                config[field.key] = val
            }
        }

        Task {
            if let existing = editingAccount {
                if let capturedWebView {
                    appState.webBridge.adopt(webView: capturedWebView, for: existing.id)
                }
                if didCaptureWebSession, !capturedCookies.isEmpty {
                    do {
                        try appState.keychain.update(for: existing.id) { $0.cookies = capturedCookies }
                    } catch {
                        appState.lastSyncBanner = "Could not save account session: \(error.localizedDescription)"
                        isSaving = false
                        return
                    }
                }
                await appState.updateAccount(
                    id: existing.id,
                    displayName: effectiveDisplayName,
                    identifier: resolvedIdentifierForSave,
                    notificationsEnabled: notificationsEnabled,
                    config: config,
                    secrets: secrets
                )
            } else {
                let finalAccountID = authenticatedNativeAccountID ?? draftAccountID
                if let capturedWebView {
                    appState.webBridge.adopt(webView: capturedWebView, for: finalAccountID)
                }
                await appState.addAccount(
                    id: finalAccountID,
                    providerID: selectedProviderID,
                    displayName: effectiveDisplayName,
                    identifier: resolvedIdentifierForSave,
                    notificationsEnabled: notificationsEnabled,
                    config: config,
                    secrets: secrets,
                    cookies: capturedCookies
                )
            }
            isSaving = false
            dismiss()
        }
    }
}
