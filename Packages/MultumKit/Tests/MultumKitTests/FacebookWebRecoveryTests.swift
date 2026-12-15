#if os(macOS)
import Foundation
import Testing
import WebKit
@testable import MultumProviders

@MainActor
private final class RecoveryRecorder: NSObject, WKScriptMessageHandler {
    var messages: [[String: Any]] = []
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if let value = message.body as? [String: Any] { messages.append(value) }
    }
}

@MainActor
@Suite("Facebook web history recovery")
struct FacebookWebRecoveryTests {
    private func fixture(userID: String = "123", expectedID: String = "123", authority: String = "80", host: String = "www.facebook.com") async throws -> (WKWebView, RecoveryRecorder) {
        let recorder = RecoveryRecorder()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(recorder, name: FacebookWebRecoveryScripts.handlerName)
        configuration.userContentController.addUserScript(WKUserScript(source: FacebookWebRecoveryScripts.capture(expectedUserID: expectedID), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1000, height: 700), configuration: configuration)
        webView.loadHTMLString("""
        <html><body><script>
        const bytes = () => new Uint8Array(32).fill(7);
        window.state = { authorityLevel: '\(authority)', deviceId: '10', backupId: '20',
          epochStoragePublicKeyBlob: bytes(), epochStoragePrivateKeyBlob: bytes(), mailboxRootKeyBlob: bytes(), ocmfClientStateBlob: bytes() };
        window.epochs = [{ epochId: '30', backupId: '20', epochRootKeyBlob: bytes(), epochAnonIdBlob: new TextEncoder().encode('12345') },
                         { epochId: '31', backupId: '999', epochRootKeyBlob: bytes(), epochAnonIdBlob: new TextEncoder().encode('67890') }];
        window.require = name => ({
          CurrentUserInitialData: { USER_ID: '\(userID)' }, I64: { to_string: v => String(v) },
          EBDeps: { getDeps: () => ({ getLSDB: async () => ({ tables: {secure_encrypted_backups_client_state:'state', secure_encrypted_backups_epochs:'epochs'} }) }) },
          ReQL: { fromTableAscending: t => t, firstAsync: async () => window.state, toArrayAsync: async () => window.epochs }
        })[name];
        </script><div id="ready"></div></body></html>
        """, baseURL: URL(string: "https://\(host)/messages/"))
        for _ in 0..<100 {
            if (try? await webView.evaluateJavaScript("Boolean(document.querySelector('#ready'))")) as? Bool == true { return (webView, recorder) }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw NSError(domain: "FacebookWebRecoveryTests", code: 1)
    }

    private func wait(_ recorder: RecoveryRecorder, kind: String) async throws -> [String: Any] {
        for _ in 0..<150 {
            if let value = recorder.messages.first(where: { $0["kind"] as? String == kind }) { return value }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw NSError(domain: "FacebookWebRecoveryTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Expected recovery event was not received"])
    }

    @Test("Exports only confirmed device keys and epochs for the selected account and backup")
    func confirmedKeyExport() async throws {
        let (webView, recorder) = try await fixture()
        defer { webView.configuration.userContentController.removeScriptMessageHandler(forName: FacebookWebRecoveryScripts.handlerName) }
        let value = try await wait(recorder, kind: "keys")
        #expect(value["userID"] as? String == "123")
        let device = try #require(value["device"] as? [String: Any])
        #expect(device["id"] as? String == "10")
        #expect(device["backup_id"] as? String == "20")
        let epochs = try #require(device["epochs"] as? [String: Any])
        #expect(Set(epochs.keys) == ["30"])
        #expect(Data(base64Encoded: try #require(device["mailbox_root_key"] as? String))?.count == 32)
        _ = try await webView.evaluateJavaScript("window.__multumMessengerHistoryRecovery.stop()")
    }

    @Test("A web session for another Facebook identity cannot export recovery keys")
    func accountMismatch() async throws {
        let (webView, recorder) = try await fixture(userID: "456")
        defer { webView.configuration.userContentController.removeScriptMessageHandler(forName: FacebookWebRecoveryScripts.handlerName) }
        let value = try await wait(recorder, kind: "status")
        // The document-start probe may report loading before the page initializes.
        for _ in 0..<100 {
            if recorder.messages.contains(where: { $0["state"] as? String == "wrongAccount" }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(value["kind"] as? String == "status")
        #expect(recorder.messages.contains(where: { $0["state"] as? String == "wrongAccount" }))
        #expect(!recorder.messages.contains(where: { $0["kind"] as? String == "keys" }))
    }

    @Test("Draft recovery state is withheld until Meta confirms it")
    func draftKeysAreNotRestored() async throws {
        let (webView, recorder) = try await fixture(authority: "20")
        defer { webView.configuration.userContentController.removeScriptMessageHandler(forName: FacebookWebRecoveryScripts.handlerName) }
        for _ in 0..<100 {
            if recorder.messages.contains(where: { $0["state"] as? String == "waiting" }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!recorder.messages.contains(where: { $0["kind"] as? String == "keys" }))
        _ = try await webView.evaluateJavaScript("window.state.authorityLevel='80';window.__multumMessengerHistoryRecovery.retry()")
        _ = try await wait(recorder, kind: "keys")
    }

    @Test("Recovery key access is never installed on unrelated origins")
    func rejectsUnrelatedOrigin() async throws {
        let (webView, recorder) = try await fixture(host: "example.com")
        defer { webView.configuration.userContentController.removeScriptMessageHandler(forName: FacebookWebRecoveryScripts.handlerName) }
        let installed = try await webView.evaluateJavaScript("Boolean(window.__multumMessengerHistoryRecovery)")
        #expect(installed as? Bool == false)
        #expect(recorder.messages.isEmpty)
    }
}
#endif
