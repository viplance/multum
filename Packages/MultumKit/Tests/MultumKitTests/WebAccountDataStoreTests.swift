import Foundation
import Testing
import WebKit
@testable import MultumProviders

@Suite("Isolated web sign-in")
struct WebAccountDataStoreTests {
    @Test("Sign-in attempts are independent ephemeral browsers")
    @MainActor func freshAttempts() {
        let first = WebAccountDataStore.freshSignIn()
        let second = WebAccountDataStore.freshSignIn()
        #expect(!first.isPersistent)
        #expect(!second.isPersistent)
        #expect(first !== second)
    }

    @Test("Existing accounts retain their original browser store until a completed sign-in is saved")
    func legacyAccountStore() {
        let accountID = UUID()
        #expect(WebAccountDataStore.identifier(accountID: accountID, cookies: [:]) == accountID)
        #expect(WebAccountDataStore.identifier(accountID: accountID, cookies: [WebAccountDataStore.identifierKey: "invalid"]) == accountID)
    }

    @Test("Completed sign-in selects only the saved account's new browser store")
    func savedAccountIsolation() {
        let first = UUID(), second = UUID(), newStore = UUID()
        #expect(WebAccountDataStore.identifier(accountID: first, cookies: [WebAccountDataStore.identifierKey: newStore.uuidString]) == newStore)
        #expect(WebAccountDataStore.identifier(accountID: second, cookies: [:]) == second)
        #expect(WebAccountDataStore.identifier(accountID: first, cookies: [:]) == first)
    }

    @Test("A completed sign-in persists cookies in its new store without altering the previous account store")
    @MainActor func persistedSessionCookies() async throws {
        let accountID = UUID()
        let previous = WebAccountDataStore.saved(accountID: accountID, cookies: [:])
        let cookie = try #require(HTTPCookie(properties: [
            .name: "session-test", .value: "new-session", .domain: "signin.example.invalid", .path: "/",
            .secure: "TRUE", .expires: Date().addingTimeInterval(3600)
        ]))
        let identifier = try await WebAccountDataStore.persist(cookies: [cookie])
        let selected = WebAccountDataStore.saved(accountID: accountID, cookies: [WebAccountDataStore.identifierKey: identifier.uuidString])
        let saved = await selected.httpCookieStore.allCookies()
        let untouched = await previous.httpCookieStore.allCookies()
        await selected.removeData(ofTypes: [WKWebsiteDataTypeCookies], modifiedSince: .distantPast)
        #expect(identifier != accountID)
        #expect(saved.contains { $0.name == "session-test" && $0.value == "new-session" })
        #expect(untouched.isEmpty)
    }
}
