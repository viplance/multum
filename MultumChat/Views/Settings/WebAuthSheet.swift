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
        if descriptor.id == .whatsapp {
            guard let webView = webViewHolder.webView else { return .waiting }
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
            if let status = await evalString(js, in: webView) {
                if status == "ready" { return .authenticated }
                if status == "loading" { return .loadingSession }
            }
            return .waiting
        }

        if descriptor.id == .telegram {
            guard let webView = webViewHolder.webView else { return .waiting }
            let js = """
            (() => {
                try {
                    return Boolean(
                        localStorage.getItem('user_auth') ||
                        localStorage.getItem('dc1_auth_key') ||
                        localStorage.getItem('dc2_auth_key') ||
                        localStorage.getItem('dc4_auth_key') ||
                        localStorage.getItem('dc5_auth_key')
                    );
                } catch (e) { return false; }
            })();
            """
            if await evalBool(js, in: webView) {
                return .authenticated
            }
            return .waiting
        }

        if descriptor.id == .facebook || descriptor.id == .linkedin {
            let cookies = await fetchAllCookies()
            if descriptor.id == .facebook, cookies.contains(where: { $0.name == "c_user" && !$0.value.isEmpty }) {
                return .authenticated
            }
            if descriptor.id == .linkedin, cookies.contains(where: { $0.name == "li_at" && !$0.value.isEmpty }) {
                return .authenticated
            }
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

        let detectedID = await detectAccountIdentifierFromWebView()
        let liveWebView = webViewHolder.webView
        onCaptureSession(map, detectedID, liveWebView)
        dismiss()
    }

    @MainActor
    private func detectAccountIdentifierFromWebView() async -> String? {
        guard let webView = webViewHolder.webView else { return nil }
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
