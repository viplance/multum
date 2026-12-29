import SwiftUI
import WebKit
import OSLog
import MultumCore
import MultumProviders
#if os(macOS)
import AppKit
#else
import UIKit
#endif

private let desktopSafariUserAgent =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.2 Safari/605.1.15"

/// Each ordinary sign-in starts in a fresh ephemeral browser. Recovery uses the saved account session.
struct WebAuthSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppState.self) private var appState
    let account: Account
    let descriptor: ProviderDescriptor
    let loginURL: URL
    let onCaptureSession: (_ cookies: [String: String], _ detectedIdentifier: String?, _ webView: WKWebView?) -> Void

    @State private var dataStore: WKWebsiteDataStore
    @State private var webViewHolder = WebViewHolder()
    @State private var statusText: String = "Waiting for sign-in..."
    @State private var canCompleteLinkedIn = false
    @State private var linkedInEmptyShellPolls = 0
    @State private var failedLinkedInCookieSignature: String?
    @State private var isWaitingForManualCompletion = false
    @State private var isValidatingSignIn = false
    @State private var signInError: String?
    @State private var didComplete = false
    @State private var canCompleteSignIn = false
    @State private var authenticatedTeamsWebView: WKWebView?
    @State private var signInAttemptID = UUID()
    @State private var monitoringTask: Task<Void, Never>?
    @State private var isSheetActive = true
    @State private var isPreparingWebSession: Bool
    @State private var recoverySession: (any WebAccountRecoverySession)?

    init(
        account: Account,
        descriptor: ProviderDescriptor,
        loginURL: URL,
        recoverySession: (any WebAccountRecoverySession)? = nil,
        onCaptureSession: @escaping (_ cookies: [String: String], _ detectedIdentifier: String?, _ webView: WKWebView?) -> Void
    ) {
        self.account = account
        self.descriptor = descriptor
        self.loginURL = loginURL
        self._isPreparingWebSession = State(initialValue: recoverySession != nil)
        self._recoverySession = State(initialValue: recoverySession)
        self.onCaptureSession = onCaptureSession
        self._dataStore = State(initialValue: descriptor.id == .bip
            ? WKWebsiteDataStore(forIdentifier: account.id)
            : WebAccountDataStore.freshSignIn())
    }

    private var sheetTitle: String {
        if recoverySession != nil { return "\(descriptor.displayName) — Restore history" }
        let label = account.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if label.isEmpty
            || label.caseInsensitiveCompare(descriptor.displayName) == .orderedSame
            || label.caseInsensitiveCompare("\(descriptor.displayName) #1") == .orderedSame {
            return "\(descriptor.displayName) Sign In"
        }
        return "\(descriptor.displayName) Sign In — \(label)"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                #if os(macOS)
                PopupHeaderView(title: descriptor.displayName) { dismiss() }
                Divider()
                #endif
                if let recoverySession {
                    HStack(alignment: .top, spacing: 10) {
                        DebouncedMultumSpinner(isActive: recoverySession.isWorking, height: 12)
                        Text(recoverySession.status)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if recoverySession.canRetry {
                            Button("Retry") { recoverySession.retry() }
                                .disabled(recoverySession.isWorking)
                        }
                    }
                    .padding(12)
                    Divider()
                }
                if isPreparingWebSession {
                    MultumSpinnerView(height: 18)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    IsolatedWebView(url: recoverySession?.url ?? loginURL, dataStore: dataStore, holder: webViewHolder, recoverySession: recoverySession,
                        bootstrapScript: (ProviderRegistry.shared.provider(for: descriptor.id) as? any WebSignInSessionCapturing)?.signInBootstrapJavaScript)
                        .id(signInAttemptID)
                }
            }
                .navigationTitle(sheetTitle)
                .toolbar {
                    ToolbarItem(placement: .status) {
                        HStack(spacing: 6) {
                            if signInError == nil && !isWaitingForManualCompletion {
                                MultumSpinnerView(height: 18)
                                    .controlSize(.small)
                            }
                            Text(statusText)
                                .font(.caption)
                                .foregroundStyle(signInError != nil ? Color.red : Color.secondary)
                        }
                    }
                    ToolbarItem(placement: .cancellationAction) {
                        HStack(spacing: 12) {
                            Button("Close") { dismiss() }
                                .accessibilityIdentifier("webAuthCloseButton")
                            if recoverySession == nil {
                                Button(action: restartSignIn) {
                                    Image(systemName: "arrow.counterclockwise")
                                }
                                .accessibilityLabel(L("Sign in again"))
                                .hoverTooltip(L("Sign in again"))
                                .disabled(isValidatingSignIn || isPreparingWebSession)
                                .accessibilityIdentifier("webAuthRestartButton")
                            }
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            Task { await captureAndClose() }
                        }
                        .disabled((recoverySession.map { !$0.isComplete || $0.isWorking } ?? !canCompleteSignIn) || (descriptor.id == .linkedin && !canCompleteLinkedIn) || isValidatingSignIn || isPreparingWebSession)
                        .accessibilityIdentifier("webAuthDoneButton")
                    }
                }
        }
        .onAppear {
            isSheetActive = true
            startMonitoringSignIn()
        }
        .onChange(of: signInAttemptID) { _, _ in startMonitoringSignIn() }
        .onDisappear {
            monitoringTask?.cancel()
            monitoringTask = nil
            isSheetActive = false
            recoverySession?.invalidate()
            webViewHolder.uiDelegate.closePopups()
        }
        #if os(macOS)
        .frame(width: 840, height: 660)
        #endif
    }

    private func startMonitoringSignIn() {
        monitoringTask?.cancel()
        monitoringTask = Task { @MainActor in
            Logger(subsystem: "enotix.MultumChat", category: "WebSignInE2E").notice("Web sign-in monitor started provider=\(descriptor.id.rawValue, privacy: .public)")
            if isPreparingWebSession {
                statusText = "Preparing sign-in…"
                dataStore = WebAccountDataStore.saved(accountID: account.id, cookies: appState.keychain.load(for: account.id).cookies)
                guard !Task.isCancelled else { return }
                isPreparingWebSession = false
            }
            if recoverySession == nil { await monitorLoginCompletion() }
        }
    }

    private func restartSignIn() {
        webViewHolder.webView?.stopLoading()
        webViewHolder.uiDelegate.closePopups()
        webViewHolder = WebViewHolder()
        dataStore = descriptor.id == .bip
            ? WKWebsiteDataStore(forIdentifier: account.id)
            : WebAccountDataStore.freshSignIn()
        canCompleteSignIn = false
        authenticatedTeamsWebView = nil
        canCompleteLinkedIn = false
        linkedInEmptyShellPolls = 0
        failedLinkedInCookieSignature = nil
        signInError = nil
        isWaitingForManualCompletion = false
        statusText = "Waiting for sign-in..."
        signInAttemptID = UUID()
    }

    private func monitorLoginCompletion() async {
        while !Task.isCancelled && !didComplete {
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled && !didComplete else { break }

            let state = await checkSignInState()
            guard !isValidatingSignIn, signInError == nil else { continue }
            switch state {
            case .waiting:
                canCompleteSignIn = false
                isWaitingForManualCompletion = false
                statusText = "Waiting for sign-in..."
            case .loadingSession:
                canCompleteSignIn = false
                isWaitingForManualCompletion = false
                statusText = "Loading chats..."
            case .manualCompletion:
                canCompleteSignIn = true
                isWaitingForManualCompletion = true
                statusText = "Signed in. Click Done to connect \(descriptor.displayName)."
                if descriptor.id != .linkedin { return }
            case .authenticated:
                canCompleteSignIn = true
                isWaitingForManualCompletion = false
                statusText = "Signed in!"
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled && !didComplete && !isValidatingSignIn else { continue }
                await captureAndClose()
                if didComplete { return }
            }
        }
    }

    private enum SignInProbeState {
        case waiting
        case loadingSession
        case authenticated
        case manualCompletion
    }

    @MainActor
    private func checkSignInState() async -> SignInProbeState {
        guard let webView = webViewHolder.webView else { return .waiting }

        if let capture = ProviderRegistry.shared.provider(for: descriptor.id) as? any WebSignInSessionCapturing {
            return await probeState(js: capture.signInProbeJavaScript, in: webView)
        }

        switch descriptor.id {
        case .bip:
            let js = """
            (() => {
                try {
                    const hasSearchInput = Boolean(
                        document.querySelector('input[type="search"], input[placeholder*="Поиск"], input[placeholder*="Search"], input[placeholder*="Ara"]')
                    );
                    const hasChatItems = Boolean(
                        document.querySelector('[role="listitem"], [class*="chat-list"], [class*="chatList"], [class*="conversation"], [class*="contact-item"]')
                    );
                    const bodyText = (document.body?.innerText || '').toLowerCase();
                    const hasWelcome = bodyText.includes('bip') && (hasSearchInput || hasChatItems || localStorage.length > 0);
                    if (hasSearchInput && (hasChatItems || bodyText.includes('настольное приложение') || bodyText.includes('desktop app'))) {
                        return 'ready';
                    }
                    if (hasWelcome && (hasSearchInput || hasChatItems)) {
                        return 'ready';
                    }
                    return 'waiting';
                } catch (e) {
                    return 'waiting';
                }
            })();
            """
            return await probeState(js: js, in: webView)

        case .whatsapp:
            let js = """
            (() => {
                try {
                    const hasWid = Boolean(localStorage.getItem('last-wid-md') || localStorage.getItem('last-wid'));
                    const hasChatList = Boolean(
                        document.querySelector('#pane-side') ||
                        document.querySelector('[data-testid="chat-list"]') ||
                        document.querySelector('[aria-label="Chat list"]')
                    );
                    if (hasChatList) return 'ready';
                    if (hasWid || document.body.innerText.includes('Loading your chats')) return 'loading';
                    return 'waiting';
                } catch (e) {
                    return 'waiting';
                }
            })();
            """
            return await probeState(js: js, in: webView)

        case .telegram:
            let js = """
            (() => {
                try {
                    const elText = (el) => ((el?.innerText || el?.textContent || '').trim());
                    const hasAuthForm = Boolean(document.querySelector('#auth-qr-form, #auth-phone-number-form, #auth-code-form, #auth-password-form, .auth-form'));
                    const rows = [];
                    for (const a of Array.from(document.querySelectorAll('a[href^="#"]'))) {
                        const href = (a.getAttribute('href') || '').trim();
                        if (/^#-?\\d+$/.test(href)) {
                            rows.push(a.closest('.ListItem, [role="listitem"], li') || a);
                        }
                    }
                    for (const el of Array.from(document.querySelectorAll('.chat-list .ListItem.Chat, .chat-list .ListItem, #LeftColumn-main .ListItem.Chat, .chatlist .chatlist-chat, [data-peer-id]'))) {
                        rows.push(el);
                    }
                    if (!hasAuthForm && rows.some(r => elText(r).length > 0)) return 'ready';
                    const isNonEmptyStore = (key) => {
                        const raw = localStorage.getItem(key);
                        return Boolean(raw && raw !== '{}' && raw !== 'null');
                    };
                    if (!hasAuthForm && (isNonEmptyStore('user_auth') || isNonEmptyStore('account1') || document.querySelector('.chat-list'))) {
                        return 'loading';
                    }
                    return 'waiting';
                } catch (e) {
                    return 'waiting';
                }
            })();
            """
            return await probeState(js: js, in: webView)

        case .facebook:
            let cookies = await fetchAllCookies()
            guard cookies.contains(where: { $0.name == "c_user" && !$0.value.isEmpty }) else {
                return .waiting
            }
            let js = """
            (() => {
                try {
                    const path = (window.location.pathname || '').toLowerCase();
                    if (path.includes('/login') || path.includes('/checkpoint') || document.querySelector('input[type="password"]')) {
                        return 'waiting';
                    }
                    const rows = Array.from(document.querySelectorAll('a[href*="/t/"], a[href*="/messages/t/"], [role="grid"] [role="row"]'));
                    return rows.some(r => (r.innerText || r.textContent || '').trim().length > 0) ? 'ready' : 'loading';
                } catch (e) {
                    return 'loading';
                }
            })();
            """
            let state = await probeState(js: js, in: webView)
            return state == .authenticated ? .manualCompletion : state

        case .linkedin:
            let (probe, cookieSignature) = await probeLinkedInState(in: webView)
            if failedLinkedInCookieSignature != nil, cookieSignature != failedLinkedInCookieSignature {
                signInError = nil
                failedLinkedInCookieSignature = nil
            }
            switch probe {
            case .ready:
                linkedInEmptyShellPolls = 0
                canCompleteLinkedIn = true
                if let failed = failedLinkedInCookieSignature, cookieSignature == failed {
                    return .manualCompletion
                }
                return .authenticated
            case .shell:
                canCompleteLinkedIn = true
                linkedInEmptyShellPolls += 1
                if linkedInEmptyShellPolls >= 4 {
                    if let failed = failedLinkedInCookieSignature, cookieSignature == failed {
                        return .manualCompletion
                    }
                    return .authenticated
                }
                return .loadingSession
            case .loading:
                linkedInEmptyShellPolls = 0
                canCompleteLinkedIn = false
                return .loadingSession
            case .waiting:
                linkedInEmptyShellPolls = 0
                canCompleteLinkedIn = false
                return .waiting
            }

        case .teams:
            // OAuth may finish in the child window without closing it or navigating its opener.
            let candidates = [webView] + webViewHolder.uiDelegate.popupWebViews
            for candidate in candidates where TeamsSessionRenewal.isTeamsHost(candidate.url?.host) {
                let tokens = await TeamsWebSessionTokens.extract(in: candidate)
                if TeamsSessionRenewal.hasUsableSignInToken(tokens.skypeToken) {
                    authenticatedTeamsWebView = candidate
                    return .authenticated
                }
            }
            return candidates.contains { TeamsSessionRenewal.isTeamsHost($0.url?.host) } ? .loadingSession : .waiting

        case .slack:
            let url = webView.url?.absoluteString.lowercased() ?? ""
            guard url.contains("app.slack.com/client") else { return .waiting }
            let js = """
            (() => {
                try {
                    const raw = localStorage.getItem('localConfig_v2');
                    if (!raw) return 'loading';
                    const cfg = JSON.parse(raw);
                    if (cfg && cfg.teams) {
                        for (const team of Object.values(cfg.teams)) {
                            if (team && typeof team.token === 'string' && team.token.startsWith('xoxc-')) {
                                return 'ready';
                            }
                        }
                    }
                    return 'loading';
                } catch (e) {
                    return 'waiting';
                }
            })();
            """
            let state = await evalString(js, in: webView)
            if state == "ready" { return .authenticated }
            if state == "loading" { return .loadingSession }
            return .waiting

        case .zoom:
            guard !webViewHolder.uiDelegate.hasOpenPopups else { return .waiting }
            let js = """
            (() => {
                try {
                    const host = (window.location.hostname || '').toLowerCase();
                    const path = (window.location.pathname || '').toLowerCase();
                    if (!host.includes('app.zoom.us') || path.includes('signin') || path.includes('login')
                        || document.querySelector('input[type="email"], input[type="password"], input[autocomplete="one-time-code"]')) {
                        return 'waiting';
                    }
                    const rows = Array.from(document.querySelectorAll('.chat-list-item, [class*="chat-item"], [role="treeitem"], [data-testid*="chat"]'));
                    if (rows.some(r => (r.innerText || r.textContent || '').trim().length > 0)) {
                        return 'ready';
                    }
                    return 'waiting';
                } catch (e) {
                    return 'waiting';
                }
            })();
            """
            return await probeState(js: js, in: webView)

        case .googleChat:
            guard !webViewHolder.uiDelegate.hasOpenPopups else { return .waiting }
            let js = """
            (() => {
                try {
                    const host = (window.location.hostname || '').toLowerCase();
                    if (host.includes('accounts.google.com') || (!host.includes('chat.google.com') && !host.includes('mail.google.com'))
                        || document.querySelector('input[type="email"], input[type="password"], input[autocomplete="one-time-code"]')) {
                        return 'waiting';
                    }
                    const rows = Array.from(document.querySelectorAll('[data-group-id], [role="treeitem"], [aria-label*="Direct messages" i] [role="listitem"], [aria-label*="Spaces" i] [role="listitem"]'));
                    if (rows.some(r => (r.innerText || r.textContent || '').trim().length > 0)) {
                        return 'ready';
                    }
                    if (host.includes('chat.google.com')) {
                        return 'loading';
                    }
                    return 'waiting';
                } catch (e) {
                    return 'waiting';
                }
            })();
            """
            return await probeState(js: js, in: webView)

        default:
            return .waiting
        }
    }

    @MainActor
    private func probeLinkedInState(in webView: WKWebView) async -> (probe: LinkedInWebSignIn.ProbeResult, cookieSignature: String?) {
        guard !webViewHolder.uiDelegate.hasOpenPopups else {
            return (.waiting, nil)
        }
        let cookies = await fetchAllCookies()
        guard let cookieSignature = LinkedInWebSignIn.sessionCookieSignature(cookies) else {
            return (.waiting, nil)
        }
        let raw = await evalString(LinkedInWebSignIn.probeScript, in: webView)
        guard !webViewHolder.uiDelegate.hasOpenPopups else {
            return (.waiting, nil)
        }
        let probe = raw.flatMap(LinkedInWebSignIn.ProbeResult.init(rawValue:)) ?? .waiting
        return (probe, cookieSignature)
    }

    @MainActor
    private func probeState(js: String, in webView: WKWebView) async -> SignInProbeState {
        if let status = await evalString(js, in: webView) {
            if status == "ready" { return .authenticated }
            if status == "loading" { return .loadingSession }
        }
        return .waiting
    }

    @MainActor
    private func captureAndClose() async {
        guard isSheetActive, !Task.isCancelled, !didComplete, !isValidatingSignIn else { return }
        isValidatingSignIn = true
        defer { isValidatingSignIn = false }
        signInError = nil
        failedLinkedInCookieSignature = nil
        if let recoverySession, !recoverySession.isComplete { return }
        var validatedLinkedInCookieSig: String?
        if descriptor.id == .linkedin {
            guard let webView = webViewHolder.webView else { return }
            let preCheck = await probeLinkedInState(in: webView)
            guard (preCheck.probe == .ready || preCheck.probe == .shell),
                  let cookieSig = preCheck.cookieSignature,
                  !didComplete else {
                statusText = "Finish signing in to LinkedIn, then open Messaging and click Done."
                return
            }
            validatedLinkedInCookieSig = cookieSig
        }
        let cookies = await fetchAllCookies()
        var map: [String: String] = ["_session_verified": "1"]
        if descriptor.id == .linkedin {
            validatedLinkedInCookieSig = LinkedInWebSignIn.sessionCookieSignature(cookies) ?? validatedLinkedInCookieSig
            map.merge(LinkedInWebSignIn.sessionCookies(cookies)) { _, new in new }
            if let webView = webViewHolder.webView, let agent = await evalString("navigator.userAgent", in: webView) {
                map["_linkedin_user_agent"] = agent
            }
            statusText = "Checking LinkedIn API access…"
            do {
                map = try await LinkedInNativeService.shared.validateSignIn(account: account, cookies: map)
                guard let webView = webViewHolder.webView else { return }
                let postCheck = await probeLinkedInState(in: webView)
                guard (postCheck.probe == .ready || postCheck.probe == .shell),
                      postCheck.cookieSignature != nil else {
                    statusText = "Finish LinkedIn sign-in, then click Done."
                    return
                }
            } catch {
                failedLinkedInCookieSignature = validatedLinkedInCookieSig
                signInError = error.localizedDescription
                statusText = "Could not connect LinkedIn: \(error.localizedDescription)"
                return
            }
        } else {
            for cookie in cookies { map[cookie.name] = cookie.value }
        }
        if let capture = ProviderRegistry.shared.provider(for: descriptor.id) as? any WebSignInSessionCapturing {
            guard let webView = webViewHolder.webView else { return }
            do {
                guard let snapshot = try await webView.callAsyncJavaScript("return await \(capture.signInSnapshotJavaScript)",
                    arguments: [:], in: nil, in: .page) as? String,
                      !snapshot.isEmpty else {
                    throw ProviderError.authenticationFailed("The provider has not finished saving its sign-in session.")
                }
                map[capture.signInSnapshotKey] = snapshot
            } catch {
                signInError = error.localizedDescription
                statusText = "Could not capture the signed-in protocol session."
                return
            }
        }
        if descriptor.id == .slack, let webView = webViewHolder.webView {
            let tokenJS = """
            (() => {
                try {
                    const raw = localStorage.getItem('localConfig_v2');
                    if (raw) {
                        const cfg = JSON.parse(raw);
                        if (cfg && cfg.teams) {
                            for (const team of Object.values(cfg.teams)) {
                                if (team && typeof team.token === 'string' && team.token.startsWith('xoxc-')) {
                                    return JSON.stringify({ token: team.token, teamId: team.id || '', teamName: team.name || '' });
                                }
                            }
                        }
                    }
                    if (window.TS && window.TS.boot_data && typeof window.TS.boot_data.api_token === 'string' && window.TS.boot_data.api_token.startsWith('xoxc-')) {
                        return JSON.stringify({ token: window.TS.boot_data.api_token, teamId: window.TS.boot_data.team_id || '', teamName: '' });
                    }
                    for (let i = 0; i < localStorage.length; i++) {
                        const val = localStorage.getItem(localStorage.key(i) || '') || '';
                        const m = val.match(/xoxc-[A-Za-z0-9-]+/);
                        if (m) return JSON.stringify({ token: m[0], teamId: '', teamName: '' });
                    }
                    return null;
                } catch (e) {
                    return null;
                }
            })();
            """
            let rawToken = await evalString(tokenJS, in: webView)
            Logger(subsystem: "enotix.MultumChat", category: "WebAuthSheet").notice("Slack token extraction: found=\((rawToken != nil), privacy: .public) url=\(webView.url?.host ?? "nil", privacy: .public)")
            if let raw = rawToken,
               let data = raw.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String],
               let token = obj["token"], !token.isEmpty {
                map["token"] = token
                if let dCookie = cookies.first(where: { $0.name == "d" && $0.domain.hasSuffix("slack.com") })?.value
                    ?? cookies.first(where: { $0.name == "d" })?.value {
                    map["cookie_d"] = dCookie
                }
                if let teamName = obj["teamName"], !teamName.isEmpty {
                    map["team"] = teamName
                }
                if let teamId = obj["teamId"], !teamId.isEmpty {
                    map["team_id"] = teamId
                }
            }
        }
        if descriptor.id == .googleChat {
            statusText = "Checking Google Chat API and message history…"
            do {
                map = try await GoogleChatNativeAPI.shared.validateSignIn(account: account, cookies: map)
            } catch {
                signInError = error.localizedDescription
                statusText = "Google Chat API check failed. The account has not been connected."
                return
            }
        }
        if descriptor.id == .teams, let webView = authenticatedTeamsWebView ?? webViewHolder.webView {
            statusText = "Checking Microsoft Teams session…"
            let tokens = await TeamsWebSessionTokens.extract(in: webView)
            guard TeamsSessionRenewal.isTeamsHost(webView.url?.host),
                  let skype = tokens.skypeToken,
                  TeamsSessionRenewal.hasUsableSignInToken(skype) else {
                statusText = "Waiting for Microsoft Teams session token…"
                return
            }
            map["_teams_skypetoken"] = skype
            if let chatsvc = tokens.chatsvcURL, !chatsvc.isEmpty {
                map["_teams_chatsvc_url"] = chatsvc
            }
            if let mri = tokens.userMRI, !mri.isEmpty {
                map["_teams_user_mri"] = mri
            }
            if let mt = tokens.mtToken, !mt.isEmpty {
                map["_teams_mt_token"] = mt
            }
            if let mtURL = tokens.mtURL, !mtURL.isEmpty {
                map["_teams_mt_url"] = mtURL
            }
            if let graph = tokens.graphToken, !graph.isEmpty {
                map["_teams_graph_token"] = graph
            }
            if let presence = tokens.presenceToken, !presence.isEmpty {
                map["_teams_presence_token"] = presence
            }
        }
        guard isSheetActive, !didComplete, !Task.isCancelled else { return }
        if recoverySession == nil {
            do {
                let currentCookies = await dataStore.httpCookieStore.allCookies()
            if descriptor.id == .bip {
                map[WebAccountDataStore.identifierKey] = account.id.uuidString
                if let webView = webViewHolder.webView {
                    let dumpJS = """
                    (() => {
                        const dump = (s) => {
                            const o = {};
                            for (let i = 0; i < s.length; i++) {
                                const k = s.key(i);
                                o[k] = s.getItem(k);
                            }
                            return o;
                        };
                        return JSON.stringify({ ls: dump(localStorage), ss: dump(sessionStorage) });
                    })();
                    """
                    if let snapshot = try? await webView.evaluateJavaScript(dumpJS) as? String, !snapshot.isEmpty {
                        map["_bip_web_storage"] = snapshot
                        Logger(subsystem: "enotix.MultumChat", category: "WebSessionBridge").warning("BiP saved storage snapshot bytes=\(snapshot.count, privacy: .public)")
                    }
                }
            } else if !(ProviderRegistry.shared.provider(for: descriptor.id) is any WebSignInSessionCapturing) {
                let identifier = try await WebAccountDataStore.persist(cookies: currentCookies)
                map[WebAccountDataStore.identifierKey] = identifier.uuidString
            }
            } catch {
                if !Task.isCancelled { signInError = "Could not save the new browser session. Try again." }
                return
            }
        }
        let detectedID = await detectAccountIdentifierFromWebView(cookies: cookies)
        guard isSheetActive, !Task.isCancelled else { return }
        didComplete = true
        let nativeProvider = ProviderRegistry.shared.provider(for: descriptor.id) is any LocalClientProvider
        let liveWebView = nativeProvider ? nil : webViewHolder.webView
        if nativeProvider { webViewHolder.webView?.stopLoading() }
        onCaptureSession(map, detectedID, liveWebView)
        Logger(subsystem: "enotix.MultumChat", category: "WebSignInE2E").notice("Web sign-in captured provider=\(descriptor.id.rawValue, privacy: .public)")
        dismiss()
    }

    @MainActor
    private func detectAccountIdentifierFromWebView(cookies: [HTTPCookie]) async -> String? {
        guard let webView = webViewHolder.webView else { return nil }

        switch descriptor.id {
        case .whatsapp:
            let script = """
            (() => {
                try {
                    return localStorage.getItem('last-wid-md') || localStorage.getItem('last-wid');
                } catch (e) {
                    return null;
                }
            })();
            """
            guard let result = await evalString(script, in: webView) else {
                return nil
            }
            let cleaned = result.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            let beforeAt = cleaned.split(separator: "@").first.map(String.init) ?? cleaned
            let beforeColon = beforeAt.split(separator: ":").first.map(String.init) ?? beforeAt
            let digits = beforeColon.filter(\.isNumber)
            return digits.isEmpty ? nil : "+\(digits)"

        case .telegram:
            let script = """
            (() => {
                try {
                    const accRaw = localStorage.getItem('account1');
                    if (accRaw) {
                        const acc = JSON.parse(accRaw);
                        if (acc && typeof acc.username === 'string' && acc.username.trim()) {
                            const u = acc.username.trim();
                            return u.startsWith('@') ? u : '@' + u;
                        }
                        if (acc && acc.phone) {
                            const digits = String(acc.phone).replace(/\\D/g, '');
                            if (digits) return '+' + digits;
                        }
                        if (acc && acc.userId) {
                            return 'id:' + String(acc.userId);
                        }
                    }
                    const authRaw = localStorage.getItem('user_auth');
                    if (authRaw) {
                        const auth = JSON.parse(authRaw);
                        if (auth && auth.id) {
                            return 'id:' + String(auth.id);
                        }
                    }
                    return null;
                } catch (e) {
                    return null;
                }
            })();
            """
            guard let result = await evalString(script, in: webView) else {
                return nil
            }
            let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed

        case .facebook:
            if let cUser = cookies.first(where: { $0.name == "c_user" && !$0.value.isEmpty })?.value {
                return "fb:\(cUser)"
            }
            return nil

        case .linkedin:
            let script = """
            (() => {
                try {
                    const alt = document.querySelector('img.global-nav__me-photo')?.alt?.trim();
                    return alt || null;
                } catch (e) {
                    return null;
                }
            })();
            """
            guard let result = await evalString(script, in: webView) else {
                return nil
            }
            let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed

        case .googleChat:
            let script = """
            (() => {
                try {
                    const el = document.querySelector('a[aria-label*="Google Account:" i], [aria-label*="Google Account:" i]');
                    const label = el?.getAttribute('aria-label') || '';
                    const match = label.match(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}/);
                    return match ? match[0] : null;
                } catch (e) {
                    return null;
                }
            })();
            """
            guard let result = await evalString(script, in: webView) else {
                return nil
            }
            let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed

        case .teams:
            let script = """
            (() => {
                try {
                    const candidates = Array.from(document.querySelectorAll('[data-tid="me-control-avatar"], button[aria-label*="@"], [id*="meControl" i], [aria-label*="Account manager" i]'));
                    for (const el of candidates) {
                        const label = (el.getAttribute('aria-label') || el.getAttribute('title') || '').trim();
                        const match = label.match(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}/);
                        if (match) return match[0];
                    }
                    for (let i = 0; i < localStorage.length; i++) {
                        const key = localStorage.key(i) || '';
                        const val = localStorage.getItem(key) || '';
                        if (key.toLowerCase().includes('msal') || val.includes('@')) {
                            try {
                                const parsed = JSON.parse(val);
                                if (parsed && typeof parsed.username === 'string' && parsed.username.includes('@')) {
                                    return parsed.username.trim();
                                }
                            } catch (e) {}
                            const match = val.match(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}/);
                            if (match) return match[0];
                        }
                    }
                    return null;
                } catch (e) {
                    return null;
                }
            })();
            """
            guard let result = await evalString(script, in: webView) else {
                return nil
            }
            let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed

        case .slack:
            let script = """
            (() => {
                try {
                    const raw = localStorage.getItem('localConfig_v2');
                    if (!raw) return null;
                    const cfg = JSON.parse(raw);
                    if (cfg && cfg.teams) {
                        for (const team of Object.values(cfg.teams)) {
                            if (team && team.name) return team.name;
                        }
                    }
                    return null;
                } catch (e) {
                    return null;
                }
            })();
            """
            guard let result = await evalString(script, in: webView) else {
                return nil
            }
            let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed

        case .zoom:
            let script = """
            (() => {
                try {
                    const candidates = Array.from(document.querySelectorAll('[class*="avatar" i], button[aria-label], [data-testid*="profile" i]'));
                    for (const el of candidates) {
                        const raw = (el.getAttribute('aria-label') || el.getAttribute('title') || '').trim();
                        const emailMatch = raw.match(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}/);
                        if (emailMatch) return emailMatch[0];
                    }
                    for (const el of candidates) {
                        const raw = (el.getAttribute('aria-label') || el.getAttribute('title') || '').trim();
                        if (raw && raw.length >= 2 && raw.length <= 64 && !raw.toLowerCase().includes('zoom')) {
                            return raw;
                        }
                    }
                    return null;
                } catch (e) {
                    return null;
                }
            })();
            """
            guard let result = await evalString(script, in: webView) else {
                return nil
            }
            let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed

        default:
            return nil
        }
    }

    @MainActor
    private func evalString(_ js: String, in webView: WKWebView) async -> String? {
        await withCheckedContinuation { cont in
            webView.evaluateJavaScript(js) { result, _ in
                cont.resume(returning: result as? String)
            }
        }
    }

    @MainActor
    private func evalBool(_ js: String, in webView: WKWebView) async -> Bool {
        await withCheckedContinuation { cont in
            webView.evaluateJavaScript(js) { result, _ in
                cont.resume(returning: (result as? Bool) ?? false)
            }
        }
    }

    @MainActor
    private func fetchAllCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { cont in
            dataStore.httpCookieStore.getAllCookies { cookies in
                cont.resume(returning: cookies)
            }
        }
    }
}

@MainActor
private final class WebAuthUIDelegate: NSObject, WKUIDelegate {
    #if os(macOS)
    private var popupWindows: [ObjectIdentifier: NSWindow] = [:]
    var hasOpenPopups: Bool { !popupWindows.isEmpty }
    #else
    private var popupControllers: [ObjectIdentifier: UIViewController] = [:]
    var hasOpenPopups: Bool { !popupControllers.isEmpty }
    #endif

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard navigationAction.targetFrame == nil else { return nil }
        if let targetURL = navigationAction.request.url,
           let host = targetURL.host?.lowercased(),
           host.hasSuffix("slack.com") {
            webView.load(navigationAction.request)
            return nil
        }
        // Return a real child WebView so OAuth keeps window.opener and closes only the child.
        configuration.websiteDataStore = webView.configuration.websiteDataStore
        let popup = WKWebView(frame: CGRect(x: 0, y: 0, width: 600, height: 720), configuration: configuration)
        popup.customUserAgent = webView.customUserAgent
        popup.uiDelegate = self
        let id = ObjectIdentifier(popup)
        #if os(macOS)
        let window = NSWindow(contentRect: popup.frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Sign in"
        window.isReleasedWhenClosed = false
        window.contentView = popup
        window.delegate = self
        popupWindows[id] = window
        window.center()
        webView.window?.addChildWindow(window, ordered: .above)
        window.makeKeyAndOrderFront(nil)
        #else
        guard var presenter = webView.window?.rootViewController else { return nil }
        while let presented = presenter.presentedViewController { presenter = presented }
        let content = UIViewController()
        content.title = "Sign in"
        content.view = popup
        content.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.closePopup(id)
        })
        let controller = UINavigationController(rootViewController: content)
        popupControllers[id] = controller
        presenter.present(controller, animated: true)
        controller.presentationController?.delegate = self
        #endif
        return popup
    }

    var popupWebViews: [WKWebView] {
        #if os(macOS)
        popupWindows.values.compactMap { $0.contentView as? WKWebView }
        #else
        popupControllers.values.compactMap { ($0 as? UINavigationController)?.viewControllers.first?.view as? WKWebView }
        #endif
    }

    func webViewDidClose(_ webView: WKWebView) { closePopup(ObjectIdentifier(webView)) }

    private func closePopup(_ id: ObjectIdentifier) {
        #if os(macOS)
        guard let window = popupWindows.removeValue(forKey: id) else { return }
        window.parent?.removeChildWindow(window)
        window.close()
        #else
        popupControllers.removeValue(forKey: id)?.dismiss(animated: true)
        #endif
    }

    func closePopups() {
        #if os(macOS)
        for id in Array(popupWindows.keys) { closePopup(id) }
        #else
        for id in Array(popupControllers.keys) { closePopup(id) }
        #endif
    }

    #if os(macOS)
    func removeClosedWindow(_ window: NSWindow) {
        if let id = popupWindows.first(where: { $0.value === window })?.key {
            window.parent?.removeChildWindow(window)
            popupWindows.removeValue(forKey: id)
        }
    }
    #else
    func removeDismissedController(_ controller: UIViewController) {
        if let id = popupControllers.first(where: { $0.value === controller })?.key { popupControllers.removeValue(forKey: id) }
    }
    #endif
}

#if os(macOS)
extension WebAuthUIDelegate: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow { removeClosedWindow(window) }
    }
}
#else
extension WebAuthUIDelegate: UIAdaptivePresentationControllerDelegate {
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        removeDismissedController(presentationController.presentedViewController)
    }
}
#endif

@MainActor
private final class WebViewHolder {
    weak var webView: WKWebView?
    let uiDelegate = WebAuthUIDelegate()
    let navigationDelegate = WebAuthNavigationDelegate()
}

/// Opt-in diagnostics for real web sign-in e2e runs. Never logs URLs, field values, or cookies.
@MainActor
private final class WebAuthNavigationDelegate: NSObject, WKNavigationDelegate {
    private let diagnosticsEnabled = CommandLine.arguments.contains("--ui-test-web-signin")
    private let logger = Logger(subsystem: "enotix.MultumChat", category: "WebSignInE2E")

    func observe(_ webView: WKWebView) {
        guard diagnosticsEnabled else { return }
        logger.notice("Web sign-in browser created: persistent=\(webView.configuration.websiteDataStore.isPersistent)")
        Task { @MainActor [weak webView] in
            for delay in [1, 2, 4] {
                try? await Task.sleep(for: .seconds(delay))
                guard let webView else { return }
                await probe(webView)
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard diagnosticsEnabled else { return }
        Task { @MainActor [weak webView] in
            try? await Task.sleep(for: .seconds(2))
            if let webView { await probe(webView) }
        }
    }

    private func probe(_ webView: WKWebView) async {
        let script = """
        JSON.stringify({
            fields: document.querySelectorAll('input:not([type="hidden"]):not([type="submit"]):not([type="button"]):not([type="checkbox"]):not([type="radio"])').length,
            password: !!document.querySelector('input[type="password"]'),
            email: !!document.querySelector('input[type="email"], input[name="identifier"], input[autocomplete="username"]')
        })
        """
        do {
            guard let raw = try await webView.evaluateJavaScript(script) as? String,
                  let data = raw.data(using: .utf8),
                  let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let host = webView.url?.host?.lowercased() ?? ""
            let service = ["google.com", "microsoftonline.com", "live.com", "teams.cloud.microsoft", "linkedin.com", "facebook.com", "zoom.us", "zoom.com"].first {
                host == $0 || host.hasSuffix("." + $0)
            } ?? "other"
            logger.notice("Web sign-in: service=\(service, privacy: .public), persistent=\(webView.configuration.websiteDataStore.isPersistent), fields=\((result["fields"] as? Int) ?? 0), email=\((result["email"] as? Bool) ?? false), password=\((result["password"] as? Bool) ?? false), height=\(webView.bounds.height)")
        } catch {
            logger.notice("Web sign-in DOM probe unavailable: code=\((error as NSError).code)")
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard diagnosticsEnabled else { return }
        logger.notice("Web sign-in navigation failed: code=\((error as NSError).code)")
    }
}

@MainActor
private func makeConfiguredWebView(url: URL, dataStore: WKWebsiteDataStore, holder: WebViewHolder, recoverySession: (any WebAccountRecoverySession)?, bootstrapScript: String?) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = dataStore
    config.applicationNameForUserAgent = "Version/26.2 Safari/605.1.15"
    config.defaultWebpagePreferences.preferredContentMode = .desktop
    if let bootstrapScript {
        config.userContentController.addUserScript(WKUserScript(source: bootstrapScript,
            injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
    }
    recoverySession?.configure(config)

    let webView = WKWebView(frame: .zero, configuration: config)
    #if os(macOS)
    webView.setAccessibilityIdentifier("webAuthBrowser")
    #else
    webView.accessibilityIdentifier = "webAuthBrowser"
    #endif
    webView.customUserAgent = desktopSafariUserAgent
    webView.uiDelegate = holder.uiDelegate
    webView.navigationDelegate = holder.navigationDelegate
    holder.webView = webView
    recoverySession?.attach(webView)

    var request = URLRequest(url: url)
    request.setValue(desktopSafariUserAgent, forHTTPHeaderField: "User-Agent")
    webView.load(request)
    holder.navigationDelegate.observe(webView)
    return webView
}

#if os(macOS)
private struct IsolatedWebView: NSViewRepresentable {
    let url: URL
    let dataStore: WKWebsiteDataStore
    let holder: WebViewHolder
    let recoverySession: (any WebAccountRecoverySession)?
    let bootstrapScript: String?

    func makeNSView(context: Context) -> WKWebView {
        makeConfiguredWebView(url: url, dataStore: dataStore, holder: holder, recoverySession: recoverySession, bootstrapScript: bootstrapScript)
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#else
private struct IsolatedWebView: UIViewRepresentable {
    let url: URL
    let dataStore: WKWebsiteDataStore
    let holder: WebViewHolder
    let recoverySession: (any WebAccountRecoverySession)?
    let bootstrapScript: String?

    func makeUIView(context: Context) -> WKWebView {
        makeConfiguredWebView(url: url, dataStore: dataStore, holder: holder, recoverySession: recoverySession, bootstrapScript: bootstrapScript)
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#endif
