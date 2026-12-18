import Foundation
import WebKit
import MultumCore

/// Read current browser cookies rather than replaying the snapshot captured at sign-in.
@MainActor
public enum GoogleChatWebSession {
    public static func cookies(accountID: UUID, fallback: [String: String]) async throws -> [String: String] {
        let keychain = KeychainStore.shared
        let baseline = keychain.load(for: accountID)
        let browserCookies = baseline == .empty ? fallback : baseline.cookies
        let all = await WebAccountDataStore.saved(accountID: accountID, cookies: browserCookies).httpCookieStore.allCookies()
        let relevant = all.filter {
            let domain = $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            return (domain == "google.com" || domain == "chat.google.com") && ($0.expiresDate.map { $0 > Date() } ?? true)
        }.sorted { $0.domain.count < $1.domain.count }
        guard !relevant.isEmpty else { return fallback }
        var current: [String: String] = [:]
        for cookie in relevant { current[cookie.name] = cookie.value }
        guard baseline != .empty else { return current }
        try keychain.update(for: accountID) { saved in
            guard saved.cookies == baseline.cookies else { throw CancellationError() }
            for name in baseline.cookies.keys where !name.hasPrefix("_") || name.hasPrefix("__Secure-") || name.hasPrefix("__Host-") {
                saved.cookies.removeValue(forKey: name)
            }
            saved.cookies.merge(current) { _, new in new }
        }
        return current
    }
}
