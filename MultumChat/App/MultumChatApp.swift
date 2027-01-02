import SwiftUI
import MultumCore
import MultumProviders

@main
struct MultumChatApp: App {
    @State private var appState = AppState()
    @State private var localization = LocalizationManager.shared

    init() {
        ProviderBootstrap.registerAll()

        if CommandLine.arguments.contains("--self-test") {
            let code = Self.runSelfTestSynchronously()
            exit(code)
        }
    }

    var body: some Scene {
        WindowGroup {
            RootSplitView()
                .environment(appState)
                .environment(localization)
                .environment(\.locale, localization.effectiveLocale)
                .environment(\.layoutDirection, localization.isRTL ? .rightToLeft : .leftToRight)
                .task {
                    await appState.bootstrap()
                }
        }
        #if os(macOS)
        .defaultSize(width: 1120, height: 740)
        #endif

        #if os(macOS)
        Settings {
            SettingsView(showsDoneButton: false)
                .environment(appState)
                .environment(localization)
                .environment(\.locale, localization.effectiveLocale)
                .environment(\.layoutDirection, localization.isRTL ? .rightToLeft : .leftToRight)
                .frame(minWidth: 580, minHeight: 560)
        }
        #endif
    }

    private static func runSelfTestSynchronously() -> Int32 {
        let box = SelfTestResultBox()
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                let registry = ProviderRegistry()
                ProviderBootstrap.registerAll(into: registry)
                guard registry.allDescriptors().count == 8 else {
                    throw NSError(domain: "SelfTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "Expected 8 providers"])
                }

                let store = try SQLiteStore(path: ":memory:")
                try await DemoDataSeeder.seedDemoWorkspace(into: store)
                let accounts = try await store.fetchAccounts()
                let whatsappAccounts = accounts.filter { $0.providerID == .whatsapp }
                guard whatsappAccounts.count == 2 else {
                    throw NSError(domain: "SelfTest", code: 2, userInfo: [NSLocalizedDescriptionKey: "Expected 2 WhatsApp accounts"])
                }

                if let first = whatsappAccounts.first {
                    try await store.setNotificationsEnabled(accountID: first.id, enabled: !first.notificationsEnabled)
                }

                let conversations = try await store.fetchConversations()
                guard let emailConv = conversations.first(where: { $0.providerID == .email }) else {
                    throw NSError(domain: "SelfTest", code: 3, userInfo: [NSLocalizedDescriptionKey: "Missing demo email conversation"])
                }
                let emailMessages = try await store.fetchMessages(conversationID: emailConv.id)
                let threads = EmailThreadingEngine.buildThreads(from: emailMessages)
                guard threads.count == 2 else {
                    throw NSError(domain: "SelfTest", code: 4, userInfo: [NSLocalizedDescriptionKey: "Expected 2 email threads"])
                }

                let ai = LocalIntelligenceEngine()
                let summary = await ai.summarize(messages: emailMessages, conversationTitle: emailConv.title)
                guard !summary.summaryText.isEmpty && !summary.suggestedReplies.isEmpty else {
                    throw NSError(domain: "SelfTest", code: 5, userInfo: [NSLocalizedDescriptionKey: "Local AI summary failed"])
                }

                print("MULTUM_SELF_TEST_PASS accounts=\(accounts.count) conversations=\(conversations.count) ai=\(summary.engineLabel)")
                box.exitCode = 0
            } catch {
                fputs("MULTUM_SELF_TEST_FAIL: \(error.localizedDescription)\n", stderr)
                box.exitCode = 1
            }
            semaphore.signal()
        }
        semaphore.wait()
        return box.exitCode
    }
}

private final class SelfTestResultBox: @unchecked Sendable {
    var exitCode: Int32 = 1
}
