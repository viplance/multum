import Foundation
import WebKit
import OSLog
import MultumCore
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Renews direct API tokens through the account's existing Microsoft browser session.
/// The web client handles its own MSAL/cookie renewal; messages still use chatsvc.
@MainActor
public final class TeamsSessionRenewal {
    public static let shared = TeamsSessionRenewal()
    private let logger = Logger(subsystem: "enotix.MultumChat", category: "TeamsSessionRenewal")
    private var pending: [UUID: Task<AccountCredentials, Error>] = [:]
    private var failures: [UUID: (token: String, date: Date, attempts: Int)] = [:]
    private static let baseBackoff: TimeInterval = 120
    private static let maxBackoff: TimeInterval = 1800
    private static let proactiveRenewalWindow: TimeInterval = 3600
    typealias RenewalOperation = @MainActor @Sendable (Account, AccountCredentials, KeychainStore) async throws -> AccountCredentials
    private let renewalOperation: RenewalOperation?

    init(renewalOperation: RenewalOperation? = nil) { self.renewalOperation = renewalOperation }

    nonisolated static func needsRenewal(_ token: String?, now: Date = Date(), renewalWindow: TimeInterval = 300) -> Bool {
        guard let token else { return true }
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return true }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = claims["exp"] as? Double else { return true }
        return exp <= now.timeIntervalSince1970 + renewalWindow
    }

    nonisolated public static func hasUsableSignInToken(_ token: String?, now: Date = Date()) -> Bool {
        !needsRenewal(token, now: now, renewalWindow: 0)
    }

    /// Explicit reauthentication must not restore a stale Teams shell from IndexedDB/service workers.
    public func prepareInteractiveSignIn(account: Account, keychain: KeychainStore) async {
        await prepareInteractiveSignIn(account: account, keychain: keychain) { accountID in
            let store = WebAccountDataStore.saved(accountID: accountID, cookies: keychain.load(for: accountID).cookies)
            await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        }
    }

    func prepareInteractiveSignIn(
        account: Account, keychain: KeychainStore,
        resetWebsiteData: @MainActor (UUID) async -> Void
    ) async {
        // Stop the hidden web client before resetting its store; it must not repopulate stale state.
        if let task = pending[account.id] {
            task.cancel()
            _ = await task.result
        }
        guard !Task.isCancelled else { return }
        let token = TeamsChatServiceClient.skypeToken(from: keychain.load(for: account.id))
        let failedCurrentSession = failures[account.id].map { $0.token == (token ?? "") } ?? false
        guard !Self.hasUsableSignInToken(token) || failedCurrentSession else { return }
        await resetWebsiteData(account.id)
    }

    public func clearFailure(for accountID: UUID) {
        failures.removeValue(forKey: accountID)
    }

    private static func tokenTTLDescription(_ token: String?, now: Date = Date()) -> String {
        guard let token, !token.isEmpty else { return "missing" }
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return "malformed" }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = claims["exp"] as? Double else { return "no-exp" }
        let ttl = Int(exp - now.timeIntervalSince1970)
        return "\(ttl)s"
    }

    public func credentials(account: Account, supplied: AccountCredentials, force: Bool, keychain: KeychainStore) async throws -> AccountCredentials {
        guard !account.isDemo else { return supplied }
        let stored = keychain.load(for: account.id)
        let token = TeamsChatServiceClient.skypeToken(from: stored) ?? ""
        let rejectedCurrentToken = force && token == TeamsChatServiceClient.skypeToken(from: supplied)
        let failure = failures[account.id].flatMap { $0.token == token ? $0 : nil }
        let backoffDuration = failure.map { min(Self.baseBackoff * pow(2.0, Double(max(0, $0.attempts - 1))), Self.maxBackoff) } ?? 0
        let inBackoff = failure.map { Date().timeIntervalSince($0.date) < backoffDuration } ?? false
        if !Self.needsRenewal(token, renewalWindow: 0), !rejectedCurrentToken {
            // A 30-minute refresh window is not an expiry. Keep working while proactive renewal runs.
            if Self.needsRenewal(token, renewalWindow: Self.proactiveRenewalWindow), pending[account.id] == nil, !inBackoff {
                logger.info("Teams token entered proactive renewal window (ttl=\(Self.tokenTTLDescription(token), privacy: .public), window=\(Int(Self.proactiveRenewalWindow))s, account=\(account.id.uuidString, privacy: .public))")
                _ = startRenewal(account: account, original: stored, keychain: keychain)
            }
            return stored
        }
        if let task = pending[account.id] { return try await task.value }
        if inBackoff {
            let remaining = max(0, Int(backoffDuration - Date().timeIntervalSince(failure!.date)))
            logger.warning("Teams renewal blocked by backoff (backoff=\(Int(backoffDuration))s, remaining=\(remaining)s, attempts=\(failure!.attempts), ttl=\(Self.tokenTTLDescription(token), privacy: .public), force=\(force), rejectedCurrent=\(rejectedCurrentToken), account=\(account.id.uuidString, privacy: .public))")
            throw ProviderError.authenticationFailed("Teams could not renew the saved session. Open Teams sign-in in Settings to continue.")
        }
        logger.warning("Teams renewal triggered synchronously (ttl=\(Self.tokenTTLDescription(token), privacy: .public), force=\(force), rejectedCurrent=\(rejectedCurrentToken), previousAttempts=\(failure?.attempts ?? 0), account=\(account.id.uuidString, privacy: .public))")
        return try await startRenewal(account: account, original: stored, keychain: keychain).value
    }

    private func startRenewal(account: Account, original: AccountCredentials, keychain: KeychainStore) -> Task<AccountCredentials, Error> {
        let token = TeamsChatServiceClient.skypeToken(from: original) ?? ""
        let task = Task { @MainActor in
            defer { pending[account.id] = nil }
            do {
                let result: AccountCredentials
                if let renewalOperation { result = try await renewalOperation(account, original, keychain) }
                else { result = try await renew(account: account, original: original, keychain: keychain) }
                failures[account.id] = nil
                return result
            } catch {
                if !(error is CancellationError) {
                    let prevAttempts = failures[account.id].flatMap { $0.token == token ? $0.attempts : nil } ?? 0
                    let nextAttempts = prevAttempts + 1
                    failures[account.id] = (token, Date(), nextAttempts)
                    let nextBackoff = Int(min(Self.baseBackoff * pow(2.0, Double(max(0, nextAttempts - 1))), Self.maxBackoff))
                    logger.warning("Teams renewal failure recorded (attempts=\(nextAttempts), nextBackoff=\(nextBackoff)s, account=\(account.id.uuidString, privacy: .public))")
                }
                throw error
            }
        }
        pending[account.id] = task
        return task
    }

    nonisolated public static func isTeamsHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return false }
        return host == "teams.cloud.microsoft"
            || host.hasSuffix(".teams.cloud.microsoft")
            || host == "teams.microsoft.com"
            || host.hasSuffix(".teams.microsoft.com")
            || host == "teams.live.com"
            || host.hasSuffix(".teams.live.com")
    }

    private func renew(account: Account, original: AccountCredentials, keychain: KeychainStore) async throws -> AccountCredentials {
        logger.info("Teams silent session renewal started (storeID=\(WebAccountDataStore.identifier(accountID: account.id, cookies: original.cookies).uuidString, privacy: .public), originalTTL=\(Self.tokenTTLDescription(TeamsChatServiceClient.skypeToken(from: original)), privacy: .public))")
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = WebAccountDataStore.saved(accountID: account.id, cookies: original.cookies)
        configuration.defaultWebpagePreferences.preferredContentMode = .desktop
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 860), configuration: configuration)
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15"

        // WebKit throttles JS timers, IndexedDB, and silent MSAL iframes in unattached WKWebViews.
        #if os(macOS)
        let hostWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 1280, height: 860),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        hostWindow.alphaValue = 0
        hostWindow.ignoresMouseEvents = true
        hostWindow.contentView = webView
        hostWindow.orderBack(nil)
        defer {
            webView.stopLoading()
            hostWindow.contentView = nil
            hostWindow.orderOut(nil)
            hostWindow.close()
        }
        #else
        defer { webView.stopLoading() }
        #endif

        webView.load(URLRequest(url: URL(string: "https://teams.cloud.microsoft/")!))
        let originalSkype = TeamsChatServiceClient.skypeToken(from: original)
        let originalExpired = Self.needsRenewal(originalSkype)
        var loggedDiagnostic = false
        var didReloadFromOrigin = false
        let startedAt = Date()
        let deadline = startedAt.addingTimeInterval(75)
        var elapsed = 0
        while Date() < deadline {
            try await Task.sleep(for: .seconds(2))
            elapsed += 2
            guard Self.isTeamsHost(webView.url?.host) else { continue }
            let tokens = await TeamsWebSessionTokens.extract(
                in: webView,
                rejectingSkypeToken: originalExpired ? nil : originalSkype
            )
            let realElapsed = Int(Date().timeIntervalSince(startedAt))
            if !loggedDiagnostic && realElapsed >= 8 {
                loggedDiagnostic = true
                let skypeFresh = tokens.skypeToken.map { !Self.needsRenewal($0) } ?? false
                logger.info("Teams renewal probe (host=\(webView.url?.host ?? "nil", privacy: .public), hasSkype=\(tokens.skypeToken != nil), skypeTTL=\(Self.tokenTTLDescription(tokens.skypeToken), privacy: .public), skypeFresh=\(skypeFresh), hasMT=\(tokens.mtToken != nil), mtTTL=\(Self.tokenTTLDescription(tokens.mtToken), privacy: .public), hasGraph=\(tokens.graphToken != nil), chatsvc=\(tokens.chatsvcURL != nil), reloaded=\(didReloadFromOrigin), elapsed=\(realElapsed)s)")
            }
            guard let skype = tokens.skypeToken, !Self.needsRenewal(skype) else {
                if !didReloadFromOrigin && realElapsed >= 16 && !webView.isLoading {
                    didReloadFromOrigin = true
                    logger.warning("Teams renewal stalled on Teams host without fresh skypeToken; calling reloadFromOrigin (host=\(webView.url?.host ?? "nil", privacy: .public), elapsed=\(realElapsed)s)")
                    webView.reloadFromOrigin()
                }
                continue
            }
            if !originalExpired, skype == originalSkype {
                // If original wasn't expired, still accept updated cookies/mtToken/chatsvcURL if we don't get a newer token after 12s.
                if elapsed < 12 { continue }
            }
            let cookies = await configuration.websiteDataStore.httpCookieStore.allCookies()
            let updated = try keychain.update(for: account.id) { updated in
                // Never overwrite keys or a sign-in replaced while the page loaded.
                guard TeamsChatServiceClient.skypeToken(from: updated) == TeamsChatServiceClient.skypeToken(from: original) else { throw CancellationError() }
                for cookie in cookies where cookie.domain.contains("teams.") || cookie.domain.hasSuffix(".microsoft.com") || cookie.domain.hasSuffix(".cloud.microsoft") {
                    updated.cookies[cookie.name] = cookie.value
                }
                updated.cookies["_teams_skypetoken"] = skype
                if let value = tokens.chatsvcURL { updated.cookies["_teams_chatsvc_url"] = value }
                if let value = tokens.userMRI { updated.cookies["_teams_user_mri"] = value }
                if let value = tokens.mtToken { updated.cookies["_teams_mt_token"] = value }
                if let value = tokens.mtURL { updated.cookies["_teams_mt_url"] = value }
                if let value = tokens.graphToken { updated.cookies["_teams_graph_token"] = value }
                if let value = tokens.presenceToken { updated.cookies["_teams_presence_token"] = value }
            }
            logger.info("Teams silent session renewal succeeded")
            return updated
        }
        let finalHost = webView.url?.host ?? "nil"
        let finalPath = webView.url?.path ?? ""
        let cookieCount = (await configuration.websiteDataStore.httpCookieStore.allCookies()).count
        let totalElapsed = Int(Date().timeIntervalSince(startedAt))
        logger.warning("Teams silent session renewal timed out (host=\(finalHost, privacy: .public), path=\(finalPath, privacy: .public), loading=\(webView.isLoading), cookieCount=\(cookieCount), elapsed=\(totalElapsed)s, reloaded=\(didReloadFromOrigin)); interactive Microsoft sign-in may be required")
        throw ProviderError.authenticationFailed("Teams could not renew the saved session automatically. Open Teams sign-in in Settings to continue.")
    }
}
