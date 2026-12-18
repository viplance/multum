import Foundation
import WebKit

/// Sign-in attempts never share cookies, localStorage, or service workers with a live account.
/// A completed sign-in publishes a new browser store through the account's Keychain cookies.
public enum WebAccountDataStore {
    public static let identifierKey = "_multum_web_store_id"

    public static func identifier(accountID: UUID, cookies: [String: String]) -> UUID {
        cookies[identifierKey].flatMap(UUID.init(uuidString:)) ?? accountID
    }

    @MainActor
    public static func saved(accountID: UUID, cookies: [String: String]) -> WKWebsiteDataStore {
        WKWebsiteDataStore(forIdentifier: identifier(accountID: accountID, cookies: cookies))
    }

    @MainActor
    public static func freshSignIn() -> WKWebsiteDataStore {
        .nonPersistent()
    }

    /// Existing account data stays untouched until the caller saves the returned identifier.
    @MainActor
    public static func persist(cookies: [HTTPCookie]) async throws -> UUID {
        let identifier = UUID()
        let store = WKWebsiteDataStore(forIdentifier: identifier)
        do {
            for cookie in cookies {
                try Task.checkCancellation()
                await store.httpCookieStore.setCookie(cookie)
            }
            try Task.checkCancellation()
            return identifier
        } catch {
            await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
            throw error
        }
    }
}
