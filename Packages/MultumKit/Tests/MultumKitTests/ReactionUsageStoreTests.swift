import Foundation
import Testing
@testable import MultumCore

@Suite("ReactionUsageStore")
struct ReactionUsageStoreTests {
    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suiteName = "enotix.MultumChat.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    @Test("Returns default reaction order when no usage is recorded")
    @MainActor
    func defaultOrderWhenEmpty() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ReactionUsageStore(defaults: defaults)
        #expect(store.topReactions(limit: 6) == ["👍", "❤️", "😂", "😮", "😢", "🙏"])
    }

    @Test("Sorts reactions by usage frequency and persists across instances")
    @MainActor
    func sortsByUsageAndPersists() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ReactionUsageStore(defaults: defaults)
        store.recordUsage(of: "🥳")
        store.recordUsage(of: "🥳")
        store.recordUsage(of: "🥳")
        store.recordUsage(of: "🔥")
        store.recordUsage(of: "🔥")
        store.recordUsage(of: "\u{2764}") // normalizes to ❤️

        let reloaded = ReactionUsageStore(defaults: defaults)
        let top = reloaded.topReactions(limit: 6)
        #expect(top[0] == "🥳")
        #expect(top[1] == "🔥")
        #expect(top[2] == "❤️")
        #expect(reloaded.usageCount(for: "❤️") == 1)
    }
}
