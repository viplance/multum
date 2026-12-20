import Cocoa
import ApplicationServices

func getFrame(_ el: AXUIElement) -> CGRect {
    var posRef: CFTypeRef?
    var sizeRef: CFTypeRef?
    AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef)
    AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef)
    var pos = CGPoint.zero
    var size = CGSize.zero
    if let pv = posRef { AXValueGetValue(pv as! AXValue, .cgPoint, &pos) }
    if let sv = sizeRef { AXValueGetValue(sv as! AXValue, .cgSize, &size) }
    return CGRect(origin: pos, size: size)
}

func findFirst(_ el: AXUIElement, where pred: (AXUIElement, String, String) -> Bool) -> AXUIElement? {
    var seen: Set<AXUIElement> = []
    func visit(_ element: AXUIElement) -> AXUIElement? {
        guard seen.count < 16_384, seen.insert(element).inserted else { return nil }
        var roleRef: CFTypeRef?, idRef: CFTypeRef?, childrenRef: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
        AXUIElementCopyAttributeValue(element, kAXIdentifierAttribute as CFString, &idRef)
        if pred(element, (roleRef as? String) ?? "", (idRef as? String) ?? "") { return element }
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement] {
            for child in children { if let found = visit(child) { return found } }
        }
        return nil
    }
    return visit(el)
}

func isMessageBody(_ el: AXUIElement) -> Bool {
    var identifierRef: CFTypeRef?
    AXUIElementCopyAttributeValue(el, kAXIdentifierAttribute as CFString, &identifierRef)
    return (identifierRef as? String) == "chat-message-body"
}

func clickAt(_ pt: CGPoint, right: Bool = false) {
    let downType: CGEventType = right ? .rightMouseDown : .leftMouseDown
    let upType: CGEventType = right ? .rightMouseUp : .leftMouseUp
    let button: CGMouseButton = right ? .right : .left
    let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: button)
    let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: pt, mouseButton: button)
    let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: pt, mouseButton: button)
    move?.post(tap: .cghidEventTap)
    usleep(50_000)
    down?.post(tap: .cghidEventTap)
    usleep(50_000)
    up?.post(tap: .cghidEventTap)
}

func cleanupTestInstances() {
    let pkill = Process()
    pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
    pkill.arguments = ["-9", "-f", "ui-test-simulate-reaction-error"]
    try? pkill.run()
    pkill.waitUntilExit()
}

func runTest() -> Int32 {
    guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "com.apple.loginwindow" else {
        fputs("FAIL: The macOS session is locked; unlock it before running UI tests.\n", stderr)
        return 1
    }
    guard AXIsProcessTrusted() else {
        fputs("FAIL: Accessibility permission (AXIsProcessTrusted) is required to run macOS UI e2e tests.\n", stderr)
        return 1
    }

    let binaryPath = CommandLine.arguments.dropFirst().first
        ?? FileManager.default.currentDirectoryPath + "/build/Release/MultumChat.app/Contents/MacOS/MultumChat"

    cleanupTestInstances()

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: binaryPath)
    proc.arguments = ["--demo", "--ui-test-simulate-reaction-error"]
    do {
        try proc.run()
    } catch {
        fputs("FAIL: Could not launch \(binaryPath): \(error)\n", stderr)
        return 1
    }
    defer {
        if proc.isRunning {
            proc.terminate()
            usleep(200_000)
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
            proc.waitUntilExit()
        }
        cleanupTestInstances()
    }

    let appEl = AXUIElementCreateApplication(proc.processIdentifier)
    var win: AXUIElement?
    for _ in 0..<40 {
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success, let w = winRef {
            win = (w as! AXUIElement)
            break
        }
        usleep(250_000)
    }
    guard let win else {
        fputs("FAIL: No focused MultumChat window appeared.\n", stderr)
        return 1
    }

    usleep(1_000_000)
    NSRunningApplication(processIdentifier: proc.processIdentifier)?.activate(options: [.activateAllWindows])
    AXUIElementPerformAction(win, kAXRaiseAction as CFString)
    usleep(400_000)

    func snapshot(_ label: String) -> (window: CGRect, split: CGRect, composer: CGRect, filterBar: CGRect, banner: CGRect) {
        let wf = getFrame(win)
        let sg = findFirst(win) { _, role, _ in role == "AXSplitGroup" }.map(getFrame) ?? .zero
        let tf = findFirst(win) { _, role, id in id == "composerTextField" || role == "AXTextField" }.map(getFrame) ?? .zero
        let fb = findFirst(win) { _, _, id in id == "sidebarFilterBar" }.map(getFrame) ?? .zero
        let bn = findFirst(win) { _, _, id in id == "sidebarSyncBanner" }.map(getFrame) ?? .zero
        print("[\(label)] window=\(wf) split=\(sg) composer=\(tf) filterBar=\(fb) banner=\(bn)")
        return (wf, sg, tf, fb, bn)
    }

    _ = snapshot("LAUNCH")

    // Click 2nd chat row in sidebar (non-Email chat)
    guard let sidebarScroll = findFirst(win, where: { el, role, _ in
        role == "AXScrollArea" && getFrame(el).height > 200
    }) else {
        fputs("FAIL: Sidebar scroll area not found.\n", stderr)
        return 1
    }
    let sf = getFrame(sidebarScroll)
    let openStarted = Date()
    clickAt(CGPoint(x: sf.midX, y: sf.minY + 135))
    var firstMessage: AXUIElement?
    for _ in 0..<40 {
        firstMessage = findFirst(win, where: { el, role, _ in
            role == "AXStaticText" && isMessageBody(el) && getFrame(el).minX > sf.maxX
        })
        if firstMessage != nil { break }
        usleep(25_000)
    }
    let firstPageLatency = Date().timeIntervalSince(openStarted)
    print("[FIRST_PAGE] seconds=\(firstPageLatency)")
    guard firstMessage != nil, firstPageLatency < 1 else {
        fputs("FAIL: Local messages did not appear within one second.\n", stderr)
        return 1
    }
    usleep(300_000)

    let before = snapshot("AFTER_SELECT_CHAT")
    guard !before.composer.isEmpty, before.window.contains(before.composer) else {
        fputs("FAIL: Composer text field missing or outside window after selecting chat.\n", stderr)
        return 1
    }

    // Find the last visible message static text in the detail pane
    var allTexts: [AXUIElement] = []
    func collectTexts(_ el: AXUIElement, minX: CGFloat, maxY: CGFloat) {
        var roleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef)
        if (roleRef as? String) == "AXStaticText", isMessageBody(el) {
            let f = getFrame(el)
            if f.minX > minX && f.height > 8 && f.maxY < maxY {
                allTexts.append(el)
            }
        }
        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement] {
            for c in children { collectTexts(c, minX: minX, maxY: maxY) }
        }
    }
    collectTexts(win, minX: sf.maxX + 20, maxY: before.composer.minY - 12)

    guard let lastMsgText = allTexts.max(by: { getFrame($0).midY < getFrame($1).midY }) else {
        fputs("FAIL: No message text found in detail pane.\n", stderr)
        return 1
    }

    let mf = getFrame(lastMsgText)
    clickAt(CGPoint(x: mf.midX, y: mf.midY), right: true)
    usleep(600_000)

    guard let menuEl = findFirst(appEl, where: { _, role, _ in role == "AXMenu" }),
          let reactionBtn = findFirst(menuEl, where: { el, role, _ in
              (role == "AXButton" || role == "AXMenuItem") && getFrame(el).width > 10
          }) else {
        fputs("FAIL: Context reaction menu did not open.\n", stderr)
        return 1
    }

    let bf = getFrame(reactionBtn)
    clickAt(CGPoint(x: bf.midX, y: bf.midY))
    usleep(1_200_000)

    let after = snapshot("AFTER_REACTION")

    if abs(after.split.height - after.window.height) > 2 || abs(after.split.minY - after.window.minY) > 2 {
        fputs("FAIL: SplitGroup overflowed window bounds: split=\(after.split) window=\(after.window)\n", stderr)
        return 2
    }
    if after.composer.isEmpty || !after.window.contains(after.composer) {
        fputs("FAIL: Composer text field disappeared outside window: composer=\(after.composer) window=\(after.window)\n", stderr)
        return 2
    }
    if !after.filterBar.isEmpty && after.filterBar.minY < after.window.minY + 32 {
        fputs("FAIL: Sidebar filter bar overlapped top toolbar: filterBar=\(after.filterBar) window=\(after.window)\n", stderr)
        return 2
    }

    // Verify opening another chat for the first time does not jump scroll or composer Y
    clickAt(CGPoint(x: sf.midX, y: sf.minY + 195))
    var firstMsgY: CGFloat?
    var firstComposerY: CGFloat?
    var maxMsgJump: CGFloat = 0
    var maxComposerJump: CGFloat = 0
    for step in 0..<24 {
        usleep(50_000)
        let snap = snapshot("OPEN_CHAT_\(step)")
        var chatTexts: [AXUIElement] = []
        func collectChatTexts(_ el: AXUIElement) {
            var roleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef)
            if (roleRef as? String) == "AXStaticText", isMessageBody(el) {
                let f = getFrame(el)
                if f.minX > sf.maxX + 20 && f.height > 8 && f.maxY < snap.composer.minY - 12 {
                    chatTexts.append(el)
                }
            }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for c in children { collectChatTexts(c) }
            }
        }
        collectChatTexts(win)
        let bottomMsgMaxY = chatTexts.map { getFrame($0).maxY }.max() ?? 0
        if !snap.composer.isEmpty {
            if let baseC = firstComposerY {
                let jump = abs(snap.composer.minY - baseC)
                if jump > maxComposerJump { maxComposerJump = jump }
            } else {
                firstComposerY = snap.composer.minY
            }
        }
        if bottomMsgMaxY > 0 {
            if let baseM = firstMsgY {
                let jump = abs(bottomMsgMaxY - baseM)
                if jump > maxMsgJump { maxMsgJump = jump }
            } else {
                firstMsgY = bottomMsgMaxY
            }
        }
    }
    print("[SCROLL_CHECK] maxMsgJump=\(maxMsgJump) maxComposerJump=\(maxComposerJump) lastMsgY=\(firstMsgY ?? 0)")
    if (firstMsgY ?? 0) == 0 {
        fputs("FAIL: Chat messages disappeared or failed to render after opening chat.\n", stderr)
        return 2
    }
    if maxMsgJump > 4 || maxComposerJump > 4 {
        fputs("FAIL: Chat scroll/composer jumped on first open: maxMsgJump=\(maxMsgJump) maxComposerJump=\(maxComposerJump)\n", stderr)
        return 2
    }
    usleep(2_000_000)
    let delayedSnap = snapshot("OPEN_CHAT_DELAYED")
    var delayedTexts: [AXUIElement] = []
    func collectDelayedTexts(_ el: AXUIElement) {
        var roleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef)
        if (roleRef as? String) == "AXStaticText", isMessageBody(el) {
            let f = getFrame(el)
            if f.minX > sf.maxX + 20 && f.height > 8 && f.maxY < delayedSnap.composer.minY - 12 {
                delayedTexts.append(el)
            }
        }
        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement] {
            for c in children { collectDelayedTexts(c) }
        }
    }
    collectDelayedTexts(win)
    if delayedTexts.isEmpty {
        fputs("FAIL: Chat messages disappeared 3 seconds after opening chat.\n", stderr)
        return 2
    }

    // Quote buttons must actually navigate and identify the original bubble.
    guard let telegramRow = findFirst(win, where: { el, role, _ in
        guard role == "AXStaticText" else { return false }
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &value)
        return (value as? String) == "Swift Apple Silicon Guild" && getFrame(el).maxX < sf.maxX
    }) else {
        fputs("FAIL: Demo chat with a quoted message was not found.\n", stderr)
        return 2
    }
    let rowFrame = getFrame(telegramRow)
    clickAt(CGPoint(x: rowFrame.midX, y: rowFrame.midY))
    var quoteButton: AXUIElement?
    for _ in 0..<40 {
        quoteButton = findFirst(win, where: { _, role, id in role == "AXButton" && id == "chat-message-quote" })
        if quoteButton != nil { break }
        usleep(25_000)
    }
    guard let quoteButton else {
        fputs("FAIL: Quote navigation button was not found.\n", stderr)
        return 2
    }
    let quoteFrame = getFrame(quoteButton)
    clickAt(CGPoint(x: quoteFrame.midX, y: quoteFrame.midY))
    var original: AXUIElement?
    for _ in 0..<30 {
        original = findFirst(win, where: { el, role, _ in
            guard role == "AXStaticText", isMessageBody(el) else { return false }
            var hint: CFTypeRef?
            AXUIElementCopyAttributeValue(el, kAXHelpAttribute as CFString, &hint)
            return !(hint as? String ?? "").isEmpty
        })
        if original != nil { break }
        usleep(30_000)
    }
    guard let original, before.window.contains(getFrame(original)), getFrame(original).minX > sf.maxX else {
        fputs("FAIL: Clicking the quote did not reveal and highlight its original message.\n", stderr)
        return 2
    }
    print("PASS: Quote click revealed and highlighted the original message.")

    print("PASS: macOS chat reaction layout e2e test succeeded.")
    return 0
}

func focusedApplicationBundleID() -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString, &value) == .success,
          let value else { return nil }
    var pid: pid_t = 0
    guard AXUIElementGetPid(value as! AXUIElement, &pid) == .success else { return nil }
    return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
}

// Run against the already open real account, never demo data:
// swift scripts/ui-test-macos.swift --real-location <selected conversation UUID>
func runRealLocationTest() -> Int32 {
    guard AXIsProcessTrusted(), focusedApplicationBundleID() != "com.apple.loginwindow" else {
        print("BLOCKED: Unlock macOS and allow Accessibility for real location e2e."); return 1
    }
    guard let flag = CommandLine.arguments.firstIndex(of: "--real-location"), CommandLine.arguments.count > flag + 1,
          let conversationID = UUID(uuidString: CommandLine.arguments[flag + 1]),
          let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "enotix.MultumChat" }) else {
        print("FAIL: Supply the real selected conversation UUID and open Multum."); return 1
    }
    let root = AXUIElementCreateApplication(app.processIdentifier)
    func activateConversationWindow() {
        let activate = Process()
        activate.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        activate.arguments = ["-e", "tell application id \"enotix.MultumChat\" to activate"]
        try? activate.run()
        activate.waitUntilExit()
        if let window = findFirst(root, where: { element, role, _ in
            let frame = getFrame(element)
            return role == "AXWindow" && frame.width > 600 && frame.minX >= 0 && frame.minY >= 0
        }) {
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }
        _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.4))
    }
    activateConversationWindow()
    let deadline = Date().addingTimeInterval(120)
    var card: AXUIElement?
    while Date() < deadline {
        guard !app.isTerminated, focusedApplicationBundleID() != "com.apple.loginwindow" else {
            print("BLOCKED: App exited or macOS locked during real e2e."); return 1
        }
        card = findFirst(root, where: { _, _, id in id == "chat-location-card" })
        if card != nil { break }
        Thread.sleep(forTimeInterval: 1)
    }
    guard let card else { print("FAIL: The real location card did not appear."); return 1 }
    let db = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MultumChat/multum.sqlite").path
    let query = "SELECT EXISTS(SELECT 1 FROM (SELECT attachments_json FROM messages WHERE conversation_id='\(conversationID.uuidString)' ORDER BY timestamp DESC LIMIT 1) m,json_each(m.attachments_json) a WHERE json_extract(a.value,'$.mimeType')='application/geo+json');"
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = ["-readonly", db, query]
    process.standardOutput = pipe
    do { try process.run() } catch { print("FAIL: Unable to inspect real cached location."); return 1 }
    let result = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    process.waitUntilExit()
    guard process.terminationStatus == 0, result == "1" else { print("FAIL: Latest real message has no saved location payload."); return 1 }
    let preview = findFirst(card, where: { _, _, id in id == "chat-location-map-preview" })
    guard let preview else { print("FAIL: Location card has no map preview."); return 1 }
    guard let link = findFirst(card, where: { _, _, id in id == "chat-location-open-apple-maps" }) else {
        print("FAIL: Location card has no Apple Maps text link."); return 1
    }
    // Exercise real pointer routing over both the native preview and the text link.
    for (label, target) in [("map thumbnail", preview), ("text link", link)] {
        activateConversationWindow()
        let frame = getFrame(target)
        guard frame.width > 100 || frame.height > 15 else {
            print("FAIL: The real \(label) has no clickable frame."); return 1
        }
        print("CLICK: \(label), frame=\(frame)")
        fflush(stdout)
        clickAt(CGPoint(x: frame.midX, y: frame.midY))
        var opened = false
        for _ in 0..<30 {
            if focusedApplicationBundleID() == "com.apple.Maps" {
                opened = true
                break
            }
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.5))
        }
        guard opened else { print("FAIL: Clicking the real \(label) did not open Apple Maps."); return 1 }
        print("PASS: Clicking the real \(label) opened Apple Maps.")
    }
    activateConversationWindow()
    print("PASS: Latest real message contains its location payload and map preview; both preview and text link open Apple Maps.")
    return 0

}

exit(CommandLine.arguments.contains("--real-location") ? runRealLocationTest() : runTest())
