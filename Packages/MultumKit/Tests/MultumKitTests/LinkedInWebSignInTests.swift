#if os(macOS)
import Foundation
import Testing
import WebKit
@testable import MultumProviders

@MainActor
@Suite("LinkedIn interactive sign-in")
struct LinkedInWebSignInTests {
    private func probe(url: String, html: String) async throws -> String {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        view.loadHTMLString("<html><body>\(html)<div id='ready'></div></body></html>", baseURL: URL(string: url))
        for _ in 0..<100 {
            if (try? await view.evaluateJavaScript("Boolean(document.getElementById('ready'))")) as? Bool == true {
                return try #require(try await view.evaluateJavaScript(LinkedInWebSignIn.probeScript) as? String)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw NSError(domain: "LinkedIn fixture timeout", code: 1)
    }

    @Test("Google identity pages and lookalike hosts cannot complete LinkedIn sign-in")
    func rejectsOtherHosts() async throws {
        let shell = "<div class='msg-conversations-container'><div class='msg-conversation-listitem'>Chat</div></div>"
        #expect(try await probe(url: "https://accounts.google.com/messaging/", html: shell) == "waiting")
        #expect(try await probe(url: "https://www.linkedin.com.example.com/messaging/", html: shell) == "waiting")
    }

    @Test("Email, password and checkpoint steps cannot complete sign-in even with stale chat DOM")
    func rejectsIncompleteLogin() async throws {
        let shell = "<div class='msg-conversation-listitem'>Old chat</div>"
        for field in ["email", "password"] {
            #expect(try await probe(url: "https://www.linkedin.com/messaging/", html: shell + "<input type='\(field)'>") == "waiting")
        }
        #expect(try await probe(url: "https://www.linkedin.com/checkpoint/challenge/", html: shell) == "waiting")
        #expect(try await probe(url: "https://www.linkedin.com/login", html: shell) == "waiting")
    }

    @Test("A loaded messaging shell is distinguished from rendered chat rows and busy skeletons")
    func acceptsMessagingShell() async throws {
        #expect(try await probe(url: "https://www.linkedin.com/messaging/", html: "<div class='msg-conversations-container'></div>") == "shell")
        #expect(try await probe(url: "https://www.linkedin.com/messaging/thread/123/", html: "<div class='msg-conversation-listitem'>Chat</div>") == "ready")
        #expect(try await probe(url: "https://www.linkedin.com/messaging/", html: "<ul class='msg-conversations-container__conversations-list'><li>Chat</li></ul>") == "ready")
        #expect(try await probe(url: "https://www.linkedin.com/messaging/", html: "<div class='msg-conversations-container' aria-busy='true'><div class='msg-conversation-listitem'>Skeleton</div></div>") == "shell")
        #expect(try await probe(url: "https://www.linkedin.com/messaging/", html: "Loading") == "loading")
        #expect(try await probe(url: "https://www.linkedin.com/feed/", html: "<nav>Feed</nav>") == "loading")
    }

    @Test("API cookie selection excludes login paths and chooses the most specific matching domain")
    func selectsAPICookies() throws {
        func cookie(_ name: String, value: String, domain: String, path: String) throws -> HTTPCookie {
            try #require(HTTPCookie(properties: [.name: name, .value: value, .domain: domain, .path: path]))
        }
        let root = try cookie("JSESSIONID", value: "root", domain: ".linkedin.com", path: "/")
        let api = try cookie("JSESSIONID", value: "api", domain: "www.linkedin.com", path: "/")
        let login = try cookie("JSESSIONID", value: "login", domain: "www.linkedin.com", path: "/checkpoint")
        let foreign = try cookie("li_at", value: "foreign", domain: "accounts.linkedin.com", path: "/")
        let selected = LinkedInWebSignIn.sessionCookies([api, login, root, foreign])
        #expect(selected["JSESSIONID"] == "api")
        #expect(selected["li_at"] == nil)
        #expect(!LinkedInWebSignIn.hasSessionCookies([api, foreign]))
    }

    @Test("Only unexpired LinkedIn authentication cookies qualify; guest and Google cookies do not")
    func validatesCookieScope() throws {
        func cookie(_ name: String, domain: String = ".linkedin.com", expires: Date? = nil) throws -> HTTPCookie {
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: "test", .domain: domain, .path: "/"]
            if let expires { properties[.expires] = expires }
            return try #require(HTTPCookie(properties: properties))
        }
        let session = try cookie("JSESSIONID")
        #expect(!LinkedInWebSignIn.hasSessionCookies([session]))
        #expect(!LinkedInWebSignIn.hasSessionCookies([try cookie("li_at", domain: ".google.com"), session]))
        #expect(!LinkedInWebSignIn.hasSessionCookies([try cookie("li_at", expires: Date.distantPast), session]))
        #expect(LinkedInWebSignIn.hasSessionCookies([try cookie("li_at"), session]))
    }

    @Test("Cookie signature requires a valid li_at and JSESSIONID pair and changes when cookies rotate")
    func tracksSessionCookieSignature() throws {
        func cookie(_ name: String, value: String) throws -> HTTPCookie {
            try #require(HTTPCookie(properties: [.name: name, .value: value, .domain: "www.linkedin.com", .path: "/"]))
        }
        let jsession1 = try cookie("JSESSIONID", value: "ajax:1")
        let jsession2 = try cookie("JSESSIONID", value: "ajax:2")
        let liAt1 = try cookie("li_at", value: "token-1")
        let liAt2 = try cookie("li_at", value: "token-2")

        #expect(LinkedInWebSignIn.sessionCookieSignature([jsession1]) == nil)
        #expect(LinkedInWebSignIn.sessionCookieSignature([liAt1]) == nil)

        let sig1 = try #require(LinkedInWebSignIn.sessionCookieSignature([liAt1, jsession1]))
        let sig2 = try #require(LinkedInWebSignIn.sessionCookieSignature([liAt2, jsession1]))
        let sig3 = try #require(LinkedInWebSignIn.sessionCookieSignature([liAt1, jsession2]))
        #expect(sig1 != sig2)
        #expect(sig1 != sig3)
    }
}
#endif
