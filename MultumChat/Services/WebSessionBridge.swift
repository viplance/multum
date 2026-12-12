import Foundation
import OSLog
import SwiftUI
import WebKit
import MultumCore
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

/// Local on-device WebView bridge using plain main-queue timers and completion
/// handlers (no Swift Concurrency `Task` / `CheckedContinuation` held across
/// WebKit `CFRunLoop` turns).
@MainActor
public final class WebSessionBridge {
    public let hostContainerView = NonInteractiveHostView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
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
        completion: @escaping @MainActor (WebSyncResult) -> Void
    ) {
        guard let loginURL = descriptor.webLoginURL else {
            completion(WebSyncResult(conversations: [], statusNote: "\(descriptor.displayName) does not use a web session."))
            return
        }
        let webView = ensureWebView(for: account, url: loginURL)

        switch descriptor.id {
        case .whatsapp:
            syncWhatsAppConversations(webView: webView, account: account, completion: completion)
        case .telegram:
            syncTelegramConversations(webView: webView, account: account, completion: completion)
        default:
            if let spec = Self.domSpec(for: descriptor.id) {
                syncGenericWebConversations(spec: spec, webView: webView, account: account, completion: completion)
            } else {
                completion(WebSyncResult(conversations: [], statusNote: "\(descriptor.displayName) web sync is not supported yet."))
            }
        }
    }

    public func syncMessages(
        account: Account,
        conversation: Conversation,
        descriptor: ProviderDescriptor,
        completion: @escaping @MainActor ([Message]) -> Void
    ) {
        guard let loginURL = descriptor.webLoginURL else {
            completion([])
            return
        }
        let webView = ensureWebView(for: account, url: loginURL)

        switch descriptor.id {
        case .whatsapp:
            waitForWhatsAppChatList(accountID: account.id, webView: webView, timeoutSeconds: 15) { [weak self] probe in
                guard let self, probe == .ready else {
                    completion([])
                    return
                }
                self.openWhatsAppChat(accountID: account.id, webView: webView, title: conversation.title) { opened in
                    guard opened else {
                        completion([])
                        return
                    }
                    self.extractWhatsAppMessages(webView: webView, account: account, conversation: conversation, completion: completion)
                }
            }
        case .telegram:
            syncTelegramMessages(webView: webView, account: account, conversation: conversation, completion: completion)
        default:
            if let spec = Self.domSpec(for: descriptor.id) {
                syncGenericWebMessages(spec: spec, webView: webView, account: account, conversation: conversation, completion: completion)
            } else {
                completion([])
            }
        }
    }

    public func loadOlderMessages(
        account: Account,
        conversation: Conversation,
        descriptor: ProviderDescriptor,
        completion: @escaping @MainActor (WebMessagesResult) -> Void
    ) {
        guard let loginURL = descriptor.webLoginURL else {
            completion(WebMessagesResult(messages: [], reachedBeginning: true))
            return
        }
        let webView = ensureWebView(for: account, url: loginURL)

        switch descriptor.id {
        case .whatsapp:
            let escapedTitle = Self.jsStringLiteral(conversation.title)
            let isAlreadyOpenJS = """
            (() => {
                const main = document.querySelector('#main');
                if (!main) return false;
                const header = main.querySelector('header');
                if (!header) return false;
                const target = \(escapedTitle).trim().toLowerCase();
                return (header.innerText || '').toLowerCase().includes(target);
            })();
            """

            webView.evaluateJavaScript(isAlreadyOpenJS) { [weak self, weak webView] res, _ in
                DispatchQueue.main.async {
                    guard let self, let webView else {
                        completion(WebMessagesResult(messages: []))
                        return
                    }
                    if (res as? Bool) == true {
                        self.scrollWhatsAppChatUpAndExtract(webView: webView, account: account, conversation: conversation, completion: completion)
                        return
                    }
                    self.waitForWhatsAppChatList(accountID: account.id, webView: webView, timeoutSeconds: 12) { [weak self] probe in
                        guard let self, probe == .ready else {
                            completion(WebMessagesResult(messages: []))
                            return
                        }
                        self.openWhatsAppChat(accountID: account.id, webView: webView, title: conversation.title) { opened in
                            guard opened else {
                                completion(WebMessagesResult(messages: []))
                                return
                            }
                            self.scrollWhatsAppChatUpAndExtract(webView: webView, account: account, conversation: conversation, completion: completion)
                        }
                    }
                }
            }
        case .telegram:
            loadOlderTelegramMessages(webView: webView, account: account, conversation: conversation, completion: completion)
        default:
            if let spec = Self.domSpec(for: descriptor.id) {
                loadOlderGenericWebMessages(spec: spec, webView: webView, account: account, conversation: conversation, completion: completion)
            } else {
                completion(WebMessagesResult(messages: [], reachedBeginning: true))
            }
        }
    }

    public func sendMessage(
        account: Account,
        conversation: Conversation,
        body: String,
        descriptor: ProviderDescriptor,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard let loginURL = descriptor.webLoginURL else {
            completion(false)
            return
        }
        let webView = ensureWebView(for: account, url: loginURL)

        switch descriptor.id {
        case .whatsapp:
            waitForWhatsAppChatList(accountID: account.id, webView: webView, timeoutSeconds: 12) { [weak self] probe in
                guard let self, probe == .ready else {
                    completion(false)
                    return
                }
                self.openWhatsAppChat(accountID: account.id, webView: webView, title: conversation.title) { opened in
                    guard opened else {
                        completion(false)
                        return
                    }
                    self.dispatchWhatsAppSend(webView: webView, body: body, completion: completion)
                }
            }
        case .telegram:
            sendTelegramMessage(webView: webView, account: account, conversation: conversation, body: body, completion: completion)
        default:
            if let spec = Self.domSpec(for: descriptor.id) {
                sendGenericWebMessage(spec: spec, webView: webView, account: account, conversation: conversation, body: body, completion: completion)
            } else {
                completion(false)
            }
        }
    }

    // MARK: - WebView Lifecycle

    private func ensureWebView(for account: Account, url: URL) -> WKWebView {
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
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: account.id)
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
                    webBridgeLogger.warning("waitForChatList timed out for account \(accountID.uuidString, privacy: .public)")
                    finish(.timeout)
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

    // MARK: - WhatsApp Web DOM Bridge

    private func waitForWhatsAppChatList(
        accountID: UUID,
        webView: WKWebView,
        timeoutSeconds: Double = 25,
        completion: @escaping @MainActor (WebProbeResult) -> Void
    ) {
        let probeJS = """
        (() => {
            const pane = document.querySelector('#pane-side');
            if (pane) {
                const titles = pane.querySelectorAll('span[title], [role="listitem"], [role="row"]');
                if (titles.length > 0 || pane.innerText.trim().length > 0) {
                    return 'ready';
                }
            }
            const bodyText = document.body?.innerText || '';
            const hasQR = Boolean(document.querySelector('canvas[aria-label*="Scan" i], [data-ref] canvas'));
            if (hasQR || bodyText.includes('Log into WhatsApp') || bodyText.includes('Link with phone number')) {
                return 'needs_login';
            }
            return 'loading';
        })();
        """
        waitForChatList(accountID: accountID, webView: webView, probeJS: probeJS, timeoutSeconds: timeoutSeconds, completion: completion)
    }

    private func syncWhatsAppConversations(
        webView: WKWebView,
        account: Account,
        completion: @escaping @MainActor (WebSyncResult) -> Void
    ) {
        waitForWhatsAppChatList(accountID: account.id, webView: webView) { [weak self, weak webView] probe in
            guard let self, let webView else {
                completion(WebSyncResult(conversations: []))
                return
            }
            switch probe {
            case .needsLogin:
                completion(WebSyncResult(
                    conversations: [],
                    statusNote: "WhatsApp session for \(account.displayName) requires QR sign-in (open Settings -> globe icon)."
                ))
                return
            case .timeout:
                completion(WebSyncResult(
                    conversations: [],
                    statusNote: "WhatsApp Web is still loading for \(account.displayName). Tap Sync in a moment."
                ))
                return
            case .loading, .ready:
                break
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                self.extractWhatsAppConversations(webView: webView, account: account, completion: completion)
            }
        }
    }

    private func extractWhatsAppConversations(
        webView: WKWebView,
        account: Account,
        completion: @escaping @MainActor (WebSyncResult) -> Void
    ) {
        let extractJS = """
        (() => {
            const pane = document.querySelector('#pane-side');
            if (!pane) return JSON.stringify([]);

            let rows = Array.from(pane.querySelectorAll('[role="listitem"], [role="row"], [data-testid="cell-frame-container"]'));
            if (rows.length === 0) {
                const seenNodes = new Set();
                const derived = [];
                for (const sp of Array.from(pane.querySelectorAll('span[title]'))) {
                    let cur = sp.parentElement;
                    for (let depth = 0; depth < 6 && cur && cur !== pane; depth++) {
                        const rect = cur.getBoundingClientRect();
                        if (rect.height >= 48 && rect.height <= 120 && rect.width > 160) {
                            if (!seenNodes.has(cur)) {
                                seenNodes.add(cur);
                                derived.push(cur);
                            }
                            break;
                        }
                        cur = cur.parentElement;
                    }
                }
                rows = derived;
            }

            const seenTitles = new Set();
            const items = [];
            for (const row of rows) {
                if (row.querySelector('[data-icon*="archived" i], [data-testid*="archived" i]')) continue;
                const titleEl = row.querySelector('span[title]') || row.querySelector('[dir="auto"][title]');
                const lines = (row.innerText || '').split('\\n').map(s => s.trim()).filter(Boolean);
                const title = (titleEl?.getAttribute('title') || titleEl?.innerText || lines[0] || '').trim();
                if (!title || seenTitles.has(title)) continue;

                let preview = '';
                const titleSpans = Array.from(row.querySelectorAll('span[title]'));
                if (titleSpans.length > 1) {
                    preview = (titleSpans[titleSpans.length - 1].getAttribute('title') || titleSpans[titleSpans.length - 1].innerText || '').trim();
                } else if (lines.length >= 2) {
                    const filtered = lines.filter(l => l !== title && !/^\\d{1,2}:\\d{2}/.test(l) && l.toLowerCase() !== 'yesterday');
                    preview = filtered[filtered.length - 1] || lines[lines.length - 1];
                }

                const lowerTitle = title.toLowerCase();
                if (preview === '' && (lowerTitle === 'archived' || lowerTitle === 'в архиве')) continue;

                seenTitles.add(title);

                let unread = 0;
                const unreadBadge = row.querySelector('[aria-label*="unread" i], [data-testid="icon-unread-count"]');
                if (unreadBadge) {
                    const num = parseInt((unreadBadge.innerText || unreadBadge.getAttribute('aria-label') || '').replace(/\\D+/g, ''), 10);
                    if (!isNaN(num)) unread = num;
                }

                const isGroup = Boolean(row.querySelector('[data-icon="default-group"], [data-icon="community-refreshed-32"]'))
                    || preview.includes(': ');

                items.push({ title, preview, unread, isGroup });
            }
            return JSON.stringify(items.slice(0, 50));
        })();
        """

        webView.evaluateJavaScript(extractJS) { result, _ in
            DispatchQueue.main.async {
                guard let jsonString = result as? String,
                      let data = jsonString.data(using: .utf8),
                      let rawItems = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                    completion(WebSyncResult(conversations: [], statusNote: "Could not read WhatsApp chat list yet. Try Sync again."))
                    return
                }

                let now = Date()
                let conversations: [Conversation] = rawItems.enumerated().compactMap { index, dict in
                    guard let title = dict["title"] as? String, !title.isEmpty else { return nil }
                    let preview = (dict["preview"] as? String) ?? ""
                    let unread = (dict["unread"] as? Int) ?? 0
                    let isGroup = (dict["isGroup"] as? Bool) ?? false

                    return Conversation(
                        accountID: account.id,
                        providerID: .whatsapp,
                        remoteID: "wa-web:\(title.lowercased())",
                        title: title,
                        subtitle: isGroup ? "Group · \(account.displayName)" : account.displayName,
                        isGroup: isGroup,
                        participantNames: [title],
                        unreadCount: unread,
                        lastMessageAt: now.addingTimeInterval(TimeInterval(-index * 5)),
                        lastMessagePreview: preview
                    )
                }

                completion(WebSyncResult(
                    conversations: conversations,
                    statusNote: conversations.isEmpty ? "No chats found in WhatsApp Web yet." : nil
                ))
            }
        }
    }

    private func openWhatsAppChat(
        accountID: UUID,
        webView: WKWebView,
        title: String,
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

        let escapedTitleJSON = Self.jsStringLiteral(title)

        let clickJS = """
        (() => {
            const target = \(escapedTitleJSON);
            const normTarget = target.trim().toLowerCase();
            const pane = document.querySelector('#pane-side');
            if (!pane) return false;

            const fireClick = (el) => {
                el.scrollIntoView({ block: 'center' });
                const rect = el.getBoundingClientRect();
                const cx = rect.left + rect.width / 2;
                const cy = rect.top + rect.height / 2;
                const opts = { bubbles: true, cancelable: true, view: window, clientX: cx, clientY: cy, button: 0, buttons: 1 };
                try {
                    el.dispatchEvent(new PointerEvent('pointerdown', opts));
                } catch (e) {}
                el.dispatchEvent(new MouseEvent('mousedown', opts));
                try {
                    el.dispatchEvent(new PointerEvent('pointerup', { ...opts, buttons: 0 }));
                } catch (e) {}
                el.dispatchEvent(new MouseEvent('mouseup', { ...opts, buttons: 0 }));
                el.dispatchEvent(new MouseEvent('click', { ...opts, buttons: 0 }));
            };

            const spans = Array.from(pane.querySelectorAll('span[title], [dir="auto"][title]'));
            let matched = spans.find(sp => (sp.getAttribute('title') || sp.innerText || '').trim() === target);
            if (!matched) {
                matched = spans.find(sp => (sp.getAttribute('title') || sp.innerText || '').trim().toLowerCase() === normTarget);
            }
            if (matched) {
                const rowTarget = matched.closest('[role="listitem"], [role="row"], [data-testid="cell-frame-container"], [tabindex="-1"]');
                fireClick(matched);
                if (rowTarget && rowTarget !== matched) {
                    fireClick(rowTarget);
                }
                return true;
            }
            return false;
        })();
        """

        let checkMainJS = """
        (() => {
            const main = document.querySelector('#main');
            if (!main) return false;
            const msgs = main.querySelectorAll('.message-in, .message-out, [data-id^="true_"], [data-id^="false_"], [data-pre-plain-text]');
            return msgs.length > 0;
        })();
        """

        webView.evaluateJavaScript(clickJS) { [weak self, weak webView] result, _ in
            DispatchQueue.main.async {
                guard let self, let webView, (result as? Bool) == true else {
                    finish(false)
                    return
                }

                let deadline = Date().addingTimeInterval(5.0)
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
                            webView.evaluateJavaScript("Boolean(document.querySelector('#main'))") { mainRes, _ in
                                DispatchQueue.main.async {
                                    finish((mainRes as? Bool) == true)
                                }
                            }
                            return
                        }
                        guard !inFlight else { return }
                        inFlight = true
                        webView.evaluateJavaScript(checkMainJS) { readyRes, _ in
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
                self.messageTimers[accountID] = timer
                timer.fire()
            }
        }
    }

    private func scrollWhatsAppChatUpAndExtract(
        webView: WKWebView,
        account: Account,
        conversation: Conversation,
        completion: @escaping @MainActor (WebMessagesResult) -> Void
    ) {
        let beforeKeyJS = """
        (() => {
            const main = document.querySelector('#main');
            if (!main) return '';
            const nodes = Array.from(main.querySelectorAll('.message-in, .message-out, [data-id^="true_"], [data-id^="false_"]'));
            if (nodes.length === 0) return '';
            const first = nodes[0];
            const idHost = first.hasAttribute('data-id') ? first : (first.closest('[data-id]') || first.querySelector('[data-id]'));
            return idHost?.getAttribute('data-id') || (first.innerText || '').slice(0, 60);
        })();
        """

        let scrollUpJS = """
        (() => {
            const main = document.querySelector('#main');
            if (!main) return false;

            const buttons = Array.from(main.querySelectorAll('button, [role="button"]'));
            for (const btn of buttons) {
                const label = (btn.innerText || btn.getAttribute('aria-label') || '').toLowerCase();
                if (label.includes('older messages') || label.includes('older message') || label.includes('старые сообщения') || label.includes('get older')) {
                    btn.click();
                }
            }

            const candidates = [main, ...Array.from(main.querySelectorAll('div'))].filter(el => {
                const style = window.getComputedStyle(el);
                const overflowY = style.overflowY;
                return (overflowY === 'auto' || overflowY === 'scroll') && el.scrollHeight > el.clientHeight + 20 && el.clientHeight > 120;
            });
            if (candidates.length === 0) return false;
            candidates.sort((a, b) => b.scrollHeight - a.scrollHeight);
            const scroller = candidates[0];
            scroller.scrollTop = Math.min(240, Math.floor(scroller.scrollHeight * 0.25));
            setTimeout(() => {
                scroller.scrollTop = 0;
                scroller.dispatchEvent(new Event('scroll', { bubbles: true }));
                try {
                    scroller.dispatchEvent(new WheelEvent('wheel', { deltaY: -1200, bubbles: true, cancelable: true }));
                } catch (e) {}
            }, 100);
            return true;
        })();
        """

        let checkLimitJS = """
        (() => {
            const main = document.querySelector('#main');
            if (!main) return JSON.stringify({ afterKey: '', phoneOnly: false, encryptedTop: false });
            const nodes = Array.from(main.querySelectorAll('.message-in, .message-out, [data-id^="true_"], [data-id^="false_"]'));
            let afterKey = '';
            if (nodes.length > 0) {
                const first = nodes[0];
                const idHost = first.hasAttribute('data-id') ? first : (first.closest('[data-id]') || first.querySelector('[data-id]'));
                afterKey = idHost?.getAttribute('data-id') || (first.innerText || '').slice(0, 60);
            }
            const txt = (main.innerText || '').toLowerCase();
            const phoneOnly = txt.includes('use whatsapp on your phone') || txt.includes('используйте whatsapp на телефоне');
            const encryptedTop = txt.includes('end-to-end encrypted') || txt.includes('сквозным шифрованием');
            return JSON.stringify({ afterKey, phoneOnly, encryptedTop });
        })();
        """

        webView.evaluateJavaScript(beforeKeyJS) { [weak self, weak webView] beforeRes, _ in
            DispatchQueue.main.async {
                guard let self, let webView else {
                    completion(WebMessagesResult(messages: []))
                    return
                }
                let beforeKey = (beforeRes as? String) ?? ""
                webView.evaluateJavaScript(scrollUpJS) { _, _ in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                        webView.evaluateJavaScript(checkLimitJS) { limitRes, _ in
                            DispatchQueue.main.async {
                                var afterKey = beforeKey
                                var phoneOnly = false
                                var encryptedTop = false
                                if let s = limitRes as? String,
                                   let d = s.data(using: .utf8),
                                   let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                                    afterKey = (obj["afterKey"] as? String) ?? beforeKey
                                    phoneOnly = (obj["phoneOnly"] as? Bool) ?? false
                                    encryptedTop = (obj["encryptedTop"] as? Bool) ?? false
                                }
                                self.extractWhatsAppMessages(webView: webView, account: account, conversation: conversation) { messages in
                                    let loadedOlder = !afterKey.isEmpty && afterKey != beforeKey
                                    let reachedEnd = !loadedOlder || phoneOnly
                                    let note: String?
                                    if phoneOnly {
                                        note = "Older messages are only available on your phone."
                                    } else if !loadedOlder && (encryptedTop || !beforeKey.isEmpty) {
                                        note = "Beginning of synced history on this device."
                                    } else {
                                        note = nil
                                    }
                                    completion(WebMessagesResult(
                                        messages: messages,
                                        reachedBeginning: reachedEnd,
                                        note: note
                                    ))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func extractWhatsAppMessages(
        webView: WKWebView,
        account: Account,
        conversation: Conversation,
        completion: @escaping @MainActor ([Message]) -> Void
    ) {
        let extractJS = """
        (() => {
            const main = document.querySelector('#main');
            if (!main) return JSON.stringify([]);

            let nodes = Array.from(main.querySelectorAll('.message-in, .message-out'));
            if (nodes.length === 0) {
                nodes = Array.from(main.querySelectorAll('[data-id^="true_"], [data-id^="false_"]'));
            }
            if (nodes.length === 0) {
                nodes = Array.from(main.querySelectorAll('[data-pre-plain-text]'));
            }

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

            const fileExtRegex = /\\.(pdf|docx?|xlsx?|pptx?|zip|rar|7z|csv|txt|rtf|pages|numbers|key|mp3|ogg|wav|mp4|mov)\\b/i;
            const docMetaRegex = /\\b(pdf|docx?|xlsx?|pptx?|zip|rar|csv|txt)\\b.*\\b\\d+([.,]\\d+)?\\s?(b|kb|mb|gb|кб|мб|гб)\\b/i;

            const results = [];
            const seenIDs = new Set();
            for (let i = 0; i < nodes.length; i++) {
                const node = nodes[i];
                const idHost = node.hasAttribute('data-id') ? node : (node.closest('[data-id]') || node.querySelector('[data-id]'));
                const dataID = idHost?.getAttribute('data-id') || '';
                if (dataID && seenIDs.has(dataID)) continue;
                if (dataID) seenIDs.add(dataID);

                const isOutgoing = node.classList.contains('message-out')
                    || Boolean(node.querySelector('.message-out'))
                    || dataID.startsWith('true_');

                const textSpans = Array.from(node.querySelectorAll('span.selectable-text, [data-testid="selectable-text"]'));
                let body = textSpans.map(s => s.innerText).join('\\n').trim();
                if (!body) {
                    const copyable = Array.from(node.querySelectorAll('.copyable-text span[dir]'));
                    body = copyable.map(s => s.innerText).join('\\n').trim();
                }

                const attachments = [];
                const seenFiles = new Set();

                // 1. Document attachments
                const docIcon = node.querySelector('[data-icon*="doc" i], [data-icon*="download" i], [data-testid*="document" i], [aria-label*="Download" i], [aria-label*="Скачать" i]');
                const textCandidates = Array.from(node.querySelectorAll('span, div[title], a'));
                for (const el of textCandidates) {
                    const candidate = (el.getAttribute('title') || el.innerText || '').trim();
                    if (!candidate || candidate.length > 160 || candidate.includes('\\n')) continue;
                    if (fileExtRegex.test(candidate) && !seenFiles.has(candidate)) {
                        seenFiles.add(candidate);
                        attachments.push({ kind: 'document', filename: candidate, dataURL: '' });
                    }
                }
                const nodeText = (node.innerText || '').trim();
                if ((docIcon || docMetaRegex.test(nodeText)) && attachments.length === 0) {
                    const docLines = nodeText.split('\\n').map(s => s.trim()).filter(l => l && !/^\\d{1,2}:\\d{2}(\\s?[AP]M)?$/i.test(l));
                    const nameCandidate = docLines[0] || 'Document';
                    if (!seenFiles.has(nameCandidate)) {
                        seenFiles.add(nameCandidate);
                        attachments.push({ kind: 'document', filename: nameCandidate, dataURL: '' });
                    }
                }

                // 2. Voice / Audio notes
                if (node.querySelector('audio, input[type="range"], [data-icon*="audio" i], [data-icon*="ptt" i], [data-testid="audio-play"], [aria-label*="voice" i], [aria-label*="голосов" i]')) {
                    attachments.push({ kind: 'audio', filename: 'Voice Message.ogg', dataURL: '' });
                }

                // 3. Video
                const hasVideo = Boolean(node.querySelector('video, [data-icon*="video" i], [data-icon*="media-play" i], [data-testid="media-play"], [aria-label*="video" i], [aria-label*="видео" i]'));
                if (hasVideo) {
                    attachments.push({ kind: 'video', filename: 'Video.mp4', dataURL: '' });
                }

                // 4. Images / Stickers / Video thumbnails
                const imgs = Array.from(node.querySelectorAll('img'));
                for (const img of imgs) {
                    const src = img.currentSrc || img.src || '';
                    if (!src || src.includes('emoji') || img.classList.contains('emoji')) continue;
                    if (img.closest('[data-testid="avatar"], [data-icon*="default-user"]')) continue;
                    const rect = img.getBoundingClientRect();
                    const isMediaImg = src.startsWith('blob:') || src.startsWith('data:image/') || (rect.width >= 60 && rect.height >= 40) || ((img.naturalWidth || 0) >= 48 && (img.naturalHeight || 0) >= 48);
                    if (isMediaImg) {
                        const dataURL = imgToDataURL(img);
                        attachments.push({ kind: 'image', filename: hasVideo ? 'Video Preview.jpg' : 'Photo.jpg', dataURL });
                        break;
                    }
                }

                if (!attachments.some(a => a.kind === 'image')) {
                    const bgHost = Array.from(node.querySelectorAll('[style*="background-image"]')).find(el => {
                        const bg = el.style?.backgroundImage || '';
                        return bg.includes('blob:') || bg.includes('data:image/');
                    });
                    if (bgHost) {
                        const bg = bgHost.style.backgroundImage || '';
                        const m = bg.match(/url\\(["']?(data:image\\/[^"')]+)["']?\\)/);
                        attachments.push({ kind: 'image', filename: 'Photo.jpg', dataURL: m ? m[1] : '' });
                    }
                }

                // Clean duplicate filename/size text from body when a document attachment was extracted
                if (attachments.some(a => a.kind === 'document') && body) {
                    const docNames = attachments.map(a => a.filename);
                    const cleanedLines = body.split('\\n').filter(line => {
                        const t = line.trim();
                        return t && !docNames.includes(t) && !docMetaRegex.test(t);
                    });
                    body = cleanedLines.join('\\n').trim();
                }

                if (!body && attachments.length === 0) {
                    const lines = nodeText
                        .split('\\n')
                        .map(s => s.trim())
                        .filter(l => l && !/^\\d{1,2}:\\d{2}(\\s?[AP]M)?$/i.test(l));
                    body = lines.join('\\n').trim();
                }

                if (!body && attachments.length === 0) continue;

                const preEl = node.hasAttribute('data-pre-plain-text') ? node : node.querySelector('[data-pre-plain-text]');
                const preText = preEl?.getAttribute('data-pre-plain-text') || '';

                results.push({ dataID, isOutgoing, body, preText, attachments, idx: i });
            }
            return JSON.stringify(results.slice(-250));
        })();
        """

        webView.evaluateJavaScript(extractJS) { result, _ in
            DispatchQueue.main.async {
                guard let jsonString = result as? String,
                      let data = jsonString.data(using: .utf8),
                      let rawItems = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                    completion([])
                    return
                }

                // First pass: parse explicit timestamps from [data-pre-plain-text]
                let parsedDates: [Date?] = rawItems.map { dict in
                    let preText = (dict["preText"] as? String) ?? ""
                    return Self.parseTimestampFromPrePlainText(preText)
                }

                let fallbackEnd = Date()
                var resolvedTimestamps = [Date](repeating: fallbackEnd, count: rawItems.count)
                // Propagate timestamps backward/forward smoothly so media-only messages keep exact order
                if let lastExplicit = parsedDates.lastIndex(where: { $0 != nil }),
                   let anchor = parsedDates[lastExplicit] {
                    resolvedTimestamps[lastExplicit] = anchor
                } else if !rawItems.isEmpty {
                    resolvedTimestamps[rawItems.count - 1] = fallbackEnd
                }
                for idx in stride(from: rawItems.count - 1, through: 0, by: -1) {
                    if let explicit = parsedDates[idx] {
                        resolvedTimestamps[idx] = explicit
                    } else if idx + 1 < rawItems.count {
                        resolvedTimestamps[idx] = resolvedTimestamps[idx + 1].addingTimeInterval(-1)
                    }
                }

                let parsed: [Message] = rawItems.enumerated().compactMap { offset, dict in
                    let body = (dict["body"] as? String) ?? ""
                    let isOutgoing = (dict["isOutgoing"] as? Bool) ?? false
                    let dataID = (dict["dataID"] as? String) ?? ""
                    let preText = (dict["preText"] as? String) ?? ""
                    let rawAtts = (dict["attachments"] as? [[String: Any]]) ?? []

                    let remoteID = dataID.isEmpty
                        ? "wa-msg-\(conversation.remoteID)-\(offset)-\(body.hashValue)"
                        : dataID

                    let attachments: [MessageAttachment] = rawAtts.enumerated().map { attIdx, attDict in
                        let kind = (attDict["kind"] as? String) ?? "document"
                        let filename = (attDict["filename"] as? String) ?? "Attachment"
                        let dataURL = (attDict["dataURL"] as? String) ?? ""

                        var localPath: String? = nil
                        var byteSize: Int64 = 0
                        if !dataURL.isEmpty, let imgData = Self.decodeDataURL(dataURL) {
                            byteSize = Int64(imgData.count)
                            let safeID = "\(remoteID)-\(attIdx)".replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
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

                    guard !body.isEmpty || !attachments.isEmpty else { return nil }

                    let senderName = isOutgoing
                        ? "You"
                        : (Self.parseSenderFromPrePlainText(preText) ?? conversation.title)

                    return Message(
                        conversationID: conversation.id,
                        accountID: account.id,
                        providerID: .whatsapp,
                        remoteID: remoteID,
                        senderID: senderName,
                        senderName: senderName,
                        body: body,
                        timestamp: resolvedTimestamps[offset],
                        isOutgoing: isOutgoing,
                        attachments: attachments
                    )
                }
                completion(parsed)
            }
        }
    }

    private func dispatchWhatsAppSend(
        webView: WKWebView,
        body: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        let escapedBody = Self.jsStringLiteral(body)

        let sendJS = """
        (() => {
            const box = document.querySelector('#main footer [contenteditable="true"], [data-testid="conversation-compose-box-input"]');
            if (!box) return false;
            box.focus();
            document.execCommand('selectAll', false, null);
            document.execCommand('insertText', false, \(escapedBody));
            setTimeout(() => {
                const btn = document.querySelector('#main footer button[aria-label="Send"], [data-testid="send"]');
                if (btn) {
                    btn.click();
                } else {
                    box.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true }));
                }
            }, 120);
            return true;
        })();
        """

        webView.evaluateJavaScript(sendJS) { result, _ in
            DispatchQueue.main.async {
                completion((result as? Bool) == true)
            }
        }
    }

    // MARK: - Telegram Web DOM Bridge

    private static let jsTextHelper = """
    const elText = (el) => ((el?.innerText || el?.textContent || '').trim());
    """

    private static let jsTelegramRowsHelper = """
    const findTelegramRows = () => {
        const seen = new Set();
        const rows = [];
        const addRow = (r) => {
            if (!r || seen.has(r)) return;
            seen.add(r);
            rows.push(r);
        };
        for (const a of Array.from(document.querySelectorAll('a[href^="#"]'))) {
            const href = (a.getAttribute('href') || '').trim();
            if (/^#-?\\d+$/.test(href)) {
                addRow(a.closest('.ListItem, [role="listitem"], li') || a);
            }
        }
        for (const el of Array.from(document.querySelectorAll('.chat-list .ListItem.Chat, .chat-list .ListItem, #LeftColumn-main .ListItem.Chat, .chatlist .chatlist-chat, [data-peer-id]'))) {
            addRow(el);
        }
        return rows;
    };
    """

    private static let telegramProbeJS = """
    (() => {
        \(jsTextHelper)
        \(jsTelegramRowsHelper)
        const hasAuthForm = Boolean(document.querySelector('#auth-qr-form, #auth-phone-number-form, #auth-code-form, #auth-password-form, .auth-form'));
        const rows = findTelegramRows();
        const hasNonEmptyRow = rows.some(row => elText(row).length > 0);
        if (!hasAuthForm && hasNonEmptyRow) return 'ready';
        const hasQR = Boolean(document.querySelector('canvas.qr-canvas, .qr-container canvas, #auth-qr-form canvas'));
        if (hasAuthForm || hasQR) return 'needs_login';
        return 'loading';
    })();
    """

    private func syncTelegramConversations(
        webView: WKWebView,
        account: Account,
        completion: @escaping @MainActor (WebSyncResult) -> Void
    ) {
        waitForChatList(accountID: account.id, webView: webView, probeJS: Self.telegramProbeJS, timeoutSeconds: 25) { [weak self, weak webView] probe in
            guard let self, let webView else {
                completion(WebSyncResult(conversations: []))
                return
            }
            switch probe {
            case .needsLogin:
                completion(WebSyncResult(
                    conversations: [],
                    statusNote: "Telegram session for \(account.displayName) requires sign-in (open Settings -> globe icon)."
                ))
                return
            case .timeout:
                completion(WebSyncResult(
                    conversations: [],
                    statusNote: "Telegram Web is still loading for \(account.displayName). Tap Sync in a moment."
                ))
                return
            case .loading, .ready:
                break
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                self.extractTelegramConversations(webView: webView, account: account, remainingRetries: 3, completion: completion)
            }
        }
    }

    private func extractTelegramConversations(
        webView: WKWebView,
        account: Account,
        remainingRetries: Int,
        completion: @escaping @MainActor (WebSyncResult) -> Void
    ) {
        let extractJS = """
        (() => {
            \(Self.jsTextHelper)
            \(Self.jsTelegramRowsHelper)
            const rows = findTelegramRows();
            const items = [];
            const seen = new Set();
            for (const row of rows) {
                const rawHref = row.matches?.('a[href^="#"]')
                    ? (row.getAttribute('href') || '')
                    : (row.querySelector('a[href^="#"]')?.getAttribute('href') || '');
                const peerFromHref = rawHref.replace(/^#/, '').trim();
                const peerId = (row.dataset?.peerId || row.getAttribute('data-peer-id') || row.querySelector('[data-peer-id]')?.getAttribute('data-peer-id') || peerFromHref || '').trim();
                const titleEl = row.querySelector('h3, .fullName, [class*="fullName"], [class*="title"] h3, [class*="title"], .peer-title, .dialog-title .peer-title');
                const lines = elText(row).split('\\n').map(s => s.trim()).filter(Boolean);
                const title = (elText(titleEl) || lines[0] || '').trim();
                if (!title) continue;

                const dedupKey = peerId || title.toLowerCase();
                if (seen.has(dedupKey)) continue;
                seen.add(dedupKey);

                const previewEl = row.querySelector('.last-message, [class*="last-message"], .subtitle p, [class*="subtitle"], .dialog-subtitle');
                const preview = (elText(previewEl) || lines[1] || '').trim();

                let unread = 0;
                const badge = row.querySelector('.ChatBadge, [class*="Badge"], .unread, .dialog-subtitle-badge');
                if (badge) {
                    const num = parseInt(elText(badge).replace(/\\D+/g, ''), 10);
                    if (!isNaN(num)) unread = num;
                }

                const isGroup = peerId.startsWith('-')
                    || Boolean(row.querySelector('[class*="group" i], [class*="channel" i], .icon-group, .icon-channel'));

                items.push({ peerId, title, preview, unread, isGroup });
                if (items.length >= 60) break;
            }
            return JSON.stringify(items);
        })();
        """

        webView.evaluateJavaScript(extractJS) { [weak self, weak webView] result, error in
            DispatchQueue.main.async {
                if let error {
                    webBridgeLogger.error("Telegram extractConversations JS error: \(error.localizedDescription, privacy: .public)")
                }
                guard let jsonString = result as? String,
                      let data = jsonString.data(using: .utf8),
                      let rawItems = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                    if let self, let webView, remainingRetries > 0 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            self.extractTelegramConversations(webView: webView, account: account, remainingRetries: remainingRetries - 1, completion: completion)
                        }
                        return
                    }
                    completion(WebSyncResult(conversations: [], statusNote: "Could not read Telegram chat list yet. Try Sync again."))
                    return
                }
                let now = Date()
                let convs: [Conversation] = rawItems.enumerated().compactMap { index, dict in
                    guard let title = dict["title"] as? String, !title.isEmpty else { return nil }
                    let peerId = (dict["peerId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let preview = (dict["preview"] as? String) ?? ""
                    let unread = (dict["unread"] as? Int) ?? 0
                    let isGroup = (dict["isGroup"] as? Bool) ?? false
                    let remoteID = peerId.isEmpty ? "tg-web:\(title.lowercased())" : "tg-peer:\(peerId)"
                    return Conversation(
                        accountID: account.id,
                        providerID: .telegram,
                        remoteID: remoteID,
                        title: title,
                        subtitle: isGroup ? "Group · \(account.displayName)" : account.displayName,
                        isGroup: isGroup,
                        participantNames: [title],
                        unreadCount: unread,
                        lastMessageAt: now.addingTimeInterval(TimeInterval(-index * 5)),
                        lastMessagePreview: preview
                    )
                }
                if convs.isEmpty, let self, let webView, remainingRetries > 0 {
                    webBridgeLogger.info("Telegram extracted 0 chats, retrying (\(remainingRetries) left)")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        self.extractTelegramConversations(webView: webView, account: account, remainingRetries: remainingRetries - 1, completion: completion)
                    }
                    return
                }
                webBridgeLogger.info("Telegram extracted \(convs.count) chats for \(account.displayName, privacy: .public)")
                completion(WebSyncResult(
                    conversations: convs,
                    statusNote: convs.isEmpty ? "No chats found in Telegram Web yet." : nil
                ))
            }
        }
    }

    private func syncTelegramMessages(
        webView: WKWebView,
        account: Account,
        conversation: Conversation,
        completion: @escaping @MainActor ([Message]) -> Void
    ) {
        waitForChatList(accountID: account.id, webView: webView, probeJS: Self.telegramProbeJS, timeoutSeconds: 15) { [weak self] probe in
            guard let self, probe == .ready else {
                completion([])
                return
            }
            self.openTelegramChat(accountID: account.id, webView: webView, conversation: conversation) { opened in
                guard opened else {
                    completion([])
                    return
                }
                self.extractTelegramMessages(webView: webView, account: account, conversation: conversation, completion: completion)
            }
        }
    }

    private func openTelegramChat(
        accountID: UUID,
        webView: WKWebView,
        conversation: Conversation,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        let peerId = conversation.remoteID.hasPrefix("tg-peer:")
            ? String(conversation.remoteID.dropFirst("tg-peer:".count))
            : ""
        let escapedPeerID = Self.jsStringLiteral(peerId)
        let escapedTitle = Self.jsStringLiteral(conversation.title)

        let clickJS = """
        (() => {
            \(Self.jsTextHelper)
            \(Self.jsTelegramRowsHelper)
            \(Self.jsFireClickHelper)
            const peerId = \(escapedPeerID);
            const target = \(escapedTitle).trim();
            const normTarget = target.toLowerCase();

            const rows = findTelegramRows();
            let matchedRow = null;
            if (peerId) {
                matchedRow = rows.find(row => {
                    const rowPeer = row.dataset?.peerId || row.getAttribute('data-peer-id') || row.querySelector('[data-peer-id]')?.getAttribute('data-peer-id') || '';
                    if (rowPeer === peerId) return true;
                    if (row.matches?.('a[href="#' + peerId + '"]')) return true;
                    return Boolean(row.querySelector('a[href="#' + peerId + '"]'));
                });
            }
            if (!matchedRow) {
                matchedRow = rows.find(row => {
                    const titleEl = row.querySelector('h3, .fullName, [class*="fullName"], [class*="title"] h3, [class*="title"], .peer-title, .dialog-title .peer-title');
                    const t = elText(titleEl) || elText(row).split('\\n')[0] || '';
                    return t === target || t.toLowerCase() === normTarget;
                });
            }
            if (!matchedRow) return false;
            const clickTarget = matchedRow.querySelector('a.ListItem-button, .ListItem-button, a[href^="#"]') || matchedRow;
            fireClick(clickTarget);
            return true;
        })();
        """

        let hasMessagesJS = """
        (() => document.querySelectorAll('[data-message-id], [id^="message-"], .messages-container .Message, #MiddleColumn .Message, .bubbles-group .bubble').length > 0)();
        """
        let fallbackJS = """
        (() => Boolean(document.querySelector('#MiddleColumn .MessageList, .bubbles-inner, .messages-container, [class*="MessageList"]')))();
        """

        webView.evaluateJavaScript(clickJS) { [weak self, weak webView] result, _ in
            DispatchQueue.main.async {
                guard let self, let webView, (result as? Bool) == true else {
                    completion(false)
                    return
                }
                self.waitForCondition(
                    accountID: accountID,
                    webView: webView,
                    conditionJS: hasMessagesJS,
                    fallbackJS: fallbackJS,
                    timeoutSeconds: 5.0,
                    completion: completion
                )
            }
        }
    }

    private func extractTelegramMessages(
        webView: WKWebView,
        account: Account,
        conversation: Conversation,
        completion: @escaping @MainActor ([Message]) -> Void
    ) {
        let extractJS = """
        (() => {
            \(Self.jsTextHelper)
            \(Self.jsImageToDataURLHelper)
            const fileExtRegex = /\\.(pdf|docx?|xlsx?|pptx?|zip|rar|7z|csv|txt|rtf|pages|numbers|key|mp3|ogg|wav|mp4|mov)\\b/i;

            const extractCleanText = (root) => {
                if (!root) return '';
                let out = '';
                const walk = (node) => {
                    if (node.nodeType === Node.TEXT_NODE) {
                        out += node.textContent || '';
                        return;
                    }
                    if (node.nodeType !== Node.ELEMENT_NODE) return;
                    if (node.matches('.MessageMeta, .time, .Reactions, .message-time')) return;
                    if (node.tagName === 'BR') { out += '\\n'; return; }
                    for (const child of node.childNodes) walk(child);
                    if (node.tagName === 'DIV' || node.tagName === 'P') out += '\\n';
                };
                walk(root);
                return out.replace(/\\n{3,}/g, '\\n\\n').trim();
            };

            const nodes = Array.from(document.querySelectorAll('[data-message-id], [id^="message-"], .messages-container .Message, #MiddleColumn .Message, .bubbles-group .bubble')).slice(-120);
            const items = [];
            const seenMsgIDs = new Set();
            for (const node of nodes) {
                const remoteID = (node.id || node.getAttribute('data-message-id') || node.getAttribute('data-mid') || '').trim();
                if (remoteID && seenMsgIDs.has(remoteID)) continue;
                if (remoteID) seenMsgIDs.add(remoteID);

                const isOutgoing = node.classList.contains('own') || node.classList.contains('is-out');
                const sender = elText(node.querySelector('.message-title-name, .sender-title, .peer-title'));
                const textRoot = node.querySelector('.text-content, [class*="text-content"], .message');
                let body = extractCleanText(textRoot);

                const attachments = [];
                const seenFiles = new Set();
                for (const docEl of Array.from(node.querySelectorAll('.File, .document, .document-container'))) {
                    const nameEl = docEl.querySelector('.file-title, .document-name, .title');
                    const fname = elText(nameEl) || elText(docEl).split('\\n')[0] || 'Document';
                    if (fname && !seenFiles.has(fname)) {
                        seenFiles.add(fname);
                        attachments.push({ kind: 'document', filename: fname, dataURL: '' });
                    }
                }
                if (attachments.length === 0) {
                    for (const el of Array.from(node.querySelectorAll('a, span, div[title]'))) {
                        const candidate = (el.getAttribute('title') || elText(el)).trim();
                        if (candidate && candidate.length <= 160 && !candidate.includes('\\n') && fileExtRegex.test(candidate) && !seenFiles.has(candidate)) {
                            seenFiles.add(candidate);
                            attachments.push({ kind: 'document', filename: candidate, dataURL: '' });
                        }
                    }
                }
                if (node.querySelector('audio, .Audio, .voice-message')) {
                    attachments.push({ kind: 'audio', filename: 'Voice Message.ogg', dataURL: '' });
                }
                const hasVideo = Boolean(node.querySelector('video, .VideoPlayer'));
                if (hasVideo) {
                    attachments.push({ kind: 'video', filename: 'Video.mp4', dataURL: '' });
                }
                for (const img of Array.from(node.querySelectorAll('img.full-media, .media-inner img, .Photo img, .attachment img, img'))) {
                    const src = img.currentSrc || img.src || '';
                    if (!src || src.includes('emoji') || img.classList.contains('emoji')) continue;
                    if (img.closest('.Avatar, .avatar')) continue;
                    const rect = img.getBoundingClientRect();
                    if (src.startsWith('blob:') || src.startsWith('data:image/') || (rect.width >= 48 && rect.height >= 40)) {
                        attachments.push({ kind: 'image', filename: hasVideo ? 'Video Preview.jpg' : 'Photo.jpg', dataURL: imgToDataURL(img) });
                        break;
                    }
                }

                if (!body && attachments.length === 0) continue;
                items.push({ remoteID, isOutgoing, sender, body, attachments });
            }
            return JSON.stringify(items);
        })();
        """

        webView.evaluateJavaScript(extractJS) { [weak self] result, error in
            DispatchQueue.main.async {
                if let error {
                    webBridgeLogger.error("Telegram extractMessages JS error: \(error.localizedDescription, privacy: .public)")
                }
                guard let self else {
                    completion([])
                    return
                }
                let messages = self.parseExtractedMessages(
                    result: result,
                    providerID: .telegram,
                    idPrefix: "tg",
                    account: account,
                    conversation: conversation
                )
                completion(messages)
            }
        }
    }

    private func loadOlderTelegramMessages(
        webView: WKWebView,
        account: Account,
        conversation: Conversation,
        completion: @escaping @MainActor (WebMessagesResult) -> Void
    ) {
        let escapedTitle = Self.jsStringLiteral(conversation.title)
        let isAlreadyOpenJS = """
        (() => {
            \(Self.jsTextHelper)
            const header = document.querySelector('#MiddleColumn .MiddleHeader .fullName, #MiddleColumn .chat-info .peer-title, .chat-info .peer-title, .MiddleHeader h3');
            if (!header) return false;
            const target = \(escapedTitle).trim().toLowerCase();
            return elText(header).toLowerCase().includes(target);
        })();
        """

        let performScroll: @MainActor () -> Void = { [weak self, weak webView] in
            guard let self, let webView else {
                completion(WebMessagesResult(messages: []))
                return
            }
            let snapshotJS = """
            (() => {
                \(Self.jsTextHelper)
                const nodes = Array.from(document.querySelectorAll('[data-message-id], [id^="message-"], .messages-container .Message, #MiddleColumn .Message, .bubbles-group .bubble'));
                const first = nodes[0];
                const firstKey = first ? (first.id || first.getAttribute('data-message-id') || first.getAttribute('data-mid') || elText(first).slice(0, 60)) : '';
                return JSON.stringify({ count: nodes.length, firstKey });
            })();
            """
            let scrollJS = """
            (() => {
                \(Self.jsScrollUpHelper)
                const scroller = document.querySelector('.MessageList, .messages-layout .Transition, .bubbles-inner, #MiddleColumn [class*="MessageList"]');
                return scrollContainerUp(scroller);
            })();
            """

            self.scrollAndExtractOlder(
                webView: webView,
                snapshotJS: snapshotJS,
                scrollJS: scrollJS,
                waitSeconds: 1.2,
                extractFn: { [weak self, weak webView] done in
                    guard let self, let webView else {
                        done([])
                        return
                    }
                    self.extractTelegramMessages(webView: webView, account: account, conversation: conversation, completion: done)
                },
                completion: completion
            )
        }

        webView.evaluateJavaScript(isAlreadyOpenJS) { [weak self, weak webView] res, _ in
            DispatchQueue.main.async {
                guard let self, let webView else {
                    completion(WebMessagesResult(messages: []))
                    return
                }
                if (res as? Bool) == true {
                    performScroll()
                    return
                }
                self.waitForChatList(accountID: account.id, webView: webView, probeJS: Self.telegramProbeJS, timeoutSeconds: 12) { [weak self] probe in
                    guard let self, probe == .ready else {
                        completion(WebMessagesResult(messages: []))
                        return
                    }
                    self.openTelegramChat(accountID: account.id, webView: webView, conversation: conversation) { opened in
                        guard opened else {
                            completion(WebMessagesResult(messages: []))
                            return
                        }
                        performScroll()
                    }
                }
            }
        }
    }

    private func sendTelegramMessage(
        webView: WKWebView,
        account: Account,
        conversation: Conversation,
        body: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        waitForChatList(accountID: account.id, webView: webView, probeJS: Self.telegramProbeJS, timeoutSeconds: 12) { [weak self] probe in
            guard let self, probe == .ready else {
                completion(false)
                return
            }
            self.openTelegramChat(accountID: account.id, webView: webView, conversation: conversation) { opened in
                guard opened else {
                    completion(false)
                    return
                }
                let escapedBody = Self.jsStringLiteral(body)
                let sendJS = """
                (() => {
                    \(Self.jsInsertAndSendHelper)
                    return insertTextAndSend(
                        \(escapedBody),
                        '#editable-message-text, .input-message-input[contenteditable="true"], [contenteditable="true"][aria-label*="Message" i]',
                        'button.send, button[aria-label="Send Message"], .btn-send'
                    );
                })();
                """
                webView.evaluateJavaScript(sendJS) { result, _ in
                    DispatchQueue.main.async {
                        completion((result as? Bool) == true)
                    }
                }
            }
        }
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
                completion(WebSyncResult(
                    conversations: [],
                    statusNote: "\(spec.displayName) session for \(account.displayName) requires sign-in (open Settings -> globe icon)."
                ))
                return
            case .timeout:
                completion(WebSyncResult(
                    conversations: [],
                    statusNote: "\(spec.displayName) Web is still loading for \(account.displayName). Tap Sync in a moment."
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
                        statusNote: "Could not read \(spec.displayName) chat list yet. Try Sync again."
                    ))
                    return
                }
                let now = Date()
                let convs: [Conversation] = rawItems.enumerated().compactMap { index, dict in
                    guard let title = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !title.isEmpty else { return nil }
                    let rawID = (dict["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let preview = (dict["preview"] as? String) ?? ""
                    let unread = (dict["unread"] as? Int) ?? 0
                    let isGroup = (dict["isGroup"] as? Bool) ?? false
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
                        lastMessageAt: now.addingTimeInterval(TimeInterval(-index * 5)),
                        lastMessagePreview: preview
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
            guard let self, probe == .ready else {
                completion([])
                return
            }
            self.openGenericWebChat(spec: spec, accountID: account.id, webView: webView, conversation: conversation) { opened in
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

        webView.evaluateJavaScript(clickJS) { [weak self, weak webView] result, _ in
            DispatchQueue.main.async {
                guard let self, let webView, (result as? Bool) == true else {
                    completion(false)
                    return
                }
                self.waitForCondition(
                    accountID: accountID,
                    webView: webView,
                    conditionJS: spec.hasMessagesJS,
                    fallbackJS: nil,
                    timeoutSeconds: 5.0,
                    completion: completion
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
            const items = Array.from(document.querySelectorAll('[role="main"] [role="row"], .msg-s-event-listitem, [data-tid="chat-pane-item"], [data-tid*="message-pane-list-item"], [data-message-id], [class*="message-item"]'));
            const first = items[0];
            const firstKey = first ? (first.id || first.getAttribute('data-message-id') || first.getAttribute('data-testid') || (first.innerText || '').slice(0, 60)) : '';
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
              let rawItems = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }

        let now = Date()
        let baseStart = now.addingTimeInterval(TimeInterval(-max(rawItems.count, 1) * 2))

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

            return Message(
                conversationID: conversation.id,
                accountID: account.id,
                providerID: providerID,
                remoteID: remoteID,
                senderID: senderName,
                senderName: senderName,
                body: body,
                timestamp: baseStart.addingTimeInterval(TimeInterval(offset * 2)),
                isOutgoing: isOutgoing,
                attachments: attachments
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
        case .googleChat: return googleChatSpec
        default: return nil
        }
    }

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
                items.push({ remoteID, isOutgoing, sender, body, attachments });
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
                const lines = elText(row).split('\\n').map(s => s.trim()).filter(Boolean);
                const title = (elText(row.querySelector('span[dir="auto"]')) || lines[0] || '').trim();
                if (!title) continue;
                const key = id || title.toLowerCase();
                if (seen.has(key)) continue;
                seen.add(key);
                const preview = lines.slice(1).find(l => !/^\\d+[smhdw]$|^\\d{1,2}:\\d{2}/.test(l)) || '';
                const unread = row.querySelector('[aria-label*="unread" i]') ? 1 : 0;
                items.push({ id, title, preview, unread, isGroup: false });
                if (items.length >= 50) break;
            }
            return JSON.stringify(items);
        })();
        """,
        hasMessagesJS: "Boolean(document.querySelector('[role=\"main\"] [role=\"row\"], [role=\"main\"] [data-scope=\"messages_table\"] [dir=\"auto\"]'))",
        extractMessagesJS: makeGenericExtractMessagesJS(
            rowSelector: "[role=\"main\"] [role=\"row\"], [role=\"main\"] [data-testid=\"message-container\"]",
            senderSelector: "h4, h5, [data-scope=\"messages_table\"] span[dir=\"auto\"]:first-child",
            bodySelector: "[dir=\"auto\"]",
            outgoingCheck: "Boolean(node.querySelector('[aria-label*=\"You sent\" i], [class*=\"outgoing\" i]'))"
        ),
        scrollOlderJS: """
        (() => {
            \(jsScrollUpHelper)
            return scrollContainerUp(document.querySelector('[role="main"] [role="grid"], [role="main"]'));
        })();
        """,
        openChatJS: { remoteID, title in
            makeGenericOpenChatJS(
                rowSelector: "a[href*=\"/t/\"], [role=\"grid\"] [role=\"row\"]",
                idExpr: "(row.matches('a[href*=\"/t/\"]') ? row.getAttribute('href') : row.querySelector('a[href*=\"/t/\"]')?.getAttribute('href')) || ''",
                titleExpr: "elText(row.querySelector('span[dir=\"auto\"]')) || elText(row).split('\\n')[0] || ''",
                remoteID: remoteID,
                title: title
            )
        },
        sendMessageJS: { body in
            let escaped = jsStringLiteral(body)
            return """
            (() => {
                \(jsInsertAndSendHelper)
                return insertTextAndSend(\(escaped), '[role="main"] [contenteditable="true"], [aria-label="Message"][contenteditable="true"]', '[aria-label*="Press Enter to send" i], [aria-label="Send"]');
            })();
            """
        }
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
                const title = (elText(row.querySelector('.msg-conversation-listitem__participant-names')) || elText(row).split('\\n')[0] || '').trim();
                if (!title) continue;
                const key = id || title.toLowerCase();
                if (seen.has(key)) continue;
                seen.add(key);
                const preview = elText(row.querySelector('.msg-conversation-listitem__message-snippet'));
                let unread = 0;
                const badge = row.querySelector('.notification-badge__count');
                if (badge) {
                    const n = parseInt(elText(badge).replace(/\\D+/g, ''), 10);
                    if (!isNaN(n)) unread = n;
                }
                items.push({ id, title, preview, unread, isGroup: false });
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
                const aria = (row.getAttribute('aria-label') || '').toLowerCase();
                const isGroup = aria.includes('group') || aria.includes('meeting') || aria.includes('channel');
                const unread = aria.includes('unread') ? 1 : 0;
                items.push({ id: key, title, preview, unread, isGroup });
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
                items.push({ id, title, preview, unread: 0, isGroup: false });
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

    private static let googleChatSpec = WebProviderDOMSpec(
        providerID: .googleChat,
        displayName: "Google Chat",
        remoteIDPrefix: "gchat",
        probeJS: """
        (() => {
            \(jsTextHelper)
            const host = (window.location.hostname || '').toLowerCase();
            if (host.includes('accounts.google.com') || document.querySelector('input[type="email"], input[type="password"]')) {
                return 'needs_login';
            }
            const rows = Array.from(document.querySelectorAll('[data-group-id], [role="treeitem"], [aria-label*="Direct messages" i] [role="listitem"], [aria-label*="Spaces" i] [role="listitem"]'));
            if (rows.some(r => elText(r).length > 0)) {
                return 'ready';
            }
            return 'loading';
        })();
        """,
        extractConversationsJS: """
        (() => {
            \(jsTextHelper)
            const rows = Array.from(document.querySelectorAll('[data-group-id], [aria-label*="Direct messages" i] [role="listitem"], [aria-label*="Spaces" i] [role="listitem"], [role="treeitem"]'));
            const items = [];
            const seen = new Set();
            for (const row of rows) {
                const id = (row.getAttribute('data-group-id') || '').trim();
                const lines = elText(row).split('\\n').map(s => s.trim()).filter(Boolean);
                const title = (lines[0] || row.getAttribute('aria-label') || '').trim();
                if (!title) continue;
                const key = id || title.toLowerCase();
                if (seen.has(key)) continue;
                seen.add(key);
                const preview = lines[1] || '';
                const isGroup = id.startsWith('space/') || Boolean(row.closest('[aria-label*="Spaces" i]'));
                items.push({ id, title, preview, unread: 0, isGroup });
                if (items.length >= 50) break;
            }
            return JSON.stringify(items);
        })();
        """,
        hasMessagesJS: "Boolean(document.querySelector('[data-message-id], [role=\"list\"] [role=\"listitem\"]'))",
        extractMessagesJS: makeGenericExtractMessagesJS(
            rowSelector: "[data-message-id]",
            senderSelector: "[data-member-id], [role=\"heading\"]",
            bodySelector: "[data-message-text], [jsname]"
        ),
        scrollOlderJS: """
        (() => {
            \(jsScrollUpHelper)
            return scrollContainerUp(document.querySelector('[role="main"], c-wiz'));
        })();
        """,
        openChatJS: { remoteID, title in
            makeGenericOpenChatJS(
                rowSelector: "[data-group-id], [aria-label*=\"Direct messages\" i] [role=\"listitem\"], [aria-label*=\"Spaces\" i] [role=\"listitem\"], [role=\"treeitem\"]",
                idExpr: "row.getAttribute('data-group-id') || ''",
                titleExpr: "elText(row).split('\\n')[0] || row.getAttribute('aria-label') || ''",
                remoteID: remoteID,
                title: title
            )
        },
        sendMessageJS: { body in
            let escaped = jsStringLiteral(body)
            return """
            (() => {
                \(jsInsertAndSendHelper)
                return insertTextAndSend(\(escaped), 'div[contenteditable="true"][aria-label*="Message" i], div[role="textbox"][contenteditable="true"]', 'button[aria-label*="Send message" i]');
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

    private static func parseSenderFromPrePlainText(_ preText: String) -> String? {
        guard let closeBracket = preText.firstIndex(of: "]") else { return nil }
        let after = preText[preText.index(after: closeBracket)...]
            .trimmingCharacters(in: .whitespaces)
        let cleaned = after.hasSuffix(":") ? String(after.dropLast()).trimmingCharacters(in: .whitespaces) : after
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func parseTimestampFromPrePlainText(_ preText: String) -> Date? {
        guard let open = preText.firstIndex(of: "["),
              let close = preText.firstIndex(of: "]"),
              open < close else {
            return nil
        }
        let raw = String(preText[preText.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
        let formats = [
            "HH:mm, dd/MM/yyyy",
            "HH:mm, d/M/yyyy",
            "HH:mm, dd.MM.yyyy",
            "HH:mm, MM/dd/yyyy",
            "h:mm a, M/d/yyyy",
            "h:mm a, dd/MM/yyyy",
            "HH:mm, yyyy-MM-dd"
        ]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for fmt in formats {
            formatter.dateFormat = fmt
            if let date = formatter.date(from: raw) {
                return date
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
