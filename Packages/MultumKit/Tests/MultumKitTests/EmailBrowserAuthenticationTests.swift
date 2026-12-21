import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

@Suite("Email browser authorization")
struct EmailBrowserAuthenticationTests {
    func callback(_ request: BrowserSignInRequest, state: String? = nil, code: String = "code+/= &") -> URL {
        var components = URLComponents(url: request.redirectURI, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "state", value: state ?? request.state), URLQueryItem(name: "code", value: code)]
        return components.url!
    }
    @Test("OAuth callbacks bind the state and exact redirect; token exchange preserves encoded codes")
    func oauthCallbacks() throws {
        let request = try BrowserSignInRequest(service: "google", clientID: "multum.apps.googleusercontent.com", redirectURI: URL(string: "http://127.0.0.1:5000/oauth2redirect")!)
        let good = callback(request)
        #expect(try request.authorizationCode(callback: good) == "code+/= &")
        #expect(throws: ProviderError.self) { try request.authorizationCode(callback: callback(request, state: "wrong")) }
        let wrongHost = URL(string: good.absoluteString.replacingOccurrences(of: "127.0.0.1", with: "example.com"))!
        #expect(throws: ProviderError.self) { try request.authorizationCode(callback: wrongHost) }
        let wrongPath = URL(string: good.absoluteString.replacingOccurrences(of: "/oauth2redirect?", with: "/other?"))!
        #expect(throws: ProviderError.self) { try request.authorizationCode(callback: wrongPath) }
        #expect(throws: ProviderError.self) { try request.authorizationCode(callback: URL(string: good.absoluteString + "&code=duplicate")!) }
        let token = try request.tokenRequest(callback: good, clientSecret: "desktop+secret")
        #expect(token.url?.host == "oauth2.googleapis.com")
        var form = URLComponents(); form.percentEncodedQuery = String(decoding: token.httpBody!, as: UTF8.self)
        #expect(form.queryItems?.first { $0.name == "code" }?.value == "code+/= &")
        #expect(form.queryItems?.first { $0.name == "code_verifier" }?.value == request.verifier)
        let authorization = URLComponents(url: request.authorizationURL, resolvingAgainstBaseURL: false)!
        #expect(authorization.queryItems?.first { $0.name == "code_challenge_method" }?.value == "S256")
        #expect(!request.authorizationURL.absoluteString.contains(request.verifier))
        let second = try BrowserSignInRequest(service: "google", clientID: request.clientID, redirectURI: request.redirectURI)
        #expect(second.state != request.state)
        #expect(second.verifier != request.verifier)
    }
    @Test("Microsoft uses delegated Graph mail access and its own refresh endpoint")
    func microsoft() throws {
        let request = try BrowserSignInRequest(service: "microsoft", clientID: UUID().uuidString, redirectURI: URL(string: "multum-mail://oauth2redirect")!)
        #expect(request.authorizationURL.host == "login.microsoftonline.com")
        let query = URLComponents(url: request.authorizationURL, resolvingAgainstBaseURL: false)!.queryItems!
        #expect(query.first { $0.name == "scope" }?.value?.contains("Mail.Send") == true)
        #expect(query.first { $0.name == "scope" }?.value?.contains("offline_access") == true)
        let refresh = try OAuthSession.refreshRequest(configuration: .microsoftMail, credentials: AccountCredentials(secrets: ["clientID": request.clientID, "refreshToken": "refresh"]))
        #expect(refresh.url?.host == "login.microsoftonline.com")
        #expect(refresh.value(forHTTPHeaderField: "Authorization") == nil)
        let google = EmailProvider().browserSignInOptions.first { $0.id == "google" }!
        #expect(try google.customRedirectURI(clientID: "123.apps.googleusercontent.com").scheme == "com.googleusercontent.apps.123")
        #expect(throws: ProviderError.self) { try google.customRedirectURI(clientID: "not a client ID") }
    }
    @Test("Gmail multipart API messages preserve sender grouping and reply headers")
    func gmailParsing() throws {
        let json: [String: Any] = ["id": "abc", "payload": ["mimeType": "multipart/alternative", "headers": [
            ["name": "From", "value": "Anna <anna@example.com>"], ["name": "Subject", "value": "Meeting"],
            ["name": "Message-ID", "value": "<message@example.com>"], ["name": "In-Reply-To", "value": "<parent@example.com>"],
            ["name": "References", "value": "<root@example.com> <parent@example.com>"]],
            "parts": [["mimeType": "text/plain", "body": ["data": Data("Hello from Gmail".utf8).base64EncodedString()]]]]]
        let message = try #require(EmailOAuthAPI.googleEnvelope(json))
        #expect(message.senderAddress == "anna@example.com")
        #expect(message.bodyText == "Hello from Gmail")
        #expect(message.uid == "gmail-abc")
        #expect(message.inReplyTo == "<parent@example.com>")
        #expect(message.references.count == 2)
    }
    @Test("Graph messages retain mail IDs, text, sender and reply tree")
    func graphParsing() throws {
        let message = try #require(EmailOAuthAPI.microsoftEnvelope(["id": "opaque/id", "from": ["emailAddress": ["address": "ANNA@example.com", "name": "Anna"]],
            "subject": "Subject", "receivedDateTime": "2026-12-21T10:00:00Z", "internetMessageId": "<message@example.com>",
            "internetMessageHeaders": [["name": "In-Reply-To", "value": "<parent@example.com>"]], "body": ["content": "Text"]]))
        #expect(message.senderAddress == "anna@example.com")
        #expect(message.messageID == "<message@example.com>")
        #expect(message.inReplyTo == "<parent@example.com>")
        #expect(message.bodyText == "Text")
        #expect(EmailOAuthAPI.pathID("opaque/id") == "opaque%2Fid")
    }
    @Test("MIME sends retain attachment bytes and threading without header injection")
    func mime() throws {
        let data = try EmailOAuthAPI.mimeMessage(from: "me@example.com", to: "anna@example.com", subject: "Привет", body: "Body", messageID: "<id@example.com>", inReplyTo: "<parent@example.com>", references: ["<parent@example.com>"], attachments: [("file.bin", "application/octet-stream", Data([0, 1, 2, 255]))])
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("In-Reply-To: <parent@example.com>"))
        #expect(text.contains("AAEC/w=="))
        #expect(text.contains("Subject: =?UTF-8?B?"))
        #expect(throws: ProviderError.self) {
            try EmailOAuthAPI.mimeMessage(from: "me@example.com", to: "anna@example.com\r\nBcc: other@example.com", subject: "subject", body: "body", messageID: "id", inReplyTo: nil, references: [], attachments: [])
        }
    }
}
