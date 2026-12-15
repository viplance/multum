#if os(macOS)
import Foundation
import Testing
import WebKit
@testable import MultumProviders

@MainActor
@Suite("Facebook Messenger DOM fallback")
struct FacebookWebScriptsTests {
    private func load(_ body: String) async throws -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 860), configuration: configuration)
        webView.loadHTMLString("<html><body>\(body)<div id='fixture-ready'></div></body></html>", baseURL: nil)
        for _ in 0..<100 {
            if (try? await webView.evaluateJavaScript("Boolean(document.querySelector('#fixture-ready'))")) as? Bool == true {
                return webView
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw NSError(domain: "FacebookWebScriptsTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Fixture failed to load"])
    }

    private func messages(in webView: WKWebView) async throws -> [[String: Any]] {
        let result = try await webView.evaluateJavaScript(FacebookWebScripts.extractMessagesJS)
        let json = try #require(result as? String)
        return try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
    }

    @Test("Reads modern message containers without role=row and ignores sidebar rows")
    func modernMessages() async throws {
        let webView = try await load("""
        <div role="grid"><div role="row"><span dir="auto">Sidebar preview</span></div></div>
        <div role="main"><h3 dir="auto">Chat heading</h3>
          <div data-message-id="mid.1" data-scope="messages_table" id="unstable-render-id">
            <div role="presentation"><span dir="auto"><div dir="auto">Actual message</div></span></div>
          </div>
        </div>
        """)
        let ready = try await webView.evaluateJavaScript(FacebookWebScripts.hasMessagesJS)
        #expect(ready as? Bool == true)
        let items = try await messages(in: webView)
        #expect(items.count == 1)
        #expect(items.first?["remoteID"] as? String == "mid.1")
        #expect(items.first?["body"] as? String == "Actual message")
    }

    @Test("Locked history produces a restore notice without importing placeholder messages")
    func lockedHistory() async throws {
        let webView = try await load("""
        <div role="main">
          <div data-message-id="locked" data-scope="messages_table"><span dir="auto">Message not restored</span></div>
          <div data-message-id="available"><span dir="auto">Recent decrypted message</span></div>
        </div>
        """)
        let items = try await messages(in: webView)
        #expect(items.count == 1)
        #expect(items.first?["remoteID"] as? String == "available")
        let note = try await webView.evaluateJavaScript(FacebookWebScripts.messageStatusJS)
        #expect((note as? String)?.contains("Restore encrypted Messenger messages") == true)
    }

    @Test("Legacy wrappers do not duplicate modern messages and image-only messages survive")
    func wrappersAndMedia() async throws {
        let webView = try await load("""
        <div role="main">
          <div role="row"><div data-message-id="nested"><span dir="auto">One message</span></div></div>
          <div role="row" id="legacy"><span dir="auto">Legacy message</span></div>
          <div data-message-id="photo"><img src="data:image/png;base64,aGVsbG8=" width="80" height="80"></div>
        </div>
        """)
        let items = try await messages(in: webView)
        #expect(items.count == 3)
        #expect(items.compactMap { $0["remoteID"] as? String } == ["nested", "legacy", "photo"])
        let attachments = try #require(items.last?["attachments"] as? [[String: Any]])
        #expect(attachments.first?["kind"] as? String == "image")
        let note = try await webView.evaluateJavaScript(FacebookWebScripts.messageStatusJS)
        #expect(note as? String == "")
    }
}
#endif
