import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

@Suite("Teams Session Renewal")
struct TeamsSessionRenewalTests {
    private func jwt(expiry: Double) -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["exp": expiry])
        return "header." + data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") + ".signature"
    }

    @Test("Renewal starts five minutes before expiry and handles invalid JWTs")
    func expiration() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(!TeamsSessionRenewal.needsRenewal(jwt(expiry: 1_000_301), now: now))
        #expect(TeamsSessionRenewal.needsRenewal(jwt(expiry: 1_000_300), now: now))
        #expect(TeamsSessionRenewal.needsRenewal(jwt(expiry: 999_999), now: now))
        #expect(TeamsSessionRenewal.needsRenewal("malformed", now: now))
        #expect(TeamsSessionRenewal.needsRenewal(nil, now: now))
    }

    @Test("Interactive completion rejects expired, missing and malformed session tokens")
    func interactiveTokenValidation() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(TeamsSessionRenewal.hasUsableSignInToken(jwt(expiry: 1_000_001), now: now))
        #expect(!TeamsSessionRenewal.hasUsableSignInToken(jwt(expiry: 1_000_000), now: now))
        #expect(!TeamsSessionRenewal.hasUsableSignInToken(jwt(expiry: 999_999), now: now))
        #expect(!TeamsSessionRenewal.hasUsableSignInToken(nil, now: now))
        #expect(!TeamsSessionRenewal.hasUsableSignInToken("stale-cache", now: now))
        #expect(TeamsSessionRenewal.isTeamsHost("teams.cloud.microsoft"))
        #expect(!TeamsSessionRenewal.isTeamsHost("login.microsoftonline.com"))
        #expect(!TeamsSessionRenewal.isTeamsHost("teams.cloud.microsoft.example.org"))
    }

    @Test("Expired interactive sign-in resets only its browser store and preserves saved credentials")
    @MainActor func expiredInteractiveSessionResetsAccountStore() async throws {
        let keychain = KeychainStore(inMemoryOnly: true)
        let other = UUID()
        let expired = AccountCredentials(cookies: ["_teams_skypetoken": jwt(expiry: Date().timeIntervalSince1970 - 1)])
        let otherCredentials = AccountCredentials(cookies: ["keep": "other-account"])
        try keychain.save(expired, for: account.id)
        try keychain.save(otherCredentials, for: other)
        var resetIDs: [UUID] = []
        await TeamsSessionRenewal().prepareInteractiveSignIn(account: account, keychain: keychain) { resetIDs.append($0) }
        #expect(resetIDs == [account.id])
        #expect(keychain.load(for: account.id) == expired)
        #expect(keychain.load(for: other) == otherCredentials)
    }

    @Test("Healthy sessions keep their browser state while failed renewal requires fresh sign-in")
    @MainActor func interactiveResetFollowsSessionHealth() async throws {
        let keychain = KeychainStore(inMemoryOnly: true)
        let current = AccountCredentials(cookies: ["_teams_skypetoken": jwt(expiry: Date().timeIntervalSince1970 + 120)])
        try keychain.save(current, for: account.id)
        let renewal = TeamsSessionRenewal { _, _, _ in
            throw ProviderError.authenticationFailed("Simulated rejected session")
        }
        var resets = 0
        await renewal.prepareInteractiveSignIn(account: account, keychain: keychain) { _ in resets += 1 }
        #expect(resets == 0)
        do {
            _ = try await renewal.credentials(account: account, supplied: current, force: true, keychain: keychain)
            Issue.record("Rejected session must fail renewal")
        } catch {}
        await renewal.prepareInteractiveSignIn(account: account, keychain: keychain) { _ in resets += 1 }
        #expect(resets == 1)
    }

    private let account = Account(providerID: .teams, displayName: "Test", accountIdentifier: "test")

    @Test("Pre-expiry refresh failures do not interrupt a still-valid Teams session")
    @MainActor func validTokenSurvivesRefreshFailure() async throws {
        actor Counter { var calls = 0; func increment() { calls += 1 } }
        let counter = Counter()
        let keychain = KeychainStore(inMemoryOnly: true)
        let current = AccountCredentials(cookies: ["_teams_skypetoken": jwt(expiry: Date().timeIntervalSince1970 + 120)])
        try keychain.save(current, for: account.id)
        let renewal = TeamsSessionRenewal { _, _, _ in
            await counter.increment()
            throw ProviderError.authenticationFailed("Simulated silent renewal failure")
        }
        let result = try await renewal.credentials(account: account, supplied: current, force: false, keychain: keychain)
        #expect(result == current)
        // A server-rejected token still requires renewal and propagates its failure.
        do {
            _ = try await renewal.credentials(account: account, supplied: current, force: true, keychain: keychain)
            Issue.record("A rejected token must not be reused")
        } catch {}
        #expect(await counter.calls == 1)
        // Subsequent ordinary reads continue during backoff until actual expiry.
        #expect(try await renewal.credentials(account: account, supplied: current, force: false, keychain: keychain) == current)
        #expect(await counter.calls == 1)
    }

    @Test("Actually expired tokens never fall back to failed credentials")
    @MainActor func expiredTokenCannotBeReused() async throws {
        let keychain = KeychainStore(inMemoryOnly: true)
        let expired = AccountCredentials(cookies: ["_teams_skypetoken": jwt(expiry: Date().timeIntervalSince1970 - 1)])
        try keychain.save(expired, for: account.id)
        let renewal = TeamsSessionRenewal { _, _, _ in
            throw ProviderError.authenticationFailed("Simulated silent renewal failure")
        }
        do {
            _ = try await renewal.credentials(account: account, supplied: expired, force: false, keychain: keychain)
            Issue.record("An expired session requires a successful renewal")
        } catch {}
    }

    @Test("A rejected read retries once with renewed credentials")
    func retry401() async throws {
        let provider = TeamsProvider { _, credentials, force in
            var result = credentials
            result.cookies["test"] = force ? "renewed" : "initial"
            return result
        }
        let result: String = try await provider.readWithRenewal(account: account, credentials: .empty) { credentials in
            guard credentials.cookies["test"] == "renewed" else {
                throw ProviderError.authenticationFailed("Teams HTTP 401")
            }
            return "success"
        }
        #expect(result == "success")
    }

    @Test("Repeated 401 stops after the single renewal attempt")
    func boundsRetry() async {
        actor Counter {
            var count = 0
            func increment() { count += 1 }
        }
        let calls = Counter()
        let provider = TeamsProvider { _, credentials, _ in
            await calls.increment()
            return credentials
        }
        do {
            let _: String = try await provider.readWithRenewal(account: account, credentials: .empty) { _ in
                throw ProviderError.authenticationFailed("Teams HTTP 401")
            }
            Issue.record("Expected authentication failure")
        } catch {}
        #expect(await calls.count == 2) // preflight + one forced renewal
    }

    @Test("403 permission errors do not force session renewal")
    func doesNotRetry403() async {
        let provider = TeamsProvider { _, credentials, force in
            #expect(!force)
            return credentials
        }
        do {
            let _: String = try await provider.readWithRenewal(account: account, credentials: .empty) { _ in
                throw ProviderError.authenticationFailed("Teams HTTP 403")
            }
            Issue.record("Expected permission failure")
        } catch {}
    }

    @Test("Concurrent callers reuse the latest saved token without opening a browser")
    @MainActor func usesSavedToken() async throws {
        let keychain = KeychainStore(inMemoryOnly: true)
        let fresh = AccountCredentials(cookies: ["_teams_skypetoken": jwt(expiry: Date().timeIntervalSince1970 + 3600)])
        try keychain.save(fresh, for: account.id)
        let old = AccountCredentials(cookies: ["_teams_skypetoken": jwt(expiry: 1)])
        let updated = try await TeamsSessionRenewal.shared.credentials(account: account, supplied: old, force: true, keychain: keychain)
        #expect(updated == fresh)
    }
}
