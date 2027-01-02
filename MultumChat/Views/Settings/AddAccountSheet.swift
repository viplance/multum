import SwiftUI
import AuthenticationServices
import WebKit
import MultumCore
import MultumProviders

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
    @State private var browserChoiceID = ""
    @State private var browserClientID = ""
    @State private var browserResult: BrowserSignInResult?
    @State private var browserError: String?
    @State private var browserIsSigningIn = false
    @State private var browserCoordinator = BrowserSignInCoordinator()
    @State private var browserTask: Task<Void, Never>?
    #if os(macOS)
    @State private var outsideClickMonitor: Any?
    #endif

    private var browserProvider: (any BrowserAccountAuthenticating)? {
        appState.registry.provider(for: selectedProviderID) as? any BrowserAccountAuthenticating
    }
    private var browserOptions: [BrowserSignInOption] { browserProvider?.browserSignInOptions ?? [] }
    private var browserOption: BrowserSignInOption? { browserOptions.first { $0.id == browserChoiceID } }
    private var hasBrowserAuthorization: Bool {
        browserResult != nil || (editingAccount?.config["mailOAuthService"] == browserChoiceID && !(initialSecrets["accessToken"] ?? "").isEmpty)
    }

    private var descriptors: [ProviderDescriptor] {
        appState.registeredDescriptors
    }

    private var currentDescriptor: ProviderDescriptor? {
        appState.registry.descriptor(for: selectedProviderID) ?? descriptors.first
    }

    private var connectionFields: [AuthFieldDescriptor] {
        browserOption == nil ? (currentDescriptor?.authFields ?? []).filter { !$0.isPrimaryIdentifier } : []
    }

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            PopupHeaderView(title: editingAccount == nil ? L("Add Account") : L("Edit Account")) {
                if editingAccount == nil {
                    appState.clearBufferedNativeEvents(for: draftAccountID)
                    appState.nativeProtocols.disconnect(accountID: draftAccountID)
                }
                dismiss()
            }
            Divider()
            #endif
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

                if !browserOptions.isEmpty {
                    Section(L("Sign-in method")) {
                        Picker(L("Sign-in method"), selection: $browserChoiceID) {
                            Text(L("IMAP / SMTP (app password)")).tag("")
                            ForEach(browserOptions) { Text($0.title).tag($0.id) }
                        }
                        .accessibilityIdentifier("accountBrowserMethodPicker")
                        .disabled(browserIsSigningIn)
                        if let option = browserOption {
                            if !hasBrowserAuthorization {
                                Text(L("Sign in securely in your browser. Multum does not receive your password."))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            DisclosureGroup(L("OAuth app registration")) {
                                TextField("OAuth Client ID", text: $browserClientID)
                                    .textContentType(.none)
                                Link(L("Register application"), destination: option.registrationURL)
                                Text(L("Requires a registered Multum OAuth application. See docs/specs/EMAIL_OAUTH.md for platform settings."))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Button {
                                startBrowserSignIn(option)
                            } label: {
                                if browserIsSigningIn { MultumSpinnerView(height: 12) }
                                else { Label(L("Sign in through browser"), systemImage: "globe") }
                            }
                            .disabled(browserIsSigningIn)
                            .accessibilityIdentifier("accountMailBrowserSignIn")
                            if browserIsSigningIn {
                                Button(L("Cancel sign-in")) { browserTask?.cancel(); browserCoordinator.cancel() }
                            }
                            if hasBrowserAuthorization {
                                Label(L("Mail account authorized"), systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                            }
                            if let browserError { Text(browserError).foregroundStyle(.red).font(.caption) }
                        }
                    }
                }

                if let desc = currentDescriptor, desc.authStrategy == .qrOrPhone {
                    Section {
                        Button {
                            nativeAuthTarget = NativeAuthTarget(id: draftAccountID, descriptor: desc)
                        } label: {
                            Label(L("Sign In with %@", desc.displayName), systemImage: "qrcode.viewfinder")
                        }
                        if isNativeAuthenticated && !(editingAccount.map { appState.isAccountDisconnected($0.id) } ?? false) {
                            Label(L("Connected natively to %@", desc.displayName), systemImage: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                                .font(.caption)
                        } else if editingAccount != nil && isNativeAuthenticated {
                            Label(L("Disconnected from %@ — Sign In again", desc.displayName), systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .font(.caption)
                        } else {
                            Text(L("Connect directly via native %@ protocol (scan QR code, no browser needed).", desc.displayName))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if let desc = currentDescriptor, let loginURL = desc.webLoginURL {
                    Section {
                        Button {
                            showWebLogin = true
                        } label: {
                            Label(L("Sign In with %@", desc.displayName), systemImage: "qrcode.viewfinder")
                        }
                        .accessibilityIdentifier("accountWebSignIn.\(desc.id.rawValue)")
                        let isDisconnected = editingAccount.map { appState.isAccountDisconnected($0.id) } ?? false
                        if hasValidWebSession(for: desc.id) && (!isDisconnected || didFreshWebSignIn) {
                            Label(L("Signed in to %@", desc.displayName), systemImage: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                                .font(.caption)
                        } else if editingAccount != nil && (!capturedCookies.isEmpty || isDisconnected) {
                            Label(L("Not connected to %@ — Sign In again", desc.displayName), systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .font(.caption)
                        } else {
                            Text(L("Sign in via %@ (QR code or account login).", loginURL.host ?? desc.displayName))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section(L("Account Identity")) {
                    TextField(L(currentDescriptor?.accountLabelPlaceholder ?? "Account Label"), text: $displayName)
                    if currentDescriptor?.identifierRequired == true {
                        TextField(L(currentDescriptor?.identifierFieldLabel ?? "Account Identifier"), text: $identifier)
                            .disabled(browserOption != nil)
                    } else if !identifier.isEmpty {
                        LabeledContent(L("Account"), value: identifier)
                    }
                    Toggle(L("Enable Notifications for this Account"), isOn: $notificationsEnabled)
                    #if os(macOS)
                    if selectedProviderID == .imessage {
                        let chatDBPath = FileManager.default.homeDirectoryForCurrentUser
                            .appendingPathComponent("Library/Messages/chat.db").path
                        if !FileManager.default.isReadableFile(atPath: chatDBPath) {
                            HStack(spacing: 8) {
                                Label(L("Full Disk Access required"), systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                Spacer()
                                Button(L("Open Settings")) {
                                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                                        NSWorkspace.shared.open(url)
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        } else {
                            Label(L("Full Disk Access granted"), systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        }
                    }
                    #endif
                }

                if !connectionFields.isEmpty {
                    Section(L("Connection & Credentials (Stored in Keychain)")) {
                        ForEach(connectionFields) { field in
                            if field.isSecret {
                                SecureField(L(field.label), text: binding(for: field.key, defaultVal: field.defaultValue))
                            } else {
                                TextField(L(field.label), text: binding(for: field.key, defaultVal: field.defaultValue))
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
            Divider()
            HStack {
                Spacer()
                Button(
                    editingAccount == nil
                        ? (isSaving ? L("Adding...") : L("Add Account"))
                        : (isSaving ? L("Saving...") : L("Save Changes"))
                ) {
                    saveAccount()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSaveAccount || isSaving)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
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
        .onAppear {
            loadEditingAccountIfNeeded()
            #if os(macOS)
            if outsideClickMonitor == nil {
                outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
                    if let window = event.window, window.attachedSheet != nil {
                        dismiss()
                    }
                    return event
                }
            }
            #endif
        }
        .onDisappear {
            browserTask?.cancel()
            browserCoordinator.cancel()
            #if os(macOS)
            if let monitor = outsideClickMonitor {
                NSEvent.removeMonitor(monitor)
                outsideClickMonitor = nil
            }
            #endif
        }
        .onChange(of: browserChoiceID) { _, _ in
            browserResult = nil; browserError = nil
            browserClientID = browserOption.flatMap { Bundle.main.object(forInfoDictionaryKey: $0.defaultClientIDKey) as? String } ?? ""
        }
        .onChange(of: selectedProviderID) { _, newProvider in
            browserTask?.cancel(); browserCoordinator.cancel()
            browserChoiceID = ""; browserResult = nil; browserError = nil
            guard editingAccount == nil else { return }
            #if os(macOS)
            if newProvider == .imessage && displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                displayName = Host.current().localizedName ?? NSFullUserName()
            }
            #endif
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
        if browserIsSigningIn { return false }
        if browserOption != nil { return hasBrowserAuthorization && !effectiveIdentifier.isEmpty }
        if editingAccount != nil {
            return !effectiveDisplayName.isEmpty || !effectiveIdentifier.isEmpty
        }
        if !effectiveIdentifier.isEmpty {
            return true
        }
        if currentDescriptor?.identifierRequired == false
            && connectionFields.isEmpty
            && currentDescriptor?.webLoginURL == nil
            && currentDescriptor?.authStrategy != .qrOrPhone {
            return !effectiveDisplayName.isEmpty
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
        browserChoiceID = existing.config["mailOAuthService"] ?? ""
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

    private func startBrowserSignIn(_ option: BrowserSignInOption) {
        guard let provider = browserProvider, !browserIsSigningIn else { return }
        let clientID = browserClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientID.isEmpty else {
            browserError = L("Enter the registered Multum OAuth Client ID in OAuth app registration.")
            return
        }
        browserError = nil; browserIsSigningIn = true
        let targetID = selectedProviderID
        browserTask = Task { @MainActor in
            defer { browserIsSigningIn = false }
            do {
                let result = try await browserCoordinator.signIn(option: option, clientID: clientID, clientSecret: "", provider: provider)
                try Task.checkCancellation()
                guard selectedProviderID == targetID, browserChoiceID == option.id else { return }
                if let existing = editingAccount, result.identifier.lowercased() != existing.accountIdentifier.lowercased() {
                    browserError = L("This is a different mailbox. Add it as a separate account.")
                    return
                }
                browserResult = result
                identifier = result.identifier
                fieldValues["email"] = result.identifier
            } catch is CancellationError {
                browserError = L("Browser sign-in was cancelled.")
            } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
                browserError = L("Browser sign-in was cancelled or closed.")
            } catch { browserError = error.localizedDescription }
        }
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

        if browserOption != nil {
            config["mailOAuthService"] = browserChoiceID
            config["email"] = effectiveIdentifier
            if let browserResult {
                config.merge(browserResult.config) { _, new in new }
                secrets.merge(browserResult.secrets) { _, new in new }
            }
        } else if let existingOAuthService = editingAccount?.config["mailOAuthService"], !existingOAuthService.isEmpty {
            config["mailOAuthService"] = existingOAuthService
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
                        appState.lastSyncBanner = String(format: L("Could not save account session: %@"), error.localizedDescription)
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
