import Foundation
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
        clipsToBounds = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        clipsToBounds = true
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
        clipsToBounds = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        isUserInteractionEnabled = false
        clipsToBounds = true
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
    private var activeTimerCompletions: [UUID: @MainActor (WhatsAppProbeResult) -> Void] = [:]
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
            completion(WebSyncResult(conversations: []))
            return
        }
        let webView = ensureWebView(for: account, url: loginURL)

        if descriptor.id == .whatsapp {
            syncWhatsAppConversations(webView: webView, account: account, completion: completion)
        } else if descriptor.id == .telegram {
            syncTelegramConversations(webView: webView, account: account, completion: completion)
        } else {
            completion(WebSyncResult(conversations: []))
        }
    }

    public func syncMessages(
        account: Account,
        conversation: Conversation,
        descriptor: ProviderDescriptor,
        completion: @escaping @MainActor ([Message]) -> Void
    ) {
        guard descriptor.id == .whatsapp, let loginURL = descriptor.webLoginURL else {
            completion([])
            return
        }
        let webView = ensureWebView(for: account, url: loginURL)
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
    }

    public func loadOlderMessages(
        account: Account,
        conversation: Conversation,
        descriptor: ProviderDescriptor,
        completion: @escaping @MainActor (WebMessagesResult) -> Void
    ) {
        guard descriptor.id == .whatsapp, let loginURL = descriptor.webLoginURL else {
            completion(WebMessagesResult(messages: [], reachedBeginning: true))
            return
        }
        let webView = ensureWebView(for: account, url: loginURL)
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
    }

    public func sendMessage(
        account: Account,
        conversation: Conversation,
        body: String,
        descriptor: ProviderDescriptor,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard descriptor.id == .whatsapp, let loginURL = descriptor.webLoginURL else {
            completion(false)
            return
        }
        let webView = ensureWebView(for: account, url: loginURL)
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

    // MARK: - WhatsApp Web DOM Bridge

    private enum WhatsAppProbeResult: String {
        case ready
        case loading
        case needsLogin = "needs_login"
        case timeout
    }

    private func waitForWhatsAppChatList(
        accountID: UUID,
        webView: WKWebView,
        timeoutSeconds: Double = 25,
        completion: @escaping @MainActor (WhatsAppProbeResult) -> Void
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

        let finish: @MainActor (WhatsAppProbeResult) -> Void = { [weak self] result in
            guard !finished else { return }
            finished = true
            self?.activeTimers.removeValue(forKey: accountID)?.invalidate()
            let cb = self?.activeTimerCompletions.removeValue(forKey: accountID)
            cb?(result)
        }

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
                    finish(.timeout)
                    return
                }
                guard !inFlight else { return }
                inFlight = true
                webView.evaluateJavaScript(probeJS) { result, _ in
                    DispatchQueue.main.async {
                        inFlight = false
                        guard !finished else { return }
                        if let raw = result as? String, let state = WhatsAppProbeResult(rawValue: raw) {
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

    private func syncTelegramConversations(
        webView: WKWebView,
        account: Account,
        completion: @escaping @MainActor (WebSyncResult) -> Void
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            let extractJS = """
            (() => {
                const rows = Array.from(document.querySelectorAll('.chatlist .ListItem, .chat-list .chatlist-chat'));
                const items = [];
                for (const row of rows.slice(0, 40)) {
                    const title = (row.querySelector('.fullName, .peer-title, .title')?.innerText || '').trim();
                    if (!title) continue;
                    const preview = (row.querySelector('.last-message, .dialog-subtitle')?.innerText || '').trim();
                    items.push({ title, preview });
                }
                return JSON.stringify(items);
            })();
            """
            webView.evaluateJavaScript(extractJS) { result, _ in
                DispatchQueue.main.async {
                    guard let jsonString = result as? String,
                          let data = jsonString.data(using: .utf8),
                          let rawItems = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                        completion(WebSyncResult(conversations: []))
                        return
                    }
                    let now = Date()
                    let convs: [Conversation] = rawItems.enumerated().compactMap { index, dict in
                        guard let title = dict["title"] as? String, !title.isEmpty else { return nil }
                        let preview = (dict["preview"] as? String) ?? ""
                        return Conversation(
                            accountID: account.id,
                            providerID: .telegram,
                            remoteID: "tg-web:\(title.lowercased())",
                            title: title,
                            subtitle: account.displayName,
                            isGroup: false,
                            participantNames: [title],
                            lastMessageAt: now.addingTimeInterval(TimeInterval(-index * 5)),
                            lastMessagePreview: preview
                        )
                    }
                    completion(WebSyncResult(conversations: convs))
                }
            }
        }
    }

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
