import Foundation
import Observation

/// Stores ordered favorite chat keys (`"<providerID>:<remoteID>"`) locally in
/// `UserDefaults` and syncs them online via Apple iCloud (`NSUbiquitousKeyValueStore`).
@MainActor
@Observable
public final class FavoriteChatsStore {
    public static let shared = FavoriteChatsStore()
    public static let storageKey = "multum.favoriteConversationKeys"

    public private(set) var keys: [String] = []

    private let defaults: UserDefaults
    private let cloudStore: NSUbiquitousKeyValueStore
    private var cloudObserver: NSObjectProtocol?

    public init(
        defaults: UserDefaults = .standard,
        cloudStore: NSUbiquitousKeyValueStore = .default
    ) {
        self.defaults = defaults
        self.cloudStore = cloudStore

        let localKeys = defaults.stringArray(forKey: Self.storageKey) ?? []
        let remoteKeys = cloudStore.array(forKey: Self.storageKey) as? [String] ?? []
        let merged = Self.deduplicated(localKeys + remoteKeys)
        self.keys = merged
        if merged != localKeys {
            defaults.set(merged, forKey: Self.storageKey)
        }
        if merged != remoteKeys {
            cloudStore.set(merged, forKey: Self.storageKey)
            cloudStore.synchronize()
        }

        cloudObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: cloudStore,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pullFromCloud()
            }
        }
    }

    public func isFavorite(key: String) -> Bool {
        keys.contains(key)
    }

    public func toggle(key: String) {
        if let idx = keys.firstIndex(of: key) {
            keys.remove(at: idx)
        } else {
            keys.append(key)
        }
        persist()
    }

    public func remove(key: String) {
        guard let idx = keys.firstIndex(of: key) else { return }
        keys.remove(at: idx)
        persist()
    }

    private func pullFromCloud() {
        guard let remoteKeys = cloudStore.array(forKey: Self.storageKey) as? [String] else { return }
        let normalized = Self.deduplicated(remoteKeys)
        guard normalized != keys else { return }
        keys = normalized
        defaults.set(normalized, forKey: Self.storageKey)
    }

    private func persist() {
        let normalized = Self.deduplicated(keys)
        keys = normalized
        defaults.set(normalized, forKey: Self.storageKey)
        cloudStore.set(normalized, forKey: Self.storageKey)
        cloudStore.synchronize()
    }

    private static func deduplicated(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in items {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }
}
