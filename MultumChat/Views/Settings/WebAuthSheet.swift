import SwiftUI
import WebKit
import MultumCore
import MultumProviders
#if os(macOS)
import AppKit
#else
import UIKit
#endif

private let desktopSafariUserAgent =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15"

/// Isolated per-account `WKWebView` keyed by `account.id` (`WKWebsiteDataStore(forIdentifier:)`)
/// so multiple accounts of the same web messenger keep independent persistent sessions
/// (cookies, IndexedDB, and localStorage).
struct WebAuthSheet: View {
    @Environment(\.dismiss) private var dismiss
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
        self._recoverySession = State(initialValue: recoverySession)
        self.onCaptureSession = onCaptureSession
        self._dataStore = State(initialValue: WKWebsiteDataStore(forIdentifier: account.id))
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
                if let recoverySession {
                    HStack(alignment: .top, spacing: 10) {
                        if recoverySession.isWorking { ProgressView().controlSize(.small) }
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
                IsolatedWebView(url: recoverySession?.url ?? loginURL, dataStore: dataStore, holder: webViewHolder, recoverySession: recoverySession)
            }
                .navigationTitle(sheetTitle)
                .toolbar {
                    ToolbarItem(placement: .status) {
                        HStack(spacing: 6) {
                            if signInError == nil && !isWaitingForManualCompletion {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Text(statusText)
                                .font(.caption)
                                .foregroundStyle(signInError != nil ? Color.red : Color.secondary)
                        }
                    }
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            Task { await captureAndClose() }
                        }
                        .disabled((recoverySession.map { !$0.isComplete || $0.isWorking } ?? false) || (descriptor.id == .linkedin && !canCompleteLinkedIn) || isValidatingSignIn)
                    }
                }
        }
        .task {
            if recoverySession == nil { await monitorLoginCompletion() }
        }
        .onDisappear { recoverySession?.invalidate(); webViewHolder.uiDelegate.closePopups() }
        #if os(macOS)
        .frame(width: 840, height: 660)
        #endif
    }

    private func monitorLoginCompletion() async {
        while !Task.isCancelled && !didComplete {
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled && !didComplete else { break }

            let state = await checkSignInState()
            guard !isValidatingSignIn, signInError == nil else { continue }
            switch state {
            case .waiting:
                isWaitingForManualCompletion = false
                statusText = "Waiting for sign-in..."
            case .loadingSession:
                isWaitingForManualCompletion = false
                statusText = "Loading chats..."
            case .manualCompletion:
                isWaitingForManualCompletion = true
                statusText = "Signed in. Click Done to connect \(descriptor.displayName)."
                if descriptor.id != .linkedin { return }
            case .authenticated:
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

        switch descriptor.id {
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
            let js = """
            (() => {
                try {
                    const host = (window.location.hostname || '').toLowerCase();
                    if (host.includes('login.microsoftonline.com') || host.includes('login.live.com')) {
                        return 'waiting';
                    }
                    const rows = Array.from(document.querySelectorAll('[data-tid*="chat-list-item"], [role="treeitem"], [data-tid="chat-list"] [role="listitem"]'));
                    if (rows.some(r => (r.innerText || r.textContent || '').trim().length > 0)) {
                        return 'ready';
                    }
                    if ((host.includes('teams.cloud.microsoft') || host.includes('teams.live.com') || host.includes('teams.microsoft.com'))
                        && !document.querySelector('input[type="email"], input[type="password"]')) {
                        return 'loading';
                    }
                    return 'waiting';
                } catch (e) {
                    return 'waiting';
                }
            })();
            """
            return await probeState(js: js, in: webView)

        case .zoom:
            let js = """
            (() => {
                try {
                    const host = (window.location.hostname || '').toLowerCase();
                    const path = (window.location.pathname || '').toLowerCase();
                    if (!host.includes('app.zoom.us') || path.includes('signin') || path.includes('login')) {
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
            let js = """
            (() => {
                try {
                    const host = (window.location.hostname || '').toLowerCase();
                    if (host.includes('accounts.google.com') || (!host.includes('chat.google.com') && !host.includes('mail.google.com'))) {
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
        guard !didComplete, !isValidatingSignIn else { return }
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
        guard !didComplete else { return }
        didComplete = true

        if descriptor.id == .teams, let webView = webViewHolder.webView {
            let tokens = await extractTeamsSessionTokens(in: webView)
            if let skype = tokens.skypeToken, !skype.isEmpty {
                map["_teams_skypetoken"] = skype
            }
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
        }

        let detectedID = await detectAccountIdentifierFromWebView(cookies: cookies)
        let nativeProvider = ProviderRegistry.shared.provider(for: descriptor.id) is any LocalClientProvider
        let liveWebView = nativeProvider ? nil : webViewHolder.webView
        if nativeProvider { webViewHolder.webView?.stopLoading() }
        onCaptureSession(map, detectedID, liveWebView)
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
    private func extractTeamsSessionTokens(
        in webView: WKWebView
    ) async -> (skypeToken: String?, chatsvcURL: String?, userMRI: String?, mtToken: String?, mtURL: String?, graphToken: String?) {
        let jsBody = """
        const readAll = () => {
            const items = [];
            for (const store of [window.localStorage, window.sessionStorage]) {
                if (!store) continue;
                for (let i = 0; i < store.length; i++) {
                    const k = store.key(i) || '';
                    const v = store.getItem(k) || '';
                    items.push([k, v]);
                }
            }
            return items;
        };

        const parseJwt = (jwt) => {
            try {
                const parts = String(jwt || '').split('.');
                if (parts.length < 2) return null;
                return JSON.parse(atob(parts[1].replace(/-/g, '+').replace(/_/g, '/')));
            } catch (e) {
                return null;
            }
        };

        const sleep = (ms) => new Promise(r => setTimeout(r, ms));

        let skypeToken = '';
        let chatsvcUrl = '';
        let userMri = '';
        let mtToken = '';
        let mtPriority = 0;
        let mtUrl = '';
        let graphToken = '';
        let region = '';
        const bearerCandidates = [];

        const considerBearer = (secret, targetHint) => {
            if (typeof secret !== 'string' || secret.length < 40) return;
            const claims = parseJwt(secret) || {};
            const aud = String(claims.aud || '').toLowerCase();
            const tgt = String(targetHint || '').toLowerCase();
            const combined = aud + ' ' + tgt;

            if (combined.includes('graph.microsoft.com') || aud === '00000003-0000-0000-c000-000000000000') {
                if (!graphToken) graphToken = secret;
            }
            if (aud.includes('api.spaces.skype.com') || aud === 'cc15fd57-2c6c-4117-a88c-83b1d56b4bbe') {
                mtToken = secret;
                mtPriority = 3;
                bearerCandidates.push(secret);
            } else if (tgt.includes('api.spaces.skype.com') || tgt.includes('teams.cloud.microsoft')) {
                if (mtPriority < 2) {
                    mtToken = secret;
                    mtPriority = 2;
                }
                bearerCandidates.push(secret);
            } else if (combined.includes('chatsvcagg') || combined.includes('teams.microsoft.com') || combined.includes('ic3')) {
                if (mtPriority < 1) {
                    mtToken = secret;
                    mtPriority = 1;
                }
                bearerCandidates.push(secret);
            }
        };

        const scanObj = (obj) => {
            if (!obj || typeof obj !== 'object') return;
            if (typeof obj.skypeToken === 'string' && obj.skypeToken.length > 20 && !skypeToken) {
                skypeToken = obj.skypeToken;
            }
            if (typeof obj.skypetoken === 'string' && obj.skypetoken.length > 20 && !skypeToken) {
                skypeToken = obj.skypetoken;
            }
            if (obj.tokens && typeof obj.tokens.skypeToken === 'string' && obj.tokens.skypeToken.length > 20 && !skypeToken) {
                skypeToken = obj.tokens.skypeToken;
            }
            if (obj.regionGtms && typeof obj.regionGtms.chatService === 'string' && !chatsvcUrl) {
                chatsvcUrl = obj.regionGtms.chatService;
            }
            if (obj.regionGtms && typeof obj.regionGtms.middleTier === 'string' && !mtUrl) {
                mtUrl = obj.regionGtms.middleTier;
            }
            if (typeof obj.region === 'string' && obj.region.length >= 2 && obj.region.length <= 12 && !region) {
                region = obj.region;
            }
            if (typeof obj.secret === 'string') {
                considerBearer(obj.secret, obj.target);
            }
            if (typeof obj.access_token === 'string') {
                considerBearer(obj.access_token, obj.resource || obj.scope);
            }
            if (typeof obj.mri === 'string' && obj.mri.startsWith('8:') && !userMri) {
                userMri = obj.mri;
            }
        };

        const scanStorageOnce = () => {
            for (const [k, v] of readAll()) {
                const lk = k.toLowerCase();
                if (lk.includes('chatsvc') && v.startsWith('https://') && !chatsvcUrl) {
                    chatsvcUrl = v;
                }
                if (!mtUrl && v.startsWith('https://') && v.includes('/api/mt/')) {
                    mtUrl = v;
                }
                if (v.startsWith('{') || v.startsWith('[')) {
                    try {
                        const parsed = JSON.parse(v);
                        scanObj(parsed);
                        if (parsed && typeof parsed.value === 'object') scanObj(parsed.value);
                    } catch (e) {}
                } else if ((lk.includes('skypetoken') || lk.includes('skype_token')) && v.length > 20 && !skypeToken) {
                    skypeToken = v.replace(/^"|"$/g, '');
                }
            }
        };

        for (let attempt = 0; attempt < 5; attempt++) {
            scanStorageOnce();
            if (skypeToken && (mtPriority >= 3 || graphToken)) break;
            await sleep(250);
        }

        if (!mtToken && bearerCandidates.length > 0) {
            mtToken = bearerCandidates[0];
        }

        const authzUrls = [
            'https://' + (window.location.host || 'teams.cloud.microsoft') + '/api/authsvc/v1.0/authz',
            'https://teams.cloud.microsoft/api/authsvc/v1.0/authz'
        ];

        if (!skypeToken) {
            for (const url of authzUrls) {
                try {
                    const resp = await fetch(url, { method: 'POST', credentials: 'include', headers: { 'Accept': 'application/json' } });
                    if (resp.ok) {
                        const data = await resp.json();
                        scanObj(data);
                        if (skypeToken) break;
                    }
                } catch (e) {}
            }
        }

        if (!skypeToken && bearerCandidates.length > 0) {
            for (const bearer of bearerCandidates) {
                for (const url of authzUrls) {
                    try {
                        const resp = await fetch(url, {
                            method: 'POST',
                            headers: { 'Authorization': 'Bearer ' + bearer, 'Accept': 'application/json' }
                        });
                        if (resp.ok) {
                            const data = await resp.json();
                            scanObj(data);
                            if (skypeToken) break;
                        }
                    } catch (e) {}
                }
                if (skypeToken) break;
            }
        }

        if (!chatsvcUrl && region) {
            chatsvcUrl = 'https://teams.cloud.microsoft/api/chatsvc/' + region + '/v1';
        }
        if (chatsvcUrl && !chatsvcUrl.includes('/v1')) {
            chatsvcUrl = chatsvcUrl.replace(/\\/+$/, '') + '/v1';
        }

        if (!userMri && skypeToken && skypeToken.split('.').length >= 2) {
            try {
                const payload = JSON.parse(atob(skypeToken.split('.')[1].replace(/-/g, '+').replace(/_/g, '/')));
                if (payload && typeof payload.skypeid === 'string') {
                    userMri = payload.skypeid.startsWith('8:') ? payload.skypeid : ('8:' + payload.skypeid);
                }
            } catch (e) {}
        }

        return JSON.stringify({ skypeToken, chatsvcUrl, userMri, mtToken, mtUrl, graphToken });
        """
        guard let raw = await evalAsyncString(jsBody, in: webView),
              let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, nil, nil, nil, nil, nil)
        }
        let skype = (json["skypeToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = (json["chatsvcUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mri = (json["userMri"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mt = (json["mtToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mtURL = (json["mtUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let graph = (json["graphToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (
            skype?.isEmpty == false ? skype : nil,
            url?.isEmpty == false ? url : nil,
            mri?.isEmpty == false ? mri : nil,
            mt?.isEmpty == false ? mt : nil,
            mtURL?.isEmpty == false ? mtURL : nil,
            graph?.isEmpty == false ? graph : nil
        )
    }

    @MainActor
    private func evalAsyncString(_ jsBody: String, in webView: WKWebView) async -> String? {
        try? await webView.callAsyncJavaScript(jsBody, arguments: [:], in: nil, contentWorld: .page) as? String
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
}

@MainActor
private func makeConfiguredWebView(url: URL, dataStore: WKWebsiteDataStore, holder: WebViewHolder, recoverySession: (any WebAccountRecoverySession)?) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = dataStore
    config.applicationNameForUserAgent = "Version/18.3 Safari/605.1.15"
    config.defaultWebpagePreferences.preferredContentMode = .desktop
    recoverySession?.configure(config)

    let webView = WKWebView(frame: .zero, configuration: config)
    webView.customUserAgent = desktopSafariUserAgent
    webView.uiDelegate = holder.uiDelegate
    holder.webView = webView
    recoverySession?.attach(webView)

    var request = URLRequest(url: url)
    request.setValue(desktopSafariUserAgent, forHTTPHeaderField: "User-Agent")
    webView.load(request)
    return webView
}

#if os(macOS)
private struct IsolatedWebView: NSViewRepresentable {
    let url: URL
    let dataStore: WKWebsiteDataStore
    let holder: WebViewHolder
    let recoverySession: (any WebAccountRecoverySession)?

    func makeNSView(context: Context) -> WKWebView {
        makeConfiguredWebView(url: url, dataStore: dataStore, holder: holder, recoverySession: recoverySession)
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#else
private struct IsolatedWebView: UIViewRepresentable {
    let url: URL
    let dataStore: WKWebsiteDataStore
    let holder: WebViewHolder
    let recoverySession: (any WebAccountRecoverySession)?

    func makeUIView(context: Context) -> WKWebView {
        makeConfiguredWebView(url: url, dataStore: dataStore, holder: holder, recoverySession: recoverySession)
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#endif
