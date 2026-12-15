import Foundation
import Observation
import WebKit
import MultumCore

/// A provider may recover native history through its own authenticated web UI.
@MainActor
public protocol WebAccountRecoverySession: AnyObject {
    var url: URL { get }
    var status: String { get }
    var isComplete: Bool { get }
    var isWorking: Bool { get }
    var canRetry: Bool { get }
    func configure(_ configuration: WKWebViewConfiguration)
    func attach(_ webView: WKWebView)
    func retry()
    func invalidate()
}

public protocol WebAccountRecoveryProviding: MessengerProvider {
    @MainActor func makeWebRecovery(account: Account, conversation: Conversation?) -> any WebAccountRecoverySession
}

public enum FacebookWebRecoveryScripts {
    public static let handlerName = "multumMessengerHistoryRecovery"

    /// Reads only confirmed key records from Meta's own decrypted local database.
    /// It does not inspect passwords, PIN inputs, messages, or unrelated web storage.
    public static func capture(expectedUserID: String) -> String {
        let userJSON = String(decoding: (try? JSONEncoder().encode(expectedUserID)) ?? Data("\"\"".utf8), as: UTF8.self)
        return #"""
        (() => {
            if (location.protocol !== 'https:' || !/^(www\.)?facebook\.com$/.test(location.hostname)) return;
            if (window.__multumMessengerHistoryRecovery) return;
            const expectedUserID = \#(userJSON);
            let stopped = false, busy = false, lastStatus = '', lastSent = '', lastReport = 0;
            const post = value => { if (!stopped) window.webkit.messageHandlers.multumMessengerHistoryRecovery.postMessage(value); };
            const report = state => { if (lastStatus !== state || Date.now() - lastReport > 3000) { lastStatus = state; lastReport = Date.now(); post({ kind: 'status', state }); } };
            const numericID = (value, I64) => {
                if (value == null) return '';
                if (typeof value === 'string') return /^\d+$/.test(value) ? value : '';
                if (typeof value === 'bigint') return value.toString();
                if (typeof value === 'number') return Number.isSafeInteger(value) ? String(value) : '';
                try { return I64.to_string(value); } catch (_) { return ''; }
            };
            const toBase64 = async value => {
                if (value == null) return '';
                if (typeof Blob !== 'undefined' && value instanceof Blob) value = await value.arrayBuffer();
                let bytes;
                if (value instanceof ArrayBuffer) bytes = new Uint8Array(value);
                else if (ArrayBuffer.isView(value)) bytes = new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
                else return '';
                if (bytes.byteLength > 256) return '';
                let text = ''; for (const byte of bytes) text += String.fromCharCode(byte);
                return btoa(text);
            };
            const tick = async () => {
                if (stopped || busy) return;
                busy = true;
                try {
                    if (typeof require !== 'function') { report('loading'); return; }
                    const userID = String(require('CurrentUserInitialData').USER_ID || '');
                    if (!expectedUserID || userID !== expectedUserID) { report('wrongAccount'); return; }
                    const ReQL = require('ReQL'), I64 = require('I64');
                    const db = await require('EBDeps').getDeps().getLSDB();
                    const state = await ReQL.firstAsync(ReQL.fromTableAscending(db.tables.secure_encrypted_backups_client_state));
                    if (!state || Number(numericID(state.authorityLevel, I64)) < 80) { report('waiting'); return; }
                    const id = numericID(state.deviceId, I64), backupID = numericID(state.backupId, I64);
                    if (!id || id === '0' || !backupID || backupID === '0') { report('waiting'); return; }
                    const device = {
                        id, backup_id: backupID,
                        storage_public_key: await toBase64(state.epochStoragePublicKeyBlob),
                        storage_private_key: await toBase64(state.epochStoragePrivateKeyBlob),
                        mailbox_root_key: await toBase64(state.mailboxRootKeyBlob),
                        ocmf_client_state: await toBase64(state.ocmfClientStateBlob), epochs: {}
                    };
                    if (![device.storage_public_key, device.storage_private_key, device.mailbox_root_key, device.ocmf_client_state].every(k => k && atob(k).length === 32)) {
                        report('incompatible'); return;
                    }
                    const epochs = await ReQL.toArrayAsync(ReQL.fromTableAscending(db.tables.secure_encrypted_backups_epochs));
                    for (const epoch of epochs) {
                        if (numericID(epoch.backupId, I64) !== backupID) continue;
                        const epochID = numericID(epoch.epochId, I64);
                        const root = await toBase64(epoch.epochRootKeyBlob), anon = await toBase64(epoch.epochAnonIdBlob);
                        if (epochID && root && atob(root).length === 32 && anon && /^\d{1,11}$/.test(atob(anon))) {
                            device.epochs[epochID] = { id: epochID, root_key: root, anon_id: anon };
                        }
                    }
                    if (Object.keys(device.epochs).length === 0) { report('waiting'); return; }
                    const fingerprint = backupID + ':' + id + ':' + Object.keys(device.epochs).sort().join(',');
                    if (fingerprint === lastSent || stopped) return;
                    lastSent = fingerprint;
                    post({ kind: 'keys', userID, device });
                } catch (_) { report('loading'); }
                finally { busy = false; }
            };
            const timer = setInterval(tick, 1000);
            window.__multumMessengerHistoryRecovery = {
                stop: () => { stopped = true; lastSent = ''; clearInterval(timer); },
                retry: () => { lastSent = ''; lastStatus = ''; tick(); }
            };
            tick();
        })();
        """#
    }

    public static let openRestore = #"""
    (() => {
        const root = document.querySelector('[role="main"]');
        if (!root) return false;
        const buttons = Array.from(root.querySelectorAll('button, [role="button"]'));
        const button = buttons.find(el => /^(restore messages|restore chat history|restore now|восстановить сообщения|аднавіць паведамленні)$/i.test((el.innerText || el.textContent || '').trim()))
            || buttons.find(el => (el.innerText || el.textContent || '').trim() === 'Message not restored');
        if (!button) return false;
        button.click(); return true;
    })();
    """#
}

@MainActor
@Observable
final class FacebookWebRecoverySession: NSObject, WebAccountRecoverySession, WKScriptMessageHandler {
    let account: Account
    let conversation: Conversation?
    let expectedUserID: String
    let url: URL
    private(set) var status = "Restore your messages in Facebook. You can use a code from your phone if offered."
    private(set) var isComplete = false
    private(set) var isWorking = false
    private(set) var canRetry = false
    @ObservationIgnored private weak var webView: WKWebView?
    @ObservationIgnored private var invalidated = false
    @ObservationIgnored private var requestedRestore = false
    @ObservationIgnored private var lastOpenAttempt = Date.distantPast

    init(account: Account, conversation: Conversation?) {
        self.account = account
        self.conversation = conversation
        expectedUserID = KeychainStore.shared.load(for: account.id).cookies["c_user"] ?? ""
        let threadID = conversation?.remoteID.replacingOccurrences(of: "fb:", with: "") ?? ""
        url = URL(string: !threadID.isEmpty && threadID.allSatisfy(\.isNumber)
                  ? "https://www.facebook.com/messages/t/\(threadID)" : "https://www.facebook.com/messages/")!
    }

    func configure(_ configuration: WKWebViewConfiguration) {
        configuration.userContentController.add(self, name: FacebookWebRecoveryScripts.handlerName)
        configuration.userContentController.addUserScript(WKUserScript(source: FacebookWebRecoveryScripts.capture(expectedUserID: expectedUserID),
                                                                      injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }

    func attach(_ webView: WKWebView) { self.webView = webView }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !invalidated, !isComplete, message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.protocol == "https",
              ["www.facebook.com", "facebook.com"].contains(message.frameInfo.securityOrigin.host),
              let body = message.body as? [String: Any] else { return }
        if body["kind"] as? String == "status" {
            guard !isWorking else { return }
            switch body["state"] as? String {
            case "wrongAccount": status = "This Facebook account differs from the selected account. Close this window and sign in to the matching account."
            case "incompatible": status = "Facebook restored its web session, but the native history keys are not available in a supported format."; canRetry = true
            case "waiting":
                status = "Use Facebook's Restore messages prompt. Confirm recovery on your phone if requested."
                if !requestedRestore, Date().timeIntervalSince(lastOpenAttempt) > 2, let webView {
                    lastOpenAttempt = Date()
                    webView.evaluateJavaScript(FacebookWebRecoveryScripts.openRestore) { [weak self] result, _ in
                        Task { @MainActor in if result as? Bool == true { self?.requestedRestore = true } }
                    }
                }
            default: break
            }
            return
        }
        guard body["kind"] as? String == "keys", !isWorking,
              let userID = body["userID"] as? String, userID == expectedUserID,
              let device = body["device"] as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: device), data.count <= 2 * 1024 * 1024,
              let webView else { return }
        isWorking = true
        canRetry = false
        status = "Facebook recovery confirmed. Checking native message history…"
        Task {
            do {
                let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
                let pairs = cookies.filter { $0.domain == "facebook.com" || $0.domain.hasSuffix(".facebook.com") }
                guard pairs.contains(where: { $0.name == "c_user" && $0.value == expectedUserID }) else {
                    throw ProviderError.authenticationFailed("Facebook recovery account does not match.")
                }
                var credentials = KeychainStore.shared.load(for: account.id)
                guard credentials.cookies["c_user"] == expectedUserID else { throw ProviderError.authenticationFailed("Facebook account changed.") }
                for cookie in pairs { credentials.cookies[cookie.name] = cookie.value }
                try KeychainStore.shared.save(credentials, for: account.id)
                let count = try await FacebookNativeService.shared.restoreFromWeb(account: account, conversation: conversation,
                                                                                 userID: userID, deviceJSON: String(decoding: data, as: UTF8.self))
                guard !invalidated else { return }
                isWorking = false
                isComplete = true
                status = "History restored and checked (\(count) messages). Click Done to sync."
                webView.evaluateJavaScript("window.__multumMessengerHistoryRecovery?.stop()", completionHandler: nil)
            } catch {
                guard !invalidated else { return }
                isWorking = false
                canRetry = true
                status = "Native history recovery failed: \(error.localizedDescription)"
            }
        }
    }

    func retry() {
        guard !invalidated, !isWorking else { return }
        canRetry = false
        status = "Checking restored Facebook history…"
        webView?.evaluateJavaScript("window.__multumMessengerHistoryRecovery?.retry()", completionHandler: nil)
    }

    func invalidate() {
        invalidated = true
        webView?.evaluateJavaScript("window.__multumMessengerHistoryRecovery?.stop()", completionHandler: nil)
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: FacebookWebRecoveryScripts.handlerName)
    }
}
