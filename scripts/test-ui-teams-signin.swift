import Cocoa
import ApplicationServices
import Security

// Read-only verifier for a real account. Start with Teams Sign In open in Multum.
// Usage: swift scripts/test-ui-teams-signin.swift <account UUID> [timeout seconds]
func attribute(_ element: AXUIElement, _ key: String) -> Any? {
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(element, key as CFString, &value)
    return value
}
func hasSignIn(_ element: AXUIElement, _ seen: inout Set<CFHashCode>) -> Bool {
    guard seen.count < 5000, seen.insert(CFHash(element)).inserted else { return false }
    let identifier = attribute(element, kAXIdentifierAttribute) as? String ?? ""
    if identifier == "webAuthCloseButton" { return true }
    let role = attribute(element, kAXRoleAttribute) as? String ?? ""
    if ["AXOutline", "AXWebArea", "AXTextArea"].contains(role) { return false }
    return ((attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []).contains { hasSignIn($0, &seen) }
}
func credentials(_ id: UUID) -> [String: String]? {
    var value: CFTypeRef?
    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "enotix.MultumChat.accounts", kSecAttrAccount as String: id.uuidString,
        kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
    guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
          let data = value as? Data,
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    return root["cookies"] as? [String: String]
}
func validToken(_ token: String) -> Bool {
    let parts = token.split(separator: ".")
    guard parts.count == 3 else { return false }
    var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
    guard let data = Data(base64Encoded: payload),
          let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let expiry = claims["exp"] as? Double else { return false }
    return expiry > Date().timeIntervalSince1970
}
@MainActor func run() async -> Int32 {
    guard CommandLine.arguments.count >= 2, let accountID = UUID(uuidString: CommandLine.arguments[1]) else {
        print("FAIL: Supply the real Teams account UUID; no demo accounts are used."); return 1
    }
    guard AXIsProcessTrusted(), NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "com.apple.loginwindow" else {
        print("FAIL: An unlocked macOS session and Accessibility access are required."); return 1
    }
    guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "enotix.MultumChat" }) else {
        print("FAIL: Multum must already be running."); return 1
    }
    let root = AXUIElementCreateApplication(app.processIdentifier)
    var initialSeen: Set<CFHashCode> = []
    guard hasSignIn(root, &initialSeen), let before = credentials(accountID) else {
        print("FAIL: Open Teams Sign In for this saved account before starting the test."); return 1
    }
    let originalToken = before["_teams_skypetoken"] ?? ""
    let originalStore = before["_multum_web_store_id"]
    print("START: Real Teams Sign In is open; finish Microsoft authentication in that window.")
    fflush(stdout)
    let timeout = CommandLine.arguments.count > 2 ? Double(CommandLine.arguments[2]) ?? 180 : 180
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "com.apple.loginwindow" else {
            print("BLOCKED: macOS locked during the test; UI disappearance is not sign-in completion."); return 2
        }
        guard !app.isTerminated else { print("FAIL: The app exited during sign-in."); return 1 }
        var seen: Set<CFHashCode> = []
        if !hasSignIn(root, &seen), let saved = credentials(accountID),
           let token = saved["_teams_skypetoken"], token != originalToken, validToken(token),
           saved["_multum_web_store_id"] != nil, saved["_multum_web_store_id"] != originalStore {
            let base = (saved["_teams_chatsvc_url"] ?? "https://teams.cloud.microsoft/api/chatsvc/amer/v1").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let url = URL(string: base + "/users/ME/conversations?view=msnp24Equivalent&pageSize=50"),
                  let host = url.host, url.scheme == "https",
                  host == "teams.cloud.microsoft" || host.hasSuffix(".msg.teams.microsoft.com") else {
                print("FAIL: Unexpected chatsvc endpoint."); return 1
            }
            var request = URLRequest(url: url)
            request.setValue("skypetoken=\(token)", forHTTPHeaderField: "Authentication")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200, let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let conversations = json["conversations"] as? [[String: Any]], !conversations.isEmpty else {
                    print("FAIL: Native chatsvc did not return chats (HTTP \(status))."); return 1
                }
                print("PASS: Sign In closed, a new valid token and browser store were saved, native chatsvc returned \(conversations.count) chats.")
                return 0
            } catch {
                print("FAIL: Native chatsvc request failed, code=\((error as NSError).code)."); return 1
            }
        }
        try? await Task.sleep(for: .seconds(1))
    }
    print("FAIL: Sign In did not close with newly saved working credentials before the timeout.")
    return 1
}
Task { @MainActor in exit(await run()) }
dispatchMain()
