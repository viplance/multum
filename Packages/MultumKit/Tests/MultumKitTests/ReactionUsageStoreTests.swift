import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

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

    @Test("Migrates persisted Teams reaction keys to real emojis and drops invalid text keys")
    @MainActor
    func sanitizesAndMigratesReactionKeys() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set([
            "1f4af_hundredpointssymbol": 2,
            "💯": 1,
            "praying": 3,
            "invalid_text": 5,
            "1f4": 4
        ], forKey: ReactionUsageStore.storageKey)

        let store = ReactionUsageStore(defaults: defaults)
        #expect(store.usageCount(for: "💯") == 3)
        #expect(store.usageCount(for: "🙏") == 3)
        #expect(store.orderedAllReactions().contains("invalid_text") == false)
        #expect(store.orderedAllReactions().contains("1f4") == false)
        #expect(store.orderedAllReactions().contains("praying") == false)
        #expect(store.orderedAllReactions().contains("1f4af_hundredpointssymbol") == false)

        store.recordUsage(of: "foo_bar")
        #expect(store.orderedAllReactions().contains("foo_bar") == false)

        for emoji in ReactionUsageStore.defaultReactions {
            #expect(ReactionUsageStore.isDisplayableEmoji(emoji))
        }
    }

    @Test("Filters and orders per-provider allowed reaction lists")
    @MainActor
    func filtersPerProviderAllowedReactions() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = ReactionUsageStore(defaults: defaults)
        store.recordUsage(of: "🐳")
        store.recordUsage(of: "🐳")
        store.recordUsage(of: "😡")

        let teamsAllowed = ["👍", "❤️", "😂", "😮", "😢", "😡"]
        let topTeams = store.topReactions(limit: 6, allowed: teamsAllowed)
        #expect(topTeams.count == 6)
        #expect(topTeams.first == "😡")
        #expect(topTeams.contains("🐳") == false)
    }

    @Test("All providers match reaction capabilities with supportedReactions")
    func providerDescriptorsMatchReactionCapabilities() {
        let providers: [any MessengerProvider] = [
            TelegramProvider(),
            WhatsAppProvider(),
            GoogleChatProvider(),
            TeamsProvider(),
            LinkedInProvider(),
            FacebookProvider(),
            ZoomProvider(),
            EmailProvider()
        ]
        for provider in providers {
            let desc = provider.descriptor
            if desc.capabilities.contains(.reactions) {
                #expect(!desc.supportedReactions.isEmpty)
                #expect(desc.supportedReactions.first == "👍")
            } else {
                #expect(desc.supportedReactions.isEmpty)
            }
        }
    }
}
