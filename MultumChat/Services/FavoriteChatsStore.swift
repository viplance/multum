import Foundation
import Observation

/// Stores ordered favorite chat keys (`"<providerID>:<remoteID>"`) locally in
/// `UserDefaults` and syncs them online via Apple iCloud (`NSUbiquitousKeyValueStore`).
@MainActor
@Observable
public final class FavoriteChatsStore {
    public static let shared = FavoriteChatsStore()
    public static let storageKey = "multum.favoriteConversationKeys"
    public static let providerOrderKey = "multum.providerFilterOrder"

    public private(set) var keys: [String] = []
    public private(set) var providerOrder: [String] = []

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

        let localProviderOrder = defaults.stringArray(forKey: Self.providerOrderKey) ?? []
        let remoteProviderOrder = cloudStore.array(forKey: Self.providerOrderKey) as? [String] ?? []
        let mergedProviderOrder = Self.deduplicated(localProviderOrder + remoteProviderOrder)
        self.providerOrder = mergedProviderOrder
        if mergedProviderOrder != localProviderOrder {
            defaults.set(mergedProviderOrder, forKey: Self.providerOrderKey)
        }
        if mergedProviderOrder != remoteProviderOrder {
            cloudStore.set(mergedProviderOrder, forKey: Self.providerOrderKey)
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

    public func move(fromKey: String, toKey: String) {
        guard fromKey != toKey,
              let fromIndex = keys.firstIndex(of: fromKey),
              let toIndex = keys.firstIndex(of: toKey) else { return }
        let item = keys.remove(at: fromIndex)
        keys.insert(item, at: toIndex)
        persist()
    }

    public func moveProvider(fromID: String, toID: String, currentOrder: [String]) {
        guard fromID != toID else { return }
        var updated = Self.deduplicated(providerOrder + currentOrder)
        guard let fromIndex = updated.firstIndex(of: fromID),
              let toIndex = updated.firstIndex(of: toID) else { return }
        let item = updated.remove(at: fromIndex)
        updated.insert(item, at: toIndex)
        providerOrder = updated
        defaults.set(updated, forKey: Self.providerOrderKey)
        cloudStore.set(updated, forKey: Self.providerOrderKey)
        cloudStore.synchronize()
    }

    private func pullFromCloud() {
        if let remoteKeys = cloudStore.array(forKey: Self.storageKey) as? [String] {
            let normalized = Self.deduplicated(remoteKeys)
            if normalized != keys {
                keys = normalized
                defaults.set(normalized, forKey: Self.storageKey)
            }
        }
        if let remoteOrder = cloudStore.array(forKey: Self.providerOrderKey) as? [String] {
            let normalizedOrder = Self.deduplicated(remoteOrder)
            if normalizedOrder != providerOrder {
                providerOrder = normalizedOrder
                defaults.set(normalizedOrder, forKey: Self.providerOrderKey)
            }
        }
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
