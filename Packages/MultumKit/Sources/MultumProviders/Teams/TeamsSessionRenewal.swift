import Foundation
import WebKit
import OSLog
import MultumCore

/// Renews direct API tokens through the account's existing Microsoft browser session.
/// The web client handles its own MSAL/cookie renewal; messages still use chatsvc.
@MainActor
public final class TeamsSessionRenewal {
    public static let shared = TeamsSessionRenewal()
    private let logger = Logger(subsystem: "enotix.MultumChat", category: "TeamsSessionRenewal")
    private var pending: [UUID: Task<AccountCredentials, Error>] = [:]
    private var failures: [UUID: (token: String, date: Date)] = [:]

    nonisolated static func needsRenewal(_ token: String?, now: Date = Date()) -> Bool {
        guard let token else { return true }
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return true }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = claims["exp"] as? Double else { return true }
        return exp <= now.timeIntervalSince1970 + 300
    }

    public func credentials(account: Account, supplied: AccountCredentials, force: Bool, keychain: KeychainStore) async throws -> AccountCredentials {
        guard !account.isDemo, TeamsChatServiceClient.hasNativeToken(supplied) else { return supplied }
        let stored = keychain.load(for: account.id)
        guard TeamsChatServiceClient.hasNativeToken(stored) else { throw CancellationError() }
        let token = TeamsChatServiceClient.skypeToken(from: stored) ?? ""
        // Another concurrent request may already have replaced the rejected token.
        if !Self.needsRenewal(token), !force || token != TeamsChatServiceClient.skypeToken(from: supplied) { return stored }
        if let task = pending[account.id] { return try await task.value }
        if let failure = failures[account.id], failure.token == token, Date().timeIntervalSince(failure.date) < 120 {
            throw ProviderError.authenticationFailed("Teams could not renew the saved session. Open Teams sign-in in Settings to continue.")
        }
        let task = Task { try await self.renew(account: account, original: stored, keychain: keychain) }
        pending[account.id] = task
        defer { pending[account.id] = nil }
        do {
            let result = try await task.value
            failures[account.id] = nil
            return result
        } catch {
            if !(error is CancellationError) { failures[account.id] = (token, Date()) }
            throw error
        }
    }

    private func renew(account: Account, original: AccountCredentials, keychain: KeychainStore) async throws -> AccountCredentials {
        logger.info("Teams silent session renewal started")
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: account.id)
        configuration.defaultWebpagePreferences.preferredContentMode = .desktop
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 860), configuration: configuration)
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15"
        defer { webView.stopLoading() }
        webView.load(URLRequest(url: URL(string: "https://teams.cloud.microsoft/")!))
        let deadline = Date().addingTimeInterval(75)
        while Date() < deadline {
            try await Task.sleep(for: .seconds(2))
            guard let host = webView.url?.host, ["teams.cloud.microsoft", "teams.microsoft.com", "teams.live.com"].contains(host), !webView.isLoading else { continue }
            let tokens = await TeamsWebSessionTokens.extract(in: webView, rejectingSkypeToken: TeamsChatServiceClient.skypeToken(from: original))
            guard let skype = tokens.skypeToken, !Self.needsRenewal(skype), skype != TeamsChatServiceClient.skypeToken(from: original) else { continue }
            let cookies = await configuration.websiteDataStore.httpCookieStore.allCookies()
            let updated = try keychain.update(for: account.id) { updated in
                // Never overwrite keys or a sign-in replaced while the page loaded.
                guard TeamsChatServiceClient.skypeToken(from: updated) == TeamsChatServiceClient.skypeToken(from: original) else { throw CancellationError() }
                for cookie in cookies where cookie.domain.contains("teams.") || cookie.domain.hasSuffix(".microsoft.com") {
                    updated.cookies[cookie.name] = cookie.value
                }
                updated.cookies["_teams_skypetoken"] = skype
                if let value = tokens.chatsvcURL { updated.cookies["_teams_chatsvc_url"] = value }
                if let value = tokens.userMRI { updated.cookies["_teams_user_mri"] = value }
                if let value = tokens.mtToken { updated.cookies["_teams_mt_token"] = value }
                if let value = tokens.mtURL { updated.cookies["_teams_mt_url"] = value }
                if let value = tokens.graphToken { updated.cookies["_teams_graph_token"] = value }
            }
            logger.info("Teams silent session renewal succeeded")
            return updated
        }
        logger.warning("Teams silent session renewal timed out; interactive Microsoft sign-in may be required")
        throw ProviderError.authenticationFailed("Teams could not renew the saved session automatically. Open Teams sign-in in Settings to continue.")
    }
}
