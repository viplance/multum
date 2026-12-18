import Foundation
import WebKit
import MultumCore

public struct WebMessageRecoveryRequired: LocalizedError, Sendable {
    public init() {}
    public var errorDescription: String? {
        "Facebook has unread messages sent while Multum was disconnected. Unlock messages once to let this device decrypt them. The chat will stay unread until its messages load."
    }
}

@MainActor
enum FacebookSavedKeyRecovery {
    static func attempt(account: Account, conversation: Conversation) async -> Bool {
        let recovery = FacebookWebRecoverySession(account: account, conversation: conversation, interactive: false)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = WebAccountDataStore.saved(accountID: account.id, cookies: KeychainStore.shared.load(for: account.id).cookies)
        configuration.defaultWebpagePreferences.preferredContentMode = .desktop
        recovery.configure(configuration)
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 860), configuration: configuration)
        recovery.attach(webView)
        defer { recovery.invalidate(); webView.stopLoading() }
        webView.load(URLRequest(url: recovery.url))
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return false }
            if recovery.isComplete { return true }
            if recovery.canRetry { return false }
        }
        return false
    }
}
