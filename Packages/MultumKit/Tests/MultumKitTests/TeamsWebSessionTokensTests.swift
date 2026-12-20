import Foundation
import Testing
import WebKit
import JavaScriptCore
@testable import MultumProviders

private func exchangeJWT(audience: String, expiry: Double = Date().timeIntervalSince1970 + 3600, marker: String = "") -> String {
    let payload = try! JSONSerialization.data(withJSONObject: ["aud": audience, "exp": expiry, "marker": marker])
    return "header." + payload.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") + ".signature"
}

private final class TeamsExchangeMock: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var accepted = ""
    nonisolated(unsafe) static var returned = ""
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, data) = Self.lock.withLock { () -> (Int, Data) in
            Self.requests.append(request)
            let success = request.value(forHTTPHeaderField: "Authorization") == "Bearer " + Self.accepted
            let json: [String: Any] = success ? ["tokens": ["skypeToken": Self.returned]] : ["error": "invalid_token"]
            return (success ? 200 : 401, try! JSONSerialization.data(withJSONObject: json))
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("Teams authsvc exchange", .serialized)
struct TeamsWebSessionTokensTests {
    @Test("The actual extraction script finds Spaces tokens in deeply nested JSON-string cache records")
    @MainActor func encodedMSALCache() throws {
        let context = try #require(JSContext())
        let bearer = exchangeJWT(audience: "https://api.spaces.skype.com")
        context.setObject(bearer, forKeyedSubscript: "testBearer" as NSString)
        context.evaluateScript("""
            var result = null, failure = null;
            const nested = JSON.stringify({value: JSON.stringify({cache: {entry: {value: JSON.stringify({secret: testBearer, target: 'https://api.spaces.skype.com/.default'})}}})});
            const store = {length: 1, key: () => 'msal-cache', getItem: () => nested};
            const window = {localStorage: store, sessionStorage: {length: 0}, location: {host: 'teams.cloud.microsoft'}};
            const cookieSkypeToken = '', cookieBearerTokens = [], rejectedSkypeToken = '';
            const setTimeout = f => f();
            const fetch = async () => ({ok: false, status: 401, json: async () => ({error: 'invalid_token'})});
            const AbortSignal = {timeout: () => null};
            """)
        context.evaluateScript("(async () => {" + TeamsWebSessionTokens.extractionScript + "})().then(value => result = value).catch(error => failure = String(error));")
        #expect(context.exception == nil)
        #expect(context.objectForKeyedSubscript("failure")?.isNull == true)
        let raw = try #require(context.objectForKeyedSubscript("result")?.toString())
        let data = try #require(raw.data(using: .utf8))
        let result = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(result["mtToken"] as? String == bearer)
        #expect((result["bearerCandidates"] as? [String])?.contains(bearer) == true)
    }

    @Test("Teams sign-in reads HttpOnly Skype and encoded Spaces bearer cookies")
    @MainActor func signInCookies() async throws {
        let skype = exchangeJWT(audience: "chat")
        let bearer = exchangeJWT(audience: "https://api.spaces.skype.com")
        func cookie(_ name: String, _ value: String, domain: String = ".teams.microsoft.com") throws -> HTTPCookie {
            try #require(HTTPCookie(properties: [.name: name, .value: value, .domain: domain, .path: "/", HTTPCookiePropertyKey("HttpOnly"): "TRUE"]))
        }
        let tokens = TeamsWebSessionTokens.tokensFromCookies([
            try cookie("skypetoken_asm", skype, domain: ".asyncgw.teams.microsoft.com"),
            try cookie("authtoken", "Bearer%3D" + bearer)
        ])
        #expect(tokens.skypeToken == skype)
        #expect(tokens.bearerTokens == [bearer])
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        await configuration.websiteDataStore.httpCookieStore.setCookie(try cookie("skypetoken_asm", skype))
        let extracted = await TeamsWebSessionTokens.extract(in: view)
        #expect(extracted.skypeToken == skype)
        #expect(TeamsWebSessionTokens.tokensFromCookies([try cookie("skypetoken_asm", skype)], rejecting: skype).skypeToken == nil)
        #expect(TeamsWebSessionTokens.tokensFromCookies([try cookie("skypetoken_asm", exchangeJWT(audience: "chat", expiry: 1))]).skypeToken == nil)
        #expect(TeamsWebSessionTokens.tokensFromCookies([try cookie("skypetoken_asm", skype, domain: "teams.microsoft.com.example.invalid")]).skypeToken == nil)
        #expect(TeamsWebSessionTokens.tokensFromCookies([try cookie("authtoken", exchangeJWT(audience: "https://graph.microsoft.com"))]).bearerTokens.isEmpty)
    }

    @Test("Exchange accepts only live Skype Spaces audiences, deduplicating matching candidates")
    @MainActor func candidateAudience() {
        let valid = exchangeJWT(audience: "https://api.spaces.skype.com")
        let alias = exchangeJWT(audience: "cc15fd57-2c6c-4117-a88c-83b1d56b4bbe")
        let candidates = TeamsWebSessionTokens.exchangeCandidates([
            exchangeJWT(audience: "https://graph.microsoft.com"),
            exchangeJWT(audience: "https://presence.teams.microsoft.com"),
            exchangeJWT(audience: "https://api.spaces.skype.com.attacker.invalid"),
            exchangeJWT(audience: "https://api.spaces.skype.com", expiry: 1),
            "opaque", valid, valid, alias
        ])
        #expect(candidates == [valid, alias])
    }

    @Test("A rejected eligible token falls through to another eligible candidate, never Graph")
    @MainActor func exchangeFallback() async throws {
        let first = exchangeJWT(audience: "https://api.spaces.skype.com", marker: "first")
        let second = exchangeJWT(audience: "https://api.spaces.skype.com", marker: "second")
        let graph = exchangeJWT(audience: "https://graph.microsoft.com")
        let skype = exchangeJWT(audience: "chat", marker: "result")
        TeamsExchangeMock.lock.withLock {
            TeamsExchangeMock.requests = []; TeamsExchangeMock.accepted = second; TeamsExchangeMock.returned = skype
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TeamsExchangeMock.self]
        let transport = URLSession(configuration: configuration)
        defer { transport.invalidateAndCancel() }
        let result = await TeamsWebSessionTokens.fetchSkypeTokenFromAuthSvc(bearerTokens: [graph, first, first, second], rejecting: nil, transport: transport)
        #expect(result?.skypeToken == skype)
        let requests = TeamsExchangeMock.lock.withLock { TeamsExchangeMock.requests }
        #expect(requests.count == 4)
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") != "Bearer " + graph })
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Content-Type") == "application/json" })
        let rejected = await TeamsWebSessionTokens.fetchSkypeTokenFromAuthSvc(bearerTokens: [second], rejecting: skype, transport: transport)
        #expect(rejected == nil)
        TeamsExchangeMock.lock.withLock { TeamsExchangeMock.returned = exchangeJWT(audience: "chat", expiry: 1) }
        let expired = await TeamsWebSessionTokens.fetchSkypeTokenFromAuthSvc(bearerTokens: [second], rejecting: nil, transport: transport)
        #expect(expired == nil)
    }

    @Test("Auth diagnostics expose codes only and suppress arbitrary server text")
    @MainActor func safeDiagnostics() {
        #expect(TeamsWebSessionTokens.safeAuthError(["error_codes": [50076], "error_description": "secret"]) == "AADSTS50076")
        #expect(TeamsWebSessionTokens.safeAuthError(["error": ["code": "invalid_token", "message": "secret"]]) == "invalid_token")
        #expect(TeamsWebSessionTokens.safeAuthError(["error": "user@example.com token=secret"]) == "unclassified")
    }
}
