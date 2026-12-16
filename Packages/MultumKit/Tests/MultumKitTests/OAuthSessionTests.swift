import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

private final class OAuthMockProtocol: URLProtocol, @unchecked Sendable {
    final class State: @unchecked Sendable {
        let lock = NSLock()
        var handler: ((URLRequest) throws -> (Int, Data))?
        func respond(_ request: URLRequest) throws -> (Int, Data) {
            lock.lock(); defer { lock.unlock() }
            return try handler!(request)
        }
    }
    static let state = State()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.state.respond(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

@Suite("OAuth Renewal", .serialized)
struct OAuthSessionTests {
    let account = Account(providerID: .googleChat, displayName: "Test", accountIdentifier: "test")
    let original = AccountCredentials(secrets: ["accessToken": "old", "refreshToken": "refresh+token&", "clientID": "client", "unrelatedKey": "keep"])

    @Test("Refresh request encodes secrets and supports public and confidential clients")
    func requestEncoding() throws {
        let google = try OAuthSession.refreshRequest(configuration: .google, credentials: original)
        #expect(String(decoding: google.httpBody!, as: UTF8.self).contains("refresh%2Btoken%26"))
        #expect(google.value(forHTTPHeaderField: "Authorization") == nil)
        var confidential = original
        confidential.secrets["clientSecret"] = "secret"
        let zoom = try OAuthSession.refreshRequest(configuration: .zoom, credentials: confidential)
        #expect(zoom.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("client:secret".utf8).base64EncodedString())
        #expect(throws: (any Error).self) { try OAuthSession.refreshRequest(configuration: .google, credentials: .empty) }
    }

    private func fixture(handler: @escaping (URLRequest) throws -> (Int, Data)) throws -> (OAuthSession, KeychainStore, URLSession) {
        OAuthMockProtocol.state.handler = handler
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OAuthMockProtocol.self]
        let transport = URLSession(configuration: configuration)
        let store = KeychainStore(inMemoryOnly: true)
        try store.save(original, for: account.id)
        return (OAuthSession(configuration: .google, keychain: store, transport: transport), store, transport)
    }

    @Test("401 reads refresh and persist rotated tokens without losing other keys")
    func renewRead() async throws {
        let (oauth, store, transport) = try fixture { request in
            if request.url!.host == "oauth2.googleapis.com" {
                return (200, Data(#"{"access_token":"new","refresh_token":"rotated","expires_in":3600}"#.utf8))
            }
            return (request.value(forHTTPHeaderField: "Authorization") == "Bearer new" ? 200 : 401, Data("{}".utf8))
        }
        defer { transport.invalidateAndCancel() }
        let (_, response) = try await oauth.request(URLRequest(url: URL(string: "https://api.test/read")!), account: account, credentials: original)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let saved = store.load(for: account.id)
        #expect(saved.secrets["accessToken"] == "new")
        #expect(saved.secrets["refreshToken"] == "rotated")
        #expect(saved.secrets["unrelatedKey"] == "keep")
        #expect(Double(saved.secrets["accessTokenExpiresAt"]!)! > Date().timeIntervalSince1970 + 3000)
    }

    @Test("Writes are not replayed after renewal and 403 never triggers renewal")
    func noWriteReplay() async throws {
        let (oauth, store, transport) = try fixture { request in
            if request.url!.host == "oauth2.googleapis.com" { return (200, Data(#"{"access_token":"new","expires_in":3600}"#.utf8)) }
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer old")
            return (401, Data())
        }
        defer { transport.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "https://api.test/send")!)
        request.httpMethod = "POST"
        do { _ = try await oauth.request(request, account: account, credentials: original); Issue.record("Write should require explicit retry") } catch {}
        #expect(store.load(for: account.id).secrets["accessToken"] == "new")
        OAuthMockProtocol.state.handler = { request in
            #expect(request.url!.host == "api.test")
            return (403, Data())
        }
        let (_, response) = try await oauth.request(URLRequest(url: URL(string: "https://api.test/read")!), account: account, credentials: original)
        #expect((response as? HTTPURLResponse)?.statusCode == 403)
    }

    @Test("Concurrent expiry checks use a single refresh and preserve a replacement session")
    func coalescesAndGuardsChanges() async throws {
        let (oauth, store, transport) = try fixture { _ in (200, Data(#"{"access_token":"new","expires_in":3600}"#.utf8)) }
        defer { transport.invalidateAndCancel() }
        async let a = oauth.credentials(account: account, supplied: original, force: true)
        async let b = oauth.credentials(account: account, supplied: original, force: true)
        let pair = try await (a, b)
        #expect(pair.0.secrets["accessToken"] == "new" && pair.1.secrets["accessToken"] == "new")
        try store.save(original, for: account.id)
        OAuthMockProtocol.state.handler = { _ in
            try store.update(for: account.id) { $0.secrets["accessToken"] = "replacement" }
            return (200, Data(#"{"access_token":"stale-result"}"#.utf8))
        }
        do { _ = try await oauth.credentials(account: account, supplied: original, force: true); Issue.record("Replaced session must not be overwritten") } catch {}
        #expect(store.load(for: account.id).secrets["accessToken"] == "replacement")
    }
}
