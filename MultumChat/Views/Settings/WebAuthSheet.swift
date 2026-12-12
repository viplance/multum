import SwiftUI
import WebKit
import MultumCore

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
    @State private var didComplete = false

    init(
        account: Account,
        descriptor: ProviderDescriptor,
        loginURL: URL,
        onCaptureSession: @escaping (_ cookies: [String: String], _ detectedIdentifier: String?, _ webView: WKWebView?) -> Void
    ) {
        self.account = account
        self.descriptor = descriptor
        self.loginURL = loginURL
        self.onCaptureSession = onCaptureSession
        self._dataStore = State(initialValue: WKWebsiteDataStore(forIdentifier: account.id))
    }

    private var sheetTitle: String {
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
            IsolatedWebView(url: loginURL, dataStore: dataStore, holder: webViewHolder)
                .navigationTitle(sheetTitle)
                .toolbar {
                    ToolbarItem(placement: .status) {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text(statusText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            Task { await captureAndClose() }
                        }
                    }
                }
        }
        .task {
            await monitorLoginCompletion()
        }
        #if os(macOS)
        .frame(width: 840, height: 660)
        #endif
    }

    private func monitorLoginCompletion() async {
        while !Task.isCancelled && !didComplete {
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled && !didComplete else { break }

            let state = await checkSignInState()
            switch state {
            case .waiting:
                statusText = "Waiting for sign-in..."
            case .loadingSession:
                statusText = "Loading chats..."
            case .authenticated:
                statusText = "Signed in!"
                try? await Task.sleep(for: .milliseconds(450))
                await captureAndClose()
                return
            }
        }
    }

    private enum SignInProbeState {
        case waiting
        case loadingSession
        case authenticated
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
                    const rows = Array.from(document.querySelectorAll('a[href*="/t/"], [role="grid"] [role="row"]'));
                    return rows.some(r => (r.innerText || r.textContent || '').trim().length > 0) ? 'ready' : 'loading';
                } catch (e) {
                    return 'loading';
                }
            })();
            """
            return await probeState(js: js, in: webView)

        case .linkedin:
            let cookies = await fetchAllCookies()
            guard cookies.contains(where: { $0.name == "li_at" && !$0.value.isEmpty }) else {
                return .waiting
            }
            let js = """
            (() => {
                try {
                    const rows = Array.from(document.querySelectorAll('.msg-conversation-listitem, .msg-conversations-container__conversations-list > li'));
                    return rows.some(r => (r.innerText || r.textContent || '').trim().length > 0) ? 'ready' : 'loading';
                } catch (e) {
                    return 'loading';
                }
            })();
            """
            return await probeState(js: js, in: webView)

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
                    if ((host.includes('teams.live.com') || host.includes('teams.microsoft.com'))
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
    private func probeState(js: String, in webView: WKWebView) async -> SignInProbeState {
        if let status = await evalString(js, in: webView) {
            if status == "ready" { return .authenticated }
            if status == "loading" { return .loadingSession }
        }
        return .waiting
    }

    @MainActor
    private func captureAndClose() async {
        guard !didComplete else { return }
        didComplete = true

        let cookies = await fetchAllCookies()
        var map: [String: String] = ["_session_verified": "1"]
        for cookie in cookies {
            map[cookie.name] = cookie.value
        }

        let detectedID = await detectAccountIdentifierFromWebView(cookies: cookies)
        let liveWebView = webViewHolder.webView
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
private final class WebViewHolder {
    weak var webView: WKWebView?
}

@MainActor
private func makeConfiguredWebView(url: URL, dataStore: WKWebsiteDataStore, holder: WebViewHolder) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = dataStore
    config.applicationNameForUserAgent = "Version/18.3 Safari/605.1.15"
    config.defaultWebpagePreferences.preferredContentMode = .desktop

    let webView = WKWebView(frame: .zero, configuration: config)
    webView.customUserAgent = desktopSafariUserAgent
    holder.webView = webView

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

    func makeNSView(context: Context) -> WKWebView {
        makeConfiguredWebView(url: url, dataStore: dataStore, holder: holder)
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#else
private struct IsolatedWebView: UIViewRepresentable {
    let url: URL
    let dataStore: WKWebsiteDataStore
    let holder: WebViewHolder

    func makeUIView(context: Context) -> WKWebView {
        makeConfiguredWebView(url: url, dataStore: dataStore, holder: holder)
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#endif
