import Foundation
import OSLog
import SwiftUI
import WebKit
import MultumCore
import MultumProviders
#if os(macOS)
import AppKit
#else
import UIKit
#endif

private let bridgeSafariUserAgent =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15"

private let webBridgeLogger = Logger(subsystem: "enotix.MultumChat", category: "WebSessionBridge")

public struct WebSyncResult: Sendable {
    public let conversations: [Conversation]
    public let statusNote: String?

    public init(conversations: [Conversation], statusNote: String? = nil) {
        self.conversations = conversations
        self.statusNote = statusNote
    }
}

public struct WebMessagesResult: Sendable {
    public let messages: [Message]
    public let reachedBeginning: Bool
    public let note: String?

    public init(messages: [Message], reachedBeginning: Bool = false, note: String? = nil) {
        self.messages = messages
        self.reachedBeginning = reachedBeginning
        self.note = note
    }
}

#if os(macOS)
public final class NonInteractiveHostView: NSView {
    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = false
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        clipsToBounds = false
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

struct WebBridgeHostView: NSViewRepresentable {
    let bridge: WebSessionBridge

    func makeNSView(context: Context) -> NonInteractiveHostView {
        bridge.hostContainerView
    }

    func updateNSView(_ nsView: NonInteractiveHostView, context: Context) {}
}
#else
public final class NonInteractiveHostView: UIView {
    public override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = false
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        isUserInteractionEnabled = false
        clipsToBounds = false
    }
}

struct WebBridgeHostView: UIViewRepresentable {
    let bridge: WebSessionBridge

    func makeUIView(context: Context) -> NonInteractiveHostView {
        bridge.hostContainerView
    }

    func updateUIView(_ uiView: NonInteractiveHostView, context: Context) {}
}
#endif

/// Local on-device WebView bridge for web-only providers (Facebook Messenger,
/// LinkedIn, Microsoft Teams, Zoom Team Chat, and Google Chat) using plain
/// main-queue timers and completion handlers.
@MainActor
public final class WebSessionBridge {
    public let hostContainerView = NonInteractiveHostView(frame: CGRect(x: 0, y: 0, width: 1280, height: 860))
    private var webViews: [UUID: WKWebView] = [:]
    private var activeTimers: [UUID: Timer] = [:]
    private var activeTimerCompletions: [UUID: @MainActor (WebProbeResult) -> Void] = [:]
    private var messageTimers: [UUID: Timer] = [:]
    private var messageTimerCompletions: [UUID: @MainActor (Bool) -> Void] = [:]

    public init() {}

    public func adopt(webView: WKWebView, for accountID: UUID) {
        webView.removeFromSuperview()
        webView.frame = CGRect(x: 0, y: 0, width: 1280, height: 860)
        webViews[accountID] = webView
        if webView.superview !== hostContainerView {
            hostContainerView.addSubview(webView)
        }
    }

    public func evict(accountID: UUID) {
        activeTimers.removeValue(forKey: accountID)?.invalidate()
        if let pending = activeTimerCompletions.removeValue(forKey: accountID) {
            pending(.timeout)
        }
        messageTimers.removeValue(forKey: accountID)?.invalidate()
        if let pendingMsg = messageTimerCompletions.removeValue(forKey: accountID) {
            pendingMsg(false)
        }
        webViews[accountID]?.stopLoading()
        webViews[accountID]?.removeFromSuperview()
        webViews.removeValue(forKey: accountID)
    }

    public func syncConversations(
        account: Account,
        descriptor: ProviderDescriptor,
        cookies: [String: String] = [:],
        completion: @escaping @MainActor (WebSyncResult) -> Void
    ) {
        guard let loginURL = descriptor.webLoginURL else {
            completion(WebSyncResult(conversations: [], statusNote: "\(descriptor.displayName) does not use a web session."))
            return
        }
        guard let spec = Self.domSpec(for: descriptor.id) else {
            completion(WebSyncResult(conversations: [], statusNote: "\(descriptor.displayName) web sync is not configured."))
            return
        }
        let webView = ensureWebView(for: account, url: loginURL, cookies: cookies)
        syncGenericWebConversations(spec: spec, webView: webView, account: account, completion: completion)
    }

    public func syncMessages(
        account: Account,
        conversation: Conversation,
        descriptor: ProviderDescriptor,
        completion: @escaping @MainActor (WebMessagesResult) -> Void
    ) {
        if account.providerID == .bip {
            webBridgeLogger.warning("BiP syncMessages ENTRY conv=\(conversation.title, privacy: .public) remoteID=\(conversation.remoteID, privacy: .public)")
        }
        guard let loginURL = descriptor.webLoginURL,
              let spec = Self.domSpec(for: descriptor.id) else {
            completion(WebMessagesResult(messages: []))
            return
        }
        let webView = ensureWebView(for: account, url: loginURL)
        syncGenericWebMessages(spec: spec, webView: webView, account: account, conversation: conversation) { messages in
            self.completeMessages(WebMessagesResult(messages: messages), spec: spec, webView: webView, completion: completion)
        }
    }

    private func completeMessages(
        _ result: WebMessagesResult,
        spec: WebProviderDOMSpec,
        webView: WKWebView,
        completion: @escaping @MainActor (WebMessagesResult) -> Void
    ) {
        guard let statusJS = spec.messageStatusJS else {
            completion(result)
            return
        }
        webView.evaluateJavaScript(statusJS) { status, _ in
            let note = (status as? String).flatMap { $0.isEmpty ? nil : $0 } ?? result.note
            DispatchQueue.main.async {
                completion(WebMessagesResult(messages: result.messages, reachedBeginning: note == nil && result.reachedBeginning, note: note))
            }
        }
    }

    public func loadOlderMessages(
        account: Account,
        conversation: Conversation,
        descriptor: ProviderDescriptor,
        completion: @escaping @MainActor (WebMessagesResult) -> Void
    ) {
        guard let loginURL = descriptor.webLoginURL,
              let spec = Self.domSpec(for: descriptor.id) else {
            completion(WebMessagesResult(messages: [], reachedBeginning: true))
            return
        }
        let webView = ensureWebView(for: account, url: loginURL)
        loadOlderGenericWebMessages(spec: spec, webView: webView, account: account, conversation: conversation) { result in
            self.completeMessages(result, spec: spec, webView: webView, completion: completion)
        }
    }

    public func sendMessage(
        account: Account,
        conversation: Conversation,
        body: String,
        descriptor: ProviderDescriptor,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard let loginURL = descriptor.webLoginURL,
              let spec = Self.domSpec(for: descriptor.id) else {
            completion(false)
            return
        }
        let webView = ensureWebView(for: account, url: loginURL)
        sendGenericWebMessage(spec: spec, webView: webView, account: account, conversation: conversation, body: body, completion: completion)
    }

    public func sendAttachment(
        account: Account,
        conversation: Conversation,
        descriptor: ProviderDescriptor,
        fileURL: URL,
        caption: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard let loginURL = descriptor.webLoginURL,
              let spec = Self.domSpec(for: descriptor.id) else {
            completion(false)
            return
        }
        let webView = ensureWebView(for: account, url: loginURL)
        sendGenericWebAttachment(
            spec: spec,
            webView: webView,
            account: account,
            conversation: conversation,
            fileURL: fileURL,
            caption: caption,
            completion: completion
        )
    }

    // MARK: - WebView Lifecycle

    private func ensureWebView(for account: Account, url: URL, cookies: [String: String] = [:]) -> WKWebView {
        if let existing = webViews[account.id] {
            if existing.superview !== hostContainerView {
                existing.removeFromSuperview()
                hostContainerView.addSubview(existing)
            }
            if existing.url == nil {
                load(url: url, in: existing)
            }
            return existing
        }

        let config = WKWebViewConfiguration()
        let savedCookies = cookies.isEmpty ? KeychainStore.shared.load(for: account.id).cookies : cookies
        config.websiteDataStore = WebAccountDataStore.saved(accountID: account.id, cookies: savedCookies)
        if account.providerID == .bip {
            let sid = WebAccountDataStore.identifier(accountID: account.id, cookies: savedCookies)
            let snapshot = savedCookies["_bip_web_storage"] ?? ""
            webBridgeLogger.warning("BiP WebSessionBridge storeID=\(sid.uuidString, privacy: .public) persistent=\(config.websiteDataStore.isPersistent, privacy: .public) storageBytes=\(snapshot.count, privacy: .public)")
            if !snapshot.isEmpty,
               let data = snapshot.data(using: .utf8),
               let encoded = String(data: data, encoding: .utf8) {
                let escaped = encoded
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "'", with: "\\'")
                    .replacingOccurrences(of: "\n", with: "\\n")
                    .replacingOccurrences(of: "\r", with: "\\r")
                let restoreJS = """
                (() => {
                    try {
                        const raw = JSON.parse('\(escaped)');
                        if (raw.ls) { for (const [k, v] of Object.entries(raw.ls)) { if (localStorage.getItem(k) == null) localStorage.setItem(k, v); } }
                        if (raw.ss) { for (const [k, v] of Object.entries(raw.ss)) { if (sessionStorage.getItem(k) == null) sessionStorage.setItem(k, v); } }
                    } catch (e) {}
                })();
                """
                let script = WKUserScript(source: restoreJS, injectionTime: .atDocumentStart, forMainFrameOnly: true)
                config.userContentController.addUserScript(script)
            }
        }
        config.applicationNameForUserAgent = "Version/18.3 Safari/605.1.15"
        config.defaultWebpagePreferences.preferredContentMode = .desktop

        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 860), configuration: config)
        webView.customUserAgent = bridgeSafariUserAgent
        webViews[account.id] = webView
        hostContainerView.addSubview(webView)
        load(url: url, in: webView)
        return webView
    }

    private func load(url: URL, in webView: WKWebView) {
        var req = URLRequest(url: url)
        req.setValue(bridgeSafariUserAgent, forHTTPHeaderField: "User-Agent")
        webView.load(req)
    }

    // MARK: - Generic Chat List Probe

    private enum WebProbeResult: String {
        case ready
        case loading
        case needsLogin = "needs_login"
        case timeout
    }

    private func waitForChatList(
        accountID: UUID,
        webView: WKWebView,
        probeJS: String,
        timeoutSeconds: Double = 25,
        completion: @escaping @MainActor (WebProbeResult) -> Void
    ) {
        activeTimers.removeValue(forKey: accountID)?.invalidate()
        if let superseded = activeTimerCompletions.removeValue(forKey: accountID) {
            superseded(.timeout)
        }
        activeTimerCompletions[accountID] = completion

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var sawLoginCount = 0
        var finished = false
        var inFlight = false

        let finish: @MainActor (WebProbeResult) -> Void = { [weak self] result in
            guard !finished else { return }
            finished = true
            self?.activeTimers.removeValue(forKey: accountID)?.invalidate()
            let cb = self?.activeTimerCompletions.removeValue(forKey: accountID)
            cb?(result)
        }

        let timer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak webView] t in
            DispatchQueue.main.async {
                guard !finished else {
                    t.invalidate()
                    return
                }
                guard let webView else {
                    t.invalidate()
                    finish(.timeout)
                    return
                }
                if Date() >= deadline {
                    t.invalidate()
                    let currentURL = webView.url?.absoluteString ?? "nil"
                    let diagJS = """
                    (() => {
                        const frames = Array.from(document.querySelectorAll('iframe')).map(f => {
                            let sameOrigin = false;
                            let counts = '';
                            try {
                                const cd = f.contentDocument || f.contentWindow?.document;
                                if (cd) {
                                    sameOrigin = true;
                                    counts = 'g=' + cd.querySelectorAll('[data-group-id]').length + ',t=' + cd.querySelectorAll('[role="treeitem"]').length + ',l=' + cd.querySelectorAll('[role="listitem"]').length;
                                }
                            } catch (e) { counts = 'err'; }
                            return (f.src || f.id || 'no-src').slice(0, 80) + '(' + (sameOrigin ? counts : 'x-origin') + ')';
                        });
                        const mainCounts = 'g=' + document.querySelectorAll('[data-group-id]').length + ',t=' + document.querySelectorAll('[role="treeitem"]').length + ',l=' + document.querySelectorAll('[role="listitem"]').length;
                        const txt = (document.body?.innerText || '').replace(/\\s+/g, ' ').trim().slice(0, 160);
                        return JSON.stringify({ title: document.title || '', mainCounts, iframes: frames.length, frames, body: txt });
                    })();
                    """
                    webView.evaluateJavaScript(diagJS) { diagResult, diagErr in
                        let diagStr = (diagResult as? String) ?? diagErr?.localizedDescription ?? "none"
                        webBridgeLogger.warning("waitForChatList timed out for account \(accountID.uuidString, privacy: .public) url=\(currentURL, privacy: .public) diag=\(diagStr, privacy: .public)")
                        DispatchQueue.main.async {
                            finish(.timeout)
                        }
                    }
                    return
                }
                guard !inFlight else { return }
                inFlight = true
                webView.evaluateJavaScript(probeJS) { result, error in
                    DispatchQueue.main.async {
                        inFlight = false
                        guard !finished else { return }
                        if let error {
                            webBridgeLogger.debug("probeJS error for \(accountID.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
                        }
                        if let raw = result as? String, let state = WebProbeResult(rawValue: raw) {
                            if state == .ready {
                                t.invalidate()
                                finish(.ready)
                                return
                            }
                            if state == .needsLogin {
                                sawLoginCount += 1
                                if sawLoginCount >= 4 {
                                    t.invalidate()
                                    finish(.needsLogin)
                                    return
                                }
                            } else {
                                sawLoginCount = 0
                            }
                        }
                    }
                }
            }
        }
        activeTimers[accountID] = timer
        timer.fire()
    }

    private func waitForCondition(
        accountID: UUID,
        webView: WKWebView,
        conditionJS: String,
        fallbackJS: String? = nil,
        timeoutSeconds: Double = 5.0,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        messageTimers.removeValue(forKey: accountID)?.invalidate()
        if let superseded = messageTimerCompletions.removeValue(forKey: accountID) {
            superseded(false)
        }
        messageTimerCompletions[accountID] = completion

        var finished = false
        let finish: @MainActor (Bool) -> Void = { [weak self] ok in
            guard !finished else { return }
            finished = true
            self?.messageTimers.removeValue(forKey: accountID)?.invalidate()
            let cb = self?.messageTimerCompletions.removeValue(forKey: accountID)
            cb?(ok)
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var inFlight = false
        let timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak webView] t in
            DispatchQueue.main.async {
                guard !finished else {
                    t.invalidate()
                    return
                }
                guard let webView else {
                    t.invalidate()
                    finish(false)
                    return
                }
                if Date() >= deadline {
                    t.invalidate()
                    if let fallbackJS {
                        webView.evaluateJavaScript(fallbackJS) { fallbackRes, _ in
                            DispatchQueue.main.async {
                                finish((fallbackRes as? Bool) == true)
                            }
                        }
                    } else {
                        finish(false)
                    }
                    return
                }
                guard !inFlight else { return }
                inFlight = true
                webView.evaluateJavaScript(conditionJS) { readyRes, _ in
                    DispatchQueue.main.async {
                        inFlight = false
                        guard !finished else { return }
                        if (readyRes as? Bool) == true {
                            t.invalidate()
                            finish(true)
                        }
                    }
                }
            }
        }
        messageTimers[accountID] = timer
        timer.fire()
    }

    // MARK: - Generic Multi-Provider Web DOM Bridge (Facebook, LinkedIn, Teams, Zoom, Google Chat)

    private struct WebProviderDOMSpec {
        let providerID: ProviderID
        let displayName: String
        let remoteIDPrefix: String
        let probeJS: String
        let extractConversationsJS: String
        let hasMessagesJS: String
        let extractMessagesJS: String
        let scrollOlderJS: String
        let openChatJS: (_ remoteID: String, _ title: String) -> String
        let sendMessageJS: (_ body: String) -> String
        var messageLoadTimeout: Double = 5
        var messageStatusJS: String? = nil
    }

    private func syncGenericWebConversations(
        spec: WebProviderDOMSpec,
        webView: WKWebView,
        account: Account,
        completion: @escaping @MainActor (WebSyncResult) -> Void
    ) {
        waitForChatList(accountID: account.id, webView: webView, probeJS: spec.probeJS, timeoutSeconds: 25) { [weak self, weak webView] probe in
            guard let self, let webView else {
                completion(WebSyncResult(conversations: []))
                return
            }
            switch probe {
            case .needsLogin:
                let note = spec.providerID == .bip
                    ? L("BiP requires QR sign-in (only one active web session is allowed). Open Settings → Accounts to sign in.")
                    : "\(spec.displayName) session for \(account.displayName) requires sign-in (open Settings -> globe icon)."
                completion(WebSyncResult(
                    conversations: [],
                    statusNote: note
                ))
                return
            case .timeout:
                let note = spec.providerID == .bip
                    ? L("Open the BiP app on your phone to sync messages.")
                    : "\(spec.displayName) Web is still loading for \(account.displayName). Use Refresh in Accounts in a moment."
                completion(WebSyncResult(
                    conversations: [],
                    statusNote: note
                ))
                return
            case .loading, .ready:
                break
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                self.extractGenericWebConversations(spec: spec, webView: webView, account: account, remainingRetries: 3, completion: completion)
            }
        }
    }

    private func extractGenericWebConversations(
        spec: WebProviderDOMSpec,
        webView: WKWebView,
        account: Account,
        remainingRetries: Int,
        completion: @escaping @MainActor (WebSyncResult) -> Void
    ) {
        webView.evaluateJavaScript(spec.extractConversationsJS) { [weak self, weak webView] result, error in
            DispatchQueue.main.async {
                if let error {
                    webBridgeLogger.error("\(spec.displayName, privacy: .public) extractConversations JS error: \(error.localizedDescription, privacy: .public)")
                }
                if spec.providerID == .bip {
                    let preview = (result as? String).map { String($0.prefix(300)) } ?? "nil"
                    webBridgeLogger.warning("BiP extractConversations result=\(preview, privacy: .public)")
                    if preview == "[]" || preview == "nil", let webView {
                        let diagJS = """
                        (() => {
                            const inputs = Array.from(document.querySelectorAll('input')).map(i => i.placeholder + '|' + i.type + '|' + (i.parentElement?.className || '')).slice(0, 5);
                            const classes = Array.from(document.querySelectorAll('#root div')).map(d => (d.className || '').toString()).filter(c => c && c.includes('_')).slice(0, 20);
                            return JSON.stringify({ url: location.href, title: document.title, bodyLen: (document.body?.innerText || '').length, inputs, classes: [...new Set(classes)].slice(0, 12) });
                        })();
                        """
                        webView.evaluateJavaScript(diagJS) { diag, _ in
                            if let s = diag as? String {
                                webBridgeLogger.warning("BiP DOM diag: \(s, privacy: .public)")
                            }
                        }
                    }
                }
                guard let jsonString = result as? String,
                      let data = jsonString.data(using: .utf8),
                      let rawItems = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                    if let self, let webView, remainingRetries > 0 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            self.extractGenericWebConversations(spec: spec, webView: webView, account: account, remainingRetries: remainingRetries - 1, completion: completion)
                        }
                        return
                    }
                    completion(WebSyncResult(
                        conversations: [],
                        statusNote: "Could not read \(spec.displayName) chat list yet. Use Refresh in Accounts again."
                    ))
                    return
                }
                let now = Date()
                let convs: [Conversation] = rawItems.enumerated().compactMap { index, dict in
                    guard let title = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !title.isEmpty,
                          title.caseInsensitiveCompare(spec.displayName) != .orderedSame,
                          title.caseInsensitiveCompare(ProviderRegistry.shared.descriptor(for: account.providerID)?.displayName ?? "") != .orderedSame else { return nil }
                    let rawID = (dict["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let preview = (dict["preview"] as? String) ?? ""
                    let unread = (dict["unread"] as? Int) ?? 0
                    let isGroup = (dict["isGroup"] as? Bool) ?? false
                    let timeText = (dict["timeText"] as? String) ?? ""
                    let rawAvatar = (dict["avatarUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let avatarURL = (rawAvatar?.isEmpty == false) ? rawAvatar : nil
                    let parsedTime = Self.parseWebTimestamp(timeText, referenceNow: now)
                        ?? now.addingTimeInterval(TimeInterval(-index * 5))
                    let remoteID = rawID.isEmpty
                        ? "\(spec.remoteIDPrefix):\(title.lowercased())"
                        : "\(spec.remoteIDPrefix):\(rawID)"
                    return Conversation(
                        accountID: account.id,
                        providerID: spec.providerID,
                        remoteID: remoteID,
                        title: title,
                        subtitle: isGroup ? "Group · \(account.displayName)" : account.displayName,
                        isGroup: isGroup,
                        participantNames: [title],
                        unreadCount: unread,
                        lastMessageAt: parsedTime,
                        lastMessagePreview: preview,
                        avatarURL: avatarURL
                    )
                }
                if convs.isEmpty, let self, let webView, remainingRetries > 0 {
                    webBridgeLogger.info("\(spec.displayName, privacy: .public) extracted 0 chats, retrying (\(remainingRetries) left)")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        self.extractGenericWebConversations(spec: spec, webView: webView, account: account, remainingRetries: remainingRetries - 1, completion: completion)
                    }
                    return
                }
                webBridgeLogger.info("\(spec.displayName, privacy: .public) extracted \(convs.count) chats for \(account.displayName, privacy: .public)")
                completion(WebSyncResult(
                    conversations: convs,
                    statusNote: convs.isEmpty ? "No chats found in \(spec.displayName) yet." : nil
                ))
            }
        }
    }

    private func syncGenericWebMessages(
        spec: WebProviderDOMSpec,
        webView: WKWebView,
        account: Account,
        conversation: Conversation,
        completion: @escaping @MainActor ([Message]) -> Void
    ) {
        waitForChatList(accountID: account.id, webView: webView, probeJS: spec.probeJS, timeoutSeconds: 15) { [weak self] probe in
            if spec.providerID == .bip {
                webBridgeLogger.warning("BiP syncMessages probe=\(String(describing: probe), privacy: .public)")
            }
            guard let self, probe == .ready else {
                completion([])
                return
            }
            self.openGenericWebChat(spec: spec, accountID: account.id, webView: webView, conversation: conversation) { opened in
                if spec.providerID == .bip {
                    webBridgeLogger.warning("BiP syncMessages opened=\(opened, privacy: .public)")
                }
                guard opened else {
                    completion([])
                    return
                }
                self.extractGenericWebMessages(spec: spec, webView: webView, account: account, conversation: conversation, completion: completion)
            }
        }
    }

    private func openGenericWebChat(
        spec: WebProviderDOMSpec,
        accountID: UUID,
        webView: WKWebView,
        conversation: Conversation,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        let prefix = "\(spec.remoteIDPrefix):"
        let rawID = conversation.remoteID.hasPrefix(prefix)
            ? String(conversation.remoteID.dropFirst(prefix.count))
            : ""
        let clickJS = spec.openChatJS(rawID, conversation.title)

        webView.evaluateJavaScript(clickJS) { [weak self, weak webView] result, error in
            DispatchQueue.main.async {
                if spec.providerID == .bip {
                    webBridgeLogger.warning("BiP openChatJS result=\(String(describing: result), privacy: .public) error=\(error?.localizedDescription ?? "nil", privacy: .public)")
                }
                guard let self, let webView, (result as? Bool) == true else {
                    completion(false)
                    return
                }
                self.waitForCondition(
                    accountID: accountID,
                    webView: webView,
                    conditionJS: spec.hasMessagesJS,
                    fallbackJS: nil,
                    timeoutSeconds: spec.messageLoadTimeout,
                    completion: { ready in
                        if spec.providerID == .bip {
                            webBridgeLogger.warning("BiP hasMessagesJS ready=\(ready, privacy: .public)")
                        }
                        completion(ready)
                    }
                )
            }
        }
    }

    private func extractGenericWebMessages(
        spec: WebProviderDOMSpec,
        webView: WKWebView,
        account: Account,
        conversation: Conversation,
        completion: @escaping @MainActor ([Message]) -> Void
    ) {
        webView.evaluateJavaScript(spec.extractMessagesJS) { [weak self] result, _ in
            DispatchQueue.main.async {
                guard let self else {
                    completion([])
                    return
                }
                let messages = self.parseExtractedMessages(
                    result: result,
                    providerID: spec.providerID,
                    idPrefix: spec.remoteIDPrefix,
                    account: account,
                    conversation: conversation
                )
                if spec.providerID == .bip && messages.isEmpty {
                    let preview = (result as? String).map { String($0.prefix(200)) } ?? "nil"
                    webBridgeLogger.warning("BiP extractMessages empty (raw=\(preview, privacy: .public))")
                    let diagJS = """
                    (() => {
                        const rightDivs = Array.from(document.querySelectorAll('#root div')).filter(d => {
                            const r = d.getBoundingClientRect();
                            return r.left >= 280 && r.width > 120 && r.height > 20 && (d.innerText || '').trim().length > 10;
                        });
                        const classes = [...new Set(rightDivs.map(d => (d.className || '').toString()).filter(c => c.length > 0))].slice(0, 15);
                        const sample = rightDivs.slice(0, 3).map(d => (d.className || '') + '::' + (d.innerText || '').trim().slice(0, 60));
                        return JSON.stringify({ count: rightDivs.length, classes, sample });
                    })();
                    """
                    webView.evaluateJavaScript(diagJS) { diag, _ in
                        if let s = diag as? String {
                            webBridgeLogger.warning("BiP msg pane diag: \(s, privacy: .public)")
                        }
                    }
                }
                completion(messages)
            }
        }
    }

    private func loadOlderGenericWebMessages(
        spec: WebProviderDOMSpec,
        webView: WKWebView,
        account: Account,
        conversation: Conversation,
        completion: @escaping @MainActor (WebMessagesResult) -> Void
    ) {
        let snapshotJS = """
        (() => {
            \(Self.jsTextHelper)
            const items = Array.from(document.querySelectorAll('[role="main"] [role="row"], .msg-s-event-listitem, [data-tid="chat-pane-item"], [data-tid*="message-pane-list-item"], [data-message-id], [class*="message-item"]'));
            const first = items[0];
            const firstKey = first ? (first.id || first.getAttribute('data-message-id') || first.getAttribute('data-testid') || elText(first).slice(0, 60)) : '';
            return JSON.stringify({ count: items.length, firstKey });
        })();
        """

        let performScroll: @MainActor () -> Void = { [weak self, weak webView] in
            guard let self, let webView else {
                completion(WebMessagesResult(messages: []))
                return
            }
            self.scrollAndExtractOlder(
                webView: webView,
                snapshotJS: snapshotJS,
                scrollJS: spec.scrollOlderJS,
                waitSeconds: 1.2,
                extractFn: { [weak self, weak webView] done in
                    guard let self, let webView else {
                        done([])
                        return
                    }
                    self.extractGenericWebMessages(spec: spec, webView: webView, account: account, conversation: conversation, completion: done)
                },
                completion: completion
            )
        }

        waitForChatList(accountID: account.id, webView: webView, probeJS: spec.probeJS, timeoutSeconds: 12) { [weak self] probe in
            guard let self, probe == .ready else {
                completion(WebMessagesResult(messages: []))
                return
            }
            self.openGenericWebChat(spec: spec, accountID: account.id, webView: webView, conversation: conversation) { opened in
                guard opened else {
                    completion(WebMessagesResult(messages: []))
                    return
                }
                performScroll()
            }
        }
    }

    private func sendGenericWebMessage(
        spec: WebProviderDOMSpec,
        webView: WKWebView,
        account: Account,
        conversation: Conversation,
        body: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        waitForChatList(accountID: account.id, webView: webView, probeJS: spec.probeJS, timeoutSeconds: 12) { [weak self] probe in
            guard let self, probe == .ready else {
                completion(false)
                return
            }
            self.openGenericWebChat(spec: spec, accountID: account.id, webView: webView, conversation: conversation) { opened in
                guard opened else {
                    completion(false)
                    return
                }
                webView.evaluateJavaScript(spec.sendMessageJS(body)) { result, _ in
                    DispatchQueue.main.async {
                        completion((result as? Bool) == true)
                    }
                }
            }
        }
    }

    private func sendGenericWebAttachment(
        spec: WebProviderDOMSpec,
        webView: WKWebView,
        account: Account,
        conversation: Conversation,
        fileURL: URL,
        caption: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard let data = try? Data(contentsOf: fileURL), data.count <= 25 * 1024 * 1024 else {
            completion(false)
            return
        }
        let filename = fileURL.lastPathComponent.isEmpty ? "Attachment" : fileURL.lastPathComponent
        let b64 = data.base64EncodedString()
        let filenameJSON = Self.jsStringLiteral(filename)
        let b64JSON = Self.jsStringLiteral(b64)

        waitForChatList(accountID: account.id, webView: webView, probeJS: spec.probeJS, timeoutSeconds: 12) { [weak self] probe in
            guard let self, probe == .ready else {
                completion(false)
                return
            }
            self.openGenericWebChat(spec: spec, accountID: account.id, webView: webView, conversation: conversation) { opened in
                guard opened else {
                    completion(false)
                    return
                }
                let attachJS = """
                (() => {
                    const input = Array.from(document.querySelectorAll('input[type="file"]'))
                        .find(el => !el.disabled) || document.querySelector('input[type="file"]');
                    if (!input) return false;
                    const bin = atob(\(b64JSON));
                    const bytes = new Uint8Array(bin.length);
                    for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
                    const file = new File([bytes], \(filenameJSON));
                    const dt = new DataTransfer();
                    dt.items.add(file);
                    input.files = dt.files;
                    input.dispatchEvent(new Event('change', { bubbles: true }));
                    return true;
                })();
                """
                webView.evaluateJavaScript(attachJS) { attachedRes, _ in
                    guard (attachedRes as? Bool) == true else {
                        DispatchQueue.main.async { completion(false) }
                        return
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                        webView.evaluateJavaScript(spec.sendMessageJS(caption.isEmpty ? " " : caption)) { sentRes, _ in
                            DispatchQueue.main.async {
                                if (sentRes as? Bool) == true {
                                    completion(true)
                                } else {
                                    let triggerJS = """
                                    (() => {
                                        const btn = document.querySelector('button[aria-label*="send" i], button[data-tid*="send" i], [role="button"][aria-label*="send" i]');
                                        if (btn) { btn.click(); return true; }
                                        const box = document.querySelector('[contenteditable="true"][role="textbox"], div[contenteditable="true"], textarea');
                                        if (box) {
                                            box.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true }));
                                            return true;
                                        }
                                        return false;
                                    })();
                                    """
                                    webView.evaluateJavaScript(triggerJS) { r, _ in
                                        DispatchQueue.main.async { completion((r as? Bool) == true) }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Shared Message Parsing & Scroll Helpers

    private func scrollAndExtractOlder(
        webView: WKWebView,
        snapshotJS: String,
        scrollJS: String,
        waitSeconds: Double,
        extractFn: @escaping @MainActor (@escaping @MainActor ([Message]) -> Void) -> Void,
        completion: @escaping @MainActor (WebMessagesResult) -> Void
    ) {
        webView.evaluateJavaScript(snapshotJS) { [weak webView] beforeRes, _ in
            DispatchQueue.main.async {
                guard let webView else {
                    completion(WebMessagesResult(messages: []))
                    return
                }
                let (beforeCount, beforeKey) = Self.parseSnapshot(beforeRes)
                webView.evaluateJavaScript(scrollJS) { _, _ in
                    DispatchQueue.main.asyncAfter(deadline: .now() + waitSeconds) {
                        webView.evaluateJavaScript(snapshotJS) { afterRes, _ in
                            DispatchQueue.main.async {
                                let (afterCount, afterKey) = Self.parseSnapshot(afterRes)
                                extractFn { messages in
                                    let loadedMore = afterCount > beforeCount || (!afterKey.isEmpty && afterKey != beforeKey)
                                    let reachedEnd = !loadedMore
                                    let note = reachedEnd ? "Beginning of synced history on this device." : nil
                                    completion(WebMessagesResult(messages: messages, reachedBeginning: reachedEnd, note: note))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private static func parseSnapshot(_ result: Any?) -> (count: Int, firstKey: String) {
        guard let str = result as? String,
              let data = str.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (0, "")
        }
        return ((dict["count"] as? Int) ?? 0, (dict["firstKey"] as? String) ?? "")
    }

    private func parseExtractedMessages(
        result: Any?,
        providerID: ProviderID,
        idPrefix: String,
        account: Account,
        conversation: Conversation
    ) -> [Message] {
        guard let jsonString = result as? String,
              let data = jsonString.data(using: .utf8),
              let rawItems = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              !rawItems.isEmpty else {
            return []
        }

        let now = Date()
        let parsedDates: [Date?] = rawItems.map { dict in
            Self.parseWebTimestamp((dict["timeText"] as? String) ?? "", referenceNow: now)
        }
        var resolvedTimestamps = [Date](repeating: now, count: rawItems.count)
        if let lastExplicit = parsedDates.lastIndex(where: { $0 != nil }),
           let anchor = parsedDates[lastExplicit] {
            resolvedTimestamps[lastExplicit] = anchor
        }
        for idx in stride(from: rawItems.count - 1, through: 0, by: -1) {
            if let explicit = parsedDates[idx] {
                resolvedTimestamps[idx] = explicit
            } else if idx + 1 < rawItems.count {
                resolvedTimestamps[idx] = resolvedTimestamps[idx + 1].addingTimeInterval(-1)
            }
        }

        return rawItems.enumerated().compactMap { offset, dict in
            let body = ((dict["body"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let isOutgoing = (dict["isOutgoing"] as? Bool) ?? false
            let rawID = ((dict["remoteID"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawSender = ((dict["sender"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawAtts = (dict["attachments"] as? [[String: Any]]) ?? []

            let remoteID = rawID.isEmpty
                ? "\(idPrefix)-msg-\(conversation.remoteID)-\(offset)-\(body.hashValue)"
                : "\(idPrefix)-\(rawID)"

            let attachments = parseAttachments(rawAtts, messageRemoteID: remoteID)
            guard !body.isEmpty || !attachments.isEmpty else { return nil }

            let senderName = isOutgoing
                ? "You"
                : (rawSender.isEmpty ? conversation.title : rawSender)
            let rawStatus = ((dict["deliveryStatus"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let deliveryStatus = MessageDeliveryStatus(rawValue: rawStatus) ?? (isOutgoing ? .sent : .read)
            let rawReplySender = ((dict["replyToSender"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawReplyPreview = ((dict["replyToPreview"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawReactions = (dict["reactions"] as? [[String: Any]]) ?? []
            var reactions: [MessageReaction] = []
            for reactionDict in rawReactions {
                let emoji = ((reactionDict["emoji"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !emoji.isEmpty else { continue }
                let count = max(1, min(20, (reactionDict["count"] as? Int) ?? 1))
                let isFromMe = (reactionDict["isFromMe"] as? Bool) ?? false
                for idx in 0..<count {
                    let mine = idx == 0 && isFromMe
                    reactions.append(MessageReaction(
                        emoji: emoji,
                        senderID: mine ? "me" : "reaction-\(emoji)-\(idx)",
                        senderName: mine ? "You" : "Reaction",
                        isFromMe: mine,
                        timestamp: resolvedTimestamps[offset]
                    ))
                }
            }

            return Message(
                conversationID: conversation.id,
                accountID: account.id,
                providerID: providerID,
                remoteID: remoteID,
                senderID: senderName,
                senderName: senderName,
                body: body,
                timestamp: resolvedTimestamps[offset],
                isOutgoing: isOutgoing,
                deliveryStatus: deliveryStatus,
                replyToSenderName: rawReplySender.isEmpty ? nil : rawReplySender,
                replyToPreview: rawReplyPreview.isEmpty ? nil : rawReplyPreview,
                attachments: attachments,
                reactions: reactions
            )
        }
    }

    private func parseAttachments(_ rawAtts: [[String: Any]], messageRemoteID: String) -> [MessageAttachment] {
        rawAtts.enumerated().map { attIdx, attDict in
            let kind = (attDict["kind"] as? String) ?? "document"
            let filename = (attDict["filename"] as? String) ?? "Attachment"
            let dataURL = (attDict["dataURL"] as? String) ?? ""

            var localPath: String? = nil
            var byteSize: Int64 = 0
            if !dataURL.isEmpty, let imgData = Self.decodeDataURL(dataURL) {
                byteSize = Int64(imgData.count)
                let safeID = "\(messageRemoteID)-\(attIdx)".replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
                localPath = Self.saveAttachmentData(imgData, fileName: "\(safeID).jpg")
            }

            let mimeType = Self.mimeType(forKind: kind, filename: filename)
            return MessageAttachment(
                filename: filename,
                mimeType: mimeType,
                byteSize: byteSize,
                localPath: localPath
            )
        }
    }

    // MARK: - Provider DOM Specs

    private static func domSpec(for providerID: ProviderID) -> WebProviderDOMSpec? {
        switch providerID {
        case .facebook: return facebookSpec
        case .linkedin: return linkedinSpec
        case .teams: return teamsSpec
        case .zoom: return zoomSpec
        case .bip: return bipSpec
        default: return nil
        }
    }

    private static let jsCollectDocsHelper = """
    const collectDocs = (rootDoc = document, out = []) => {
        if (!rootDoc || out.includes(rootDoc)) return out;
        out.push(rootDoc);
        const frames = Array.from(rootDoc.querySelectorAll('iframe'));
        for (const f of frames) {
            try {
                const cdoc = f.contentDocument || f.contentWindow?.document;
                if (cdoc) collectDocs(cdoc, out);
            } catch (e) {}
        }
        return out;
    };
    """

    private static let jsTextHelper = """
    const elText = (el) => ((el?.innerText || el?.textContent || '').trim());
    const extractRowTime = (el, lines) => {
        const timeEl = el.querySelector('time[datetime], time, abbr[title], [data-tid*="timestamp" i], [class*="time" i], [class*="date" i]');
        const attr = (timeEl?.getAttribute('datetime') || timeEl?.getAttribute('title') || '').trim();
        if (attr) return attr;
        const t = elText(timeEl);
        if (t) return t;
        if (lines && lines.length > 1) {
            const match = lines.slice(1).find(l => /^(\\d+[smhdw]|\\d{1,2}:\\d{2}(\\s?[AP]M)?|yesterday)$/i.test(l));
            if (match) return match;
        }
        return '';
    };
    """

    private static let jsFireClickHelper = """
    const fireClick = (el) => {
        if (!el) return;
        el.scrollIntoView({ block: 'center' });
        const rect = el.getBoundingClientRect();
        const cx = rect.left + rect.width / 2;
        const cy = rect.top + rect.height / 2;
        const opts = { bubbles: true, cancelable: true, view: window, clientX: cx, clientY: cy, button: 0, buttons: 1 };
        try { el.dispatchEvent(new PointerEvent('pointerdown', opts)); } catch (e) {}
        el.dispatchEvent(new MouseEvent('mousedown', opts));
        try { el.dispatchEvent(new PointerEvent('pointerup', { ...opts, buttons: 0 })); } catch (e) {}
        el.dispatchEvent(new MouseEvent('mouseup', { ...opts, buttons: 0 }));
        el.dispatchEvent(new MouseEvent('click', { ...opts, buttons: 0 }));
    };
    """

    private static let jsImageToDataURLHelper = """
    const imgToDataURL = (img) => {
        try {
            const src = img.currentSrc || img.src || '';
            if (src.startsWith('data:image/') && src.length < 400000) return src;
            const rect = img.getBoundingClientRect();
            const w = img.naturalWidth || Math.round(rect.width) || 0;
            const h = img.naturalHeight || Math.round(rect.height) || 0;
            if (w < 16 || h < 16) return '';
            const maxDim = 640;
            const scale = Math.min(1, maxDim / Math.max(w, h));
            const canvas = document.createElement('canvas');
            canvas.width = Math.max(1, Math.round(w * scale));
            canvas.height = Math.max(1, Math.round(h * scale));
            const ctx = canvas.getContext('2d');
            if (!ctx) return '';
            ctx.drawImage(img, 0, 0, canvas.width, canvas.height);
            return canvas.toDataURL('image/jpeg', 0.82);
        } catch (e) {
            return '';
        }
    };
    """

    private static let jsScrollUpHelper = """
    const scrollContainerUp = (preferred) => {
        let scroller = preferred;
        if (!scroller || scroller.scrollHeight <= scroller.clientHeight + 20) {
            const candidates = Array.from(document.querySelectorAll('div, main, section, ul')).filter(el => {
                const st = window.getComputedStyle(el);
                return (st.overflowY === 'auto' || st.overflowY === 'scroll') && el.scrollHeight > el.clientHeight + 20 && el.clientHeight > 120;
            });
            candidates.sort((a, b) => b.scrollHeight - a.scrollHeight);
            scroller = candidates[0];
        }
        if (!scroller) return false;
        scroller.scrollTop = Math.min(200, Math.floor(scroller.scrollHeight * 0.25));
        setTimeout(() => {
            scroller.scrollTop = 0;
            scroller.dispatchEvent(new Event('scroll', { bubbles: true }));
            try { scroller.dispatchEvent(new WheelEvent('wheel', { deltaY: -1200, bubbles: true, cancelable: true })); } catch (e) {}
        }, 100);
        return true;
    };
    """

    private static let jsInsertAndSendHelper = """
    const insertTextAndSend = (body, inputSelector, sendSelector) => {
        const box = document.querySelector(inputSelector);
        if (!box) return false;
        box.focus();
        if (box.tagName === 'TEXTAREA' || box.tagName === 'INPUT') {
            box.value = body;
            box.dispatchEvent(new Event('input', { bubbles: true }));
            box.dispatchEvent(new Event('change', { bubbles: true }));
        } else {
            document.execCommand('selectAll', false, null);
            document.execCommand('insertText', false, body);
            box.dispatchEvent(new Event('input', { bubbles: true }));
        }
        setTimeout(() => {
            const btn = document.querySelector(sendSelector);
            if (btn && !btn.disabled) {
                btn.click();
            } else {
                box.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true }));
            }
        }, 120);
        return true;
    };
    """

    private static func makeGenericOpenChatJS(rowSelector: String, idExpr: String, titleExpr: String, remoteID: String, title: String) -> String {
        let escapedID = jsStringLiteral(remoteID)
        let escapedTitle = jsStringLiteral(title)
        return """
        (() => {
            \(jsTextHelper)
            \(jsFireClickHelper)
            const targetId = \(escapedID);
            const targetTitle = \(escapedTitle).trim();
            const normTitle = targetTitle.toLowerCase();
            const rows = Array.from(document.querySelectorAll(\(jsStringLiteral(rowSelector))));
            let matched = null;
            if (targetId) {
                matched = rows.find(row => {
                    const id = String((\(idExpr)) || '').trim();
                    return id === targetId || id.includes(targetId);
                });
            }
            if (!matched) {
                matched = rows.find(row => {
                    const t = String((\(titleExpr)) || '').trim();
                    return t === targetTitle || t.toLowerCase() === normTitle || t.toLowerCase().includes(normTitle);
                });
            }
            if (!matched) return false;
            fireClick(matched);
            return true;
        })();
        """
    }

    private static func makeGenericExtractMessagesJS(rowSelector: String, senderSelector: String, bodySelector: String, outgoingCheck: String = "false") -> String {
        return """
        (() => {
            \(jsTextHelper)
            \(jsImageToDataURLHelper)
            const fileExtRegex = /\\.(pdf|docx?|xlsx?|pptx?|zip|rar|7z|csv|txt|rtf|pages|numbers|key|mp3|ogg|wav|mp4|mov)\\b/i;
            const nodes = Array.from(document.querySelectorAll(\(jsStringLiteral(rowSelector)))).slice(-100);
            const items = [];
            for (const node of nodes) {
                const remoteID = (node.id || node.getAttribute('data-message-id') || node.getAttribute('data-testid') || '').trim();
                const isOutgoing = Boolean(\(outgoingCheck));
                const sender = elText(node.querySelector(\(jsStringLiteral(senderSelector))));
                const bodyEl = node.querySelector(\(jsStringLiteral(bodySelector)));
                let body = elText(bodyEl);
                if (!body && !bodyEl) {
                    const lines = elText(node).split('\\n').map(s => s.trim()).filter(Boolean);
                    body = lines.join('\\n').trim();
                }

                const timeEl = node.querySelector('time[datetime], time, abbr[title], [data-tid*="timestamp" i], [class*="time" i]');
                const timeText = (timeEl?.getAttribute('datetime') || timeEl?.getAttribute('title') || elText(timeEl) || '').trim();

                let deliveryStatus = isOutgoing ? 'sent' : 'read';
                if (isOutgoing) {
                    const statusHints = Array.from(node.querySelectorAll('[aria-label], [title], [data-testid]'))
                        .map(el => (el.getAttribute('aria-label') || el.getAttribute('title') || el.getAttribute('data-testid') || '').toLowerCase())
                        .join(' ');
                    if (/(^|\\b)(seen|read|прочитан|просмотрен)(\\b|$)/i.test(statusHints)) {
                        deliveryStatus = 'read';
                    } else if (/(^|\\b)(delivered|доставлен)(\\b|$)/i.test(statusHints)) {
                        deliveryStatus = 'delivered';
                    }
                }

                const attachments = [];
                const seenFiles = new Set();
                for (const el of Array.from(node.querySelectorAll('a[download], a[href], span, div[title]'))) {
                    const candidate = (el.getAttribute('download') || el.getAttribute('title') || elText(el)).trim();
                    if (candidate && candidate.length <= 160 && !candidate.includes('\\n') && fileExtRegex.test(candidate) && !seenFiles.has(candidate)) {
                        seenFiles.add(candidate);
                        attachments.push({ kind: 'document', filename: candidate, dataURL: '' });
                    }
                }
                if (node.querySelector('audio')) attachments.push({ kind: 'audio', filename: 'Voice Message.ogg', dataURL: '' });
                const hasVideo = Boolean(node.querySelector('video'));
                if (hasVideo) attachments.push({ kind: 'video', filename: 'Video.mp4', dataURL: '' });
                for (const img of Array.from(node.querySelectorAll('img'))) {
                    const src = img.currentSrc || img.src || '';
                    if (!src || src.includes('emoji')) continue;
                    const rect = img.getBoundingClientRect();
                    if (src.startsWith('blob:') || src.startsWith('data:image/') || (rect.width >= 60 && rect.height >= 40)) {
                        attachments.push({ kind: 'image', filename: hasVideo ? 'Video Preview.jpg' : 'Photo.jpg', dataURL: imgToDataURL(img) });
                        break;
                    }
                }
                if (!body && attachments.length === 0) continue;
                items.push({ remoteID, isOutgoing, deliveryStatus, sender, body, timeText, attachments });
            }
            return JSON.stringify(items);
        })();
        """
    }

    private static let facebookSpec = WebProviderDOMSpec(
        providerID: .facebook,
        displayName: "Facebook Messenger",
        remoteIDPrefix: "fb",
        probeJS: """
        (() => {
            \(jsTextHelper)
            if (document.querySelector('input[name="email"], input[name="pass"], [data-testid="royal_login_button"]') || window.location.pathname.includes('login')) {
                return 'needs_login';
            }
            const rows = Array.from(document.querySelectorAll('a[href*="/t/"], [role="grid"] [role="row"]'));
            if (rows.some(r => elText(r).length > 0)) {
                return 'ready';
            }
            return 'loading';
        })();
        """,
        extractConversationsJS: """
        (() => {
            \(jsTextHelper)
            const rows = Array.from(document.querySelectorAll('a[href*="/t/"], [role="grid"] [role="row"]'));
            const items = [];
            const seen = new Set();
            for (const row of rows) {
                const anchor = row.matches('a[href*="/t/"]') ? row : row.querySelector('a[href*="/t/"]');
                const href = anchor?.getAttribute('href') || '';
                const m = href.match(/\\/t\\/([^/?#]+)/);
                const id = m ? m[1] : '';
                if (!id) continue;
                const lines = elText(row).split('\\n').map(s => s.trim()).filter(Boolean);
                const title = (elText(row.querySelector('span[dir="auto"]')) || lines[0] || '').trim();
                if (!title) continue;
                const key = id || title.toLowerCase();
                if (seen.has(key)) continue;
                seen.add(key);
                const preview = lines.slice(1).find(l => !/^\\d+[smhdw]$|^\\d{1,2}:\\d{2}/.test(l)) || '';
                const timeText = extractRowTime(row, lines);
                const unread = row.querySelector('[aria-label*="unread" i]') ? 1 : 0;
                const avatarUrl = (row.querySelector('img[src]')?.src || '');
                items.push({ id, title, preview, unread, isGroup: false, timeText, avatarUrl });
                if (items.length >= 50) break;
            }
            return JSON.stringify(items);
        })();
        """,
        hasMessagesJS: FacebookWebScripts.hasMessagesJS,
        extractMessagesJS: FacebookWebScripts.extractMessagesJS,
        scrollOlderJS: """
        (() => {
            \(jsScrollUpHelper)
            return scrollContainerUp(document.querySelector('[role="main"] [role="grid"], [role="main"]'));
        })();
        """,
        openChatJS: { remoteID, title in
            let threadID = remoteID.hasPrefix("fb:") ? String(remoteID.dropFirst(3)) : remoteID
            let escapedID = jsStringLiteral(threadID)
            let escapedTitle = jsStringLiteral(title)
            return """
            (() => {
                \(jsTextHelper)
                \(jsFireClickHelper)
                const targetId = \(escapedID).trim();
                const normTitle = \(escapedTitle).trim().toLowerCase();
                const rows = Array.from(document.querySelectorAll('a[href*="/t/"], [role="grid"] [role="row"]'));
                let matched = null;
                if (targetId && !targetId.includes(' ')) {
                    matched = rows.find(row => {
                        const anchor = row.matches('a[href*="/t/"]') ? row : row.querySelector('a[href*="/t/"]');
                        const href = anchor?.getAttribute('href') || '';
                        return href.includes('/t/' + targetId);
                    });
                }
                if (!matched && normTitle) {
                    matched = rows.find(row => {
                        const t = (elText(row.querySelector('span[dir="auto"]')) || elText(row).split('\\n')[0] || '').trim().toLowerCase();
                        return t === normTitle || t.includes(normTitle);
                    });
                }
                if (!matched) return false;
                const clickTarget = matched.matches('a[href*="/t/"]') ? matched : (matched.querySelector('a[href*="/t/"]') || matched);
                fireClick(clickTarget);
                return true;
            })();
            """
        },
        sendMessageJS: { body in
            let escaped = jsStringLiteral(body)
            return """
            (() => {
                \(jsInsertAndSendHelper)
                return insertTextAndSend(\(escaped), '[role="main"] [contenteditable="true"], [aria-label="Message"][contenteditable="true"]', '[aria-label*="Press Enter to send" i], [aria-label="Send"]');
            })();
            """
        },
        messageLoadTimeout: 20,
        messageStatusJS: FacebookWebScripts.messageStatusJS
    )

    private static let linkedinSpec = WebProviderDOMSpec(
        providerID: .linkedin,
        displayName: "LinkedIn Messaging",
        remoteIDPrefix: "li",
        probeJS: """
        (() => {
            \(jsTextHelper)
            const path = (window.location.pathname || '').toLowerCase();
            if (document.querySelector('input#username, input#password, form.login__form') || path.includes('/login') || path.includes('/checkpoint')) {
                return 'needs_login';
            }
            const rows = Array.from(document.querySelectorAll('.msg-conversation-listitem, .msg-conversations-container__conversations-list > li'));
            if (rows.some(r => elText(r).length > 0)) {
                return 'ready';
            }
            return 'loading';
        })();
        """,
        extractConversationsJS: """
        (() => {
            \(jsTextHelper)
            const rows = Array.from(document.querySelectorAll('.msg-conversation-listitem, .msg-conversations-container__conversations-list > li'));
            const items = [];
            const seen = new Set();
            for (const row of rows) {
                const href = row.querySelector('a[href*="/messaging/thread/"]')?.getAttribute('href') || '';
                const id = (row.getAttribute('data-control-id') || href.replace(/^.*\\/thread\\//, '').replace(/\\/?$/, '') || '').trim();
                const lines = elText(row).split('\\n').map(s => s.trim()).filter(Boolean);
                const title = (elText(row.querySelector('.msg-conversation-listitem__participant-names')) || lines[0] || '').trim();
                if (!title) continue;
                const key = id || title.toLowerCase();
                if (seen.has(key)) continue;
                seen.add(key);
                const preview = elText(row.querySelector('.msg-conversation-listitem__message-snippet'));
                const timeText = extractRowTime(row, lines);
                let unread = 0;
                const badge = row.querySelector('.notification-badge__count');
                if (badge) {
                    const n = parseInt(elText(badge).replace(/\\D+/g, ''), 10);
                    if (!isNaN(n)) unread = n;
                }
                const avatarUrl = (row.querySelector('img[src]')?.src || '');
                items.push({ id, title, preview, unread, isGroup: false, timeText, avatarUrl });
                if (items.length >= 50) break;
            }
            return JSON.stringify(items);
        })();
        """,
        hasMessagesJS: "Boolean(document.querySelector('.msg-s-message-list, .msg-s-event-listitem'))",
        extractMessagesJS: makeGenericExtractMessagesJS(
            rowSelector: ".msg-s-event-listitem",
            senderSelector: ".msg-s-message-group__name",
            bodySelector: ".msg-s-event-listitem__body"
        ),
        scrollOlderJS: """
        (() => {
            \(jsScrollUpHelper)
            return scrollContainerUp(document.querySelector('.msg-s-message-list__list, .msg-s-message-list'));
        })();
        """,
        openChatJS: { remoteID, title in
            makeGenericOpenChatJS(
                rowSelector: ".msg-conversation-listitem, .msg-conversations-container__conversations-list > li",
                idExpr: "row.getAttribute('data-control-id') || row.querySelector('a[href*=\"/messaging/thread/\"]')?.getAttribute('href') || ''",
                titleExpr: "elText(row.querySelector('.msg-conversation-listitem__participant-names')) || elText(row).split('\\n')[0] || ''",
                remoteID: remoteID,
                title: title
            )
        },
        sendMessageJS: { body in
            let escaped = jsStringLiteral(body)
            return """
            (() => {
                \(jsInsertAndSendHelper)
                return insertTextAndSend(\(escaped), '.msg-form__contenteditable[contenteditable="true"]', 'button.msg-form__send-button');
            })();
            """
        }
    )

    private static let teamsSpec = WebProviderDOMSpec(
        providerID: .teams,
        displayName: "Microsoft Teams",
        remoteIDPrefix: "teams",
        probeJS: """
        (() => {
            \(jsTextHelper)
            const host = (window.location.hostname || '').toLowerCase();
            if (host.includes('login.microsoftonline.com') || host.includes('login.live.com') || document.querySelector('input[type="email"], input[type="password"]')) {
                return 'needs_login';
            }
            const rows = Array.from(document.querySelectorAll('[data-tid*="chat-list-item"], [role="treeitem"], [data-tid="chat-list"] [role="listitem"]'));
            if (rows.some(r => elText(r).length > 0)) {
                return 'ready';
            }
            return 'loading';
        })();
        """,
        extractConversationsJS: """
        (() => {
            \(jsTextHelper)
            const rows = Array.from(document.querySelectorAll('[data-tid*="chat-list-item"], [role="treeitem"], [data-tid="chat-list"] [role="listitem"]'));
            const items = [];
            const seen = new Set();
            for (const row of rows) {
                const id = (row.getAttribute('data-tid') || row.id || '').trim();
                const lines = elText(row).split('\\n').map(s => s.trim()).filter(Boolean);
                const title = (elText(row.querySelector('[data-tid*="title"]')) || lines[0] || '').trim();
                if (!title) continue;
                const key = (id && id !== 'chat-list-item') ? id : title.toLowerCase();
                if (seen.has(key)) continue;
                seen.add(key);
                const preview = (elText(row.querySelector('[data-tid*="preview"]')) || lines[1] || '').trim();
                const timeText = extractRowTime(row, lines);
                const aria = (row.getAttribute('aria-label') || '').toLowerCase();
                const isGroup = aria.includes('group') || aria.includes('meeting') || aria.includes('channel');
                const unread = aria.includes('unread') ? 1 : 0;
                const avatarUrl = (row.querySelector('img[src]')?.src || '');
                items.push({ id: key, title, preview, unread, isGroup, timeText, avatarUrl });
                if (items.length >= 50) break;
            }
            return JSON.stringify(items);
        })();
        """,
        hasMessagesJS: "Boolean(document.querySelector('[data-tid*=\"messageBodyContent\"], [data-tid=\"chat-pane-list\"], [data-tid=\"message-pane-list-runway\"]'))",
        extractMessagesJS: makeGenericExtractMessagesJS(
            rowSelector: "[data-tid=\"chat-pane-item\"], [data-tid*=\"message-pane-list-item\"], [role=\"listitem\"][data-tid*=\"message\"]",
            senderSelector: "[data-tid*=\"message-author-name\"]",
            bodySelector: "[data-tid*=\"messageBodyContent\"]",
            outgoingCheck: "Boolean(node.querySelector('[data-tid*=\"self\"]') || (node.getAttribute('data-tid') || '').includes('self'))"
        ),
        scrollOlderJS: """
        (() => {
            \(jsScrollUpHelper)
            return scrollContainerUp(document.querySelector('[data-tid="message-pane-list-runway"], [data-tid="chat-pane-list"]'));
        })();
        """,
        openChatJS: { remoteID, title in
            makeGenericOpenChatJS(
                rowSelector: "[data-tid*=\"chat-list-item\"], [role=\"treeitem\"], [data-tid=\"chat-list\"] [role=\"listitem\"]",
                idExpr: "row.getAttribute('data-tid') || row.id || ''",
                titleExpr: "elText(row.querySelector('[data-tid*=\"title\"]')) || elText(row).split('\\n')[0] || ''",
                remoteID: remoteID,
                title: title
            )
        },
        sendMessageJS: { body in
            let escaped = jsStringLiteral(body)
            return """
            (() => {
                \(jsInsertAndSendHelper)
                return insertTextAndSend(\(escaped), '[data-tid="ckeditor"][contenteditable="true"], [role="textbox"][contenteditable="true"]', 'button[data-tid="send-message-button"], button[name="send"]');
            })();
            """
        }
    )

    private static let bipSpec = WebProviderDOMSpec(
        providerID: .bip,
        displayName: "BiP",
        remoteIDPrefix: "bip",
        probeJS: """
        (() => {
            if (document.querySelector('[itemtype="ChatListRow"], [data-portal-id="sidebar"], #messages')) {
                return 'ready';
            }
            if (document.querySelector('[class*="_content__qr_"], [class*="_login_"]')) {
                return 'needs_login';
            }
            return 'loading';
        })();
        """,
        extractConversationsJS: """
        (() => {
            \(jsTextHelper)
            const out = [];
            const rows = Array.from(document.querySelectorAll('div[itemtype="ChatListRow"]'));
            for (const el of rows) {
                const jid = (el.getAttribute('data-jid') || '').trim();
                const titleEl = el.querySelector('[class*="_contact__content__header__name_"]');
                const title = elText(titleEl);
                if (!title) continue;
                const timeEl = el.querySelector('[class*="_contact__content__header__time_"]');
                const previewEl = el.querySelector('[class*="_contact__content__body__message__text_"]');
                const extraEl = el.querySelector('[class*="_contact__content__body__extra_"]');
                const img = el.querySelector('img.avatar, img');
                out.push({
                    id: jid || ('bip-' + title),
                    title,
                    preview: elText(previewEl).replace(/\\s+/g, ' ').trim().slice(0, 180),
                    unread: parseInt(elText(extraEl), 10) || 0,
                    isGroup: jid.includes('@conference.'),
                    avatarUrl: img?.src || '',
                    timeText: elText(timeEl)
                });
            }
            return JSON.stringify(out.slice(0, 80));
        })();
        """,
        hasMessagesJS: """
        (() => Boolean(document.querySelector('#messages')))();
        """,
        extractMessagesJS: """
        (() => {
            \(jsTextHelper)
            const out = [];
            const nodes = Array.from(document.querySelectorAll('#messages div[data-id][data-from]'));
            for (const el of nodes) {
                const id = (el.getAttribute('data-id') || '').trim();
                if (!id) continue;
                const isOutgoing = el.getAttribute('data-from') === 'false';
                const textEl = el.querySelector('[class*="_textBubble__card_info__message_content_text_"], [data-lexical-editor="true"]');
                const timeEl = el.querySelector('[class*="_message_status__time_"]');
                const body = elText(textEl);
                if (!body) continue;
                const senderEl = !isOutgoing ? el.querySelector('[class*="_sender_"], [class*="_author_"], [class*="_group_name_"], [class*="_card_title_"], [class*="_member_"]') : null;
                const senderName = isOutgoing ? 'Me' : (elText(senderEl).trim() || '');
                out.push({
                    id,
                    senderName,
                    body,
                    isOutgoing,
                    timeText: elText(timeEl)
                });
            }
            return JSON.stringify(out.slice(-80));
        })();
        """,
        scrollOlderJS: """
        (() => {
            const pane = document.querySelector('#messages');
            if (!pane) return 'no_pane';
            pane.scrollTop = 0;
            return 'ok';
        })();
        """,
        openChatJS: { remoteID, title in
            let safeID = remoteID
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "'", with: "\\'")
            let safeTitle = title
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "'", with: "\\'")
                .replacingOccurrences(of: "\n", with: " ")
            return """
            (() => {
                \(jsTextHelper)
                \(jsFireClickHelper)
                const rows = Array.from(document.querySelectorAll('div[itemtype="ChatListRow"]'));
                const byJid = rows.find(el => (el.getAttribute('data-jid') || '').toLowerCase() === '\(safeID)'.toLowerCase());
                if (byJid) { fireClick(byJid); return true; }
                const target = '\(safeTitle)'.toLowerCase();
                const byTitle = rows.find(el => elText(el.querySelector('[class*="_contact__content__header__name_"]')).toLowerCase().includes(target));
                if (byTitle) { fireClick(byTitle); return true; }
                return false;
            })();
            """
        },
        sendMessageJS: { body in
            let safe = body
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "'", with: "\\'")
                .replacingOccurrences(of: "\n", with: "\\n")
            return """
            (() => {
                const container = document.querySelector('[class*="_editor_container_"]') || document;
                const input = container.querySelector('[contenteditable="true"], textarea');
                if (!input) return 'no_input';
                input.focus();
                if (input.isContentEditable) {
                    document.execCommand('insertText', false, '\(safe)');
                } else {
                    input.value = '\(safe)';
                    input.dispatchEvent(new Event('input', { bubbles: true }));
                }
                const ev = new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true });
                input.dispatchEvent(ev);
                return 'sent';
            })();
            """
        },
        messageStatusJS: """
        (() => {
            if (document.querySelector('[class*="_content__qr_"], [class*="_login_"]')) {
                return 'BiP requires QR sign-in (only one active web session is allowed). Open Settings → Accounts to sign in.';
            }
            const body = (document.body?.innerText || '').toLowerCase();
            if (body.includes('не подключен') || body.includes('not connected') || body.includes('bağlı değil')) {
                return 'Open the BiP app on your phone to sync messages.';
            }
            return '';
        })();
        """
    )

    private static let zoomSpec = WebProviderDOMSpec(
        providerID: .zoom,
        displayName: "Zoom Team Chat",
        remoteIDPrefix: "zoom",
        probeJS: """
        (() => {
            \(jsTextHelper)
            const path = (window.location.pathname || '').toLowerCase();
            if (path.includes('signin') || path.includes('login') || document.querySelector('input[type="email"], input[type="password"]')) {
                return 'needs_login';
            }
            const rows = Array.from(document.querySelectorAll('.chat-list-item, [class*="chat-item"], [role="treeitem"], [data-testid*="chat-list"] [role="listitem"], [data-testid*="chat"]'));
            if (rows.some(r => elText(r).length > 0)) {
                return 'ready';
            }
            return 'loading';
        })();
        """,
        extractConversationsJS: """
        (() => {
            \(jsTextHelper)
            const rows = Array.from(document.querySelectorAll('.chat-list-item, [class*="chat-item"], [role="treeitem"], [data-testid*="chat-list"] [role="listitem"]'));
            const items = [];
            const seen = new Set();
            for (const row of rows) {
                const id = (row.getAttribute('data-testid') || row.id || '').trim();
                const lines = elText(row).split('\\n').map(s => s.trim()).filter(Boolean);
                const title = (elText(row.querySelector('[class*="name" i], [class*="title" i]')) || lines[0] || '').trim();
                if (!title) continue;
                const key = id || title.toLowerCase();
                if (seen.has(key)) continue;
                seen.add(key);
                const preview = lines[1] || '';
                const timeText = extractRowTime(row, lines);
                const avatarUrl = (row.querySelector('img[src]')?.src || '');
                items.push({ id, title, preview, unread: 0, isGroup: false, timeText, avatarUrl });
                if (items.length >= 50) break;
            }
            return JSON.stringify(items);
        })();
        """,
        hasMessagesJS: "Boolean(document.querySelector('[class*=\"message-list\"], [class*=\"message-item\"], [data-testid*=\"message\"]'))",
        extractMessagesJS: makeGenericExtractMessagesJS(
            rowSelector: "[class*=\"message-item\"], [data-testid*=\"message-item\"], [role=\"listitem\"][class*=\"msg\"]",
            senderSelector: "[class*=\"sender\" i], [class*=\"author\" i], [class*=\"name\" i]",
            bodySelector: "[class*=\"message-content\" i], [class*=\"text\" i]"
        ),
        scrollOlderJS: """
        (() => {
            \(jsScrollUpHelper)
            return scrollContainerUp(document.querySelector('[class*="message-list"]'));
        })();
        """,
        openChatJS: { remoteID, title in
            makeGenericOpenChatJS(
                rowSelector: ".chat-list-item, [class*=\"chat-item\"], [role=\"treeitem\"], [data-testid*=\"chat-list\"] [role=\"listitem\"]",
                idExpr: "row.getAttribute('data-testid') || row.id || ''",
                titleExpr: "elText(row.querySelector('[class*=\"name\" i], [class*=\"title\" i]')) || elText(row).split('\\n')[0] || ''",
                remoteID: remoteID,
                title: title
            )
        },
        sendMessageJS: { body in
            let escaped = jsStringLiteral(body)
            return """
            (() => {
                \(jsInsertAndSendHelper)
                return insertTextAndSend(\(escaped), '[contenteditable="true"], textarea[class*="chat" i]', 'button[aria-label*="Send" i]');
            })();
            """
        }
    )

    private static func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let encoded = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return encoded
    }

    private static func parseWebTimestamp(_ raw: String, referenceNow now: Date) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = isoFrac.date(from: trimmed) { return d }

        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]
        if let d = isoPlain.date(from: trimmed) { return d }

        if let epoch = Double(trimmed), epoch > 1_000_000_000 {
            let seconds = epoch > 100_000_000_000 ? epoch / 1000.0 : epoch
            return Date(timeIntervalSince1970: seconds)
        }

        let lower = trimmed.lowercased()
        if lower == "now" || lower == "just now" {
            return now
        }
        if lower.hasPrefix("today,") {
            let remainder = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            if !remainder.isEmpty, let d = parseWebTimestamp(remainder, referenceNow: now) {
                return d
            }
            return now
        }
        if lower.hasPrefix("yesterday") {
            return Calendar.current.date(byAdding: .day, value: -1, to: now)
        }

        // Relative short forms like 5m, 2h, 3d, 1w
        if let last = lower.last, let num = Double(lower.dropLast()), num > 0 {
            let multiplier: TimeInterval? = switch last {
            case "s": 1
            case "m": 60
            case "h": 3600
            case "d": 86400
            case "w": 604800
            default: nil
            }
            if let multiplier {
                return now.addingTimeInterval(-num * multiplier)
            }
        }

        let posix = Locale(identifier: "en_US_POSIX")
        let calendar = Calendar.current

        // Time-only formats applied to today
        for timeFmt in ["HH:mm", "H:mm", "h:mm a", "hh:mm a"] {
            let df = DateFormatter()
            df.locale = posix
            df.dateFormat = timeFmt
            if let parsedTime = df.date(from: trimmed) {
                let hm = calendar.dateComponents([.hour, .minute], from: parsedTime)
                var combined = calendar.dateComponents([.year, .month, .day], from: now)
                combined.hour = hm.hour
                combined.minute = hm.minute
                if let candidate = calendar.date(from: combined) {
                    return candidate.timeIntervalSince(now) > 300
                        ? calendar.date(byAdding: .day, value: -1, to: candidate)
                        : candidate
                }
            }
        }

        // Explicit calendar dates
        let fullFormats = [
            "dd/MM/yyyy", "d/M/yyyy", "dd.MM.yyyy", "MM/dd/yyyy", "yyyy-MM-dd",
            "yyyy-MM-dd HH:mm:ss", "MMM d, yyyy, h:mm a", "MMM d, yyyy, HH:mm",
            "MMM d, yyyy", "MMM d, yyyy h:mm a", "MMM d, h:mm a", "MMM d",
            "d MMM yyyy, HH:mm", "d MMM, HH:mm", "d MMM", "d MMM yyyy"
        ]
        for fmt in fullFormats {
            let df = DateFormatter()
            df.locale = posix
            df.dateFormat = fmt
            df.defaultDate = now
            if let d = df.date(from: trimmed) {
                return d
            }
        }

        return nil
    }

    private static func decodeDataURL(_ dataURL: String) -> Data? {
        guard let commaIdx = dataURL.firstIndex(of: ",") else { return nil }
        let base64Part = String(dataURL[dataURL.index(after: commaIdx)...])
        return Data(base64Encoded: base64Part, options: .ignoreUnknownCharacters)
    }

    private static func saveAttachmentData(_ data: Data, fileName: String) -> String? {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let folder = base.appendingPathComponent("MultumChat/Attachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(fileName)
        do {
            try data.write(to: target, options: .atomic)
            return target.path
        } catch {
            return nil
        }
    }

    private static func mimeType(forKind kind: String, filename: String) -> String {
        if kind == "image" { return "image/jpeg" }
        if kind == "audio" { return "audio/ogg" }
        if kind == "video" { return "video/mp4" }
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return "application/pdf"
        case "doc", "docx": return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case "xls", "xlsx", "csv": return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "ppt", "pptx": return "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        case "zip", "rar", "7z": return "application/zip"
        case "txt", "rtf": return "text/plain"
        default: return "application/octet-stream"
        }
    }
}
