import Foundation

/// Stable cross-device identifier for a conversation within a linked contact group.
/// Uses `providerID` and `remoteID` instead of local `UUID`s so links survive reinstalls
/// and sync cleanly across devices via iCloud Key-Value Store.
public struct JoinedConversationRef: Codable, Hashable, Sendable {
    public let providerID: String
    public let remoteID: String

    public init(providerID: ProviderID, remoteID: String) {
        self.providerID = providerID.rawValue
        self.remoteID = remoteID
    }

    public init(conversation: Conversation) {
        self.providerID = conversation.providerID.rawValue
        self.remoteID = conversation.remoteID
    }

    public var key: String {
        "\(providerID)::\(remoteID)"
    }
}

/// A persisted group of linked conversations belonging to the same contact.
public struct JoinedContactGroup: Codable, Identifiable, Hashable, Sendable {
    public let id: UUID
    public var members: [JoinedConversationRef]
    public var selectedProviderID: String?
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        members: [JoinedConversationRef],
        selectedProviderID: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.members = members
        self.selectedProviderID = selectedProviderID
        self.updatedAt = updatedAt
    }

    public func contains(_ conversation: Conversation) -> Bool {
        let ref = JoinedConversationRef(conversation: conversation)
        return members.contains(ref)
    }
}

/// Combines user presence across multiple conversations.
/// Priority: busy (e.g. on a call) > online > away (recently seen) > offline/unknown.
public enum PresenceAggregator {
    public static func combined(_ presences: [UserPresence]) -> UserPresence {
        if presences.contains(.busy) { return .busy }
        if presences.contains(.online) { return .online }
        if presences.contains(.away) { return .away }
        if presences.contains(.offline) { return .offline }
        return .unknown
    }
}

/// Manages linked contact groups persisted locally and synced to the user's Apple ID
/// via `NSUbiquitousKeyValueStore` so links survive reinstalls and sync across devices.
@MainActor
public final class JoinedContactStore {
    public static let shared = JoinedContactStore()

    private static let storageKey = "com.multumchat.joinedContactGroups.v1"
    private let defaults: UserDefaults
    private let ubiquitousStore: NSUbiquitousKeyValueStore?
    nonisolated(unsafe) private var observer: NSObjectProtocol?

    public private(set) var groups: [JoinedContactGroup] = []
    public var onChange: (() -> Void)?

    public init(
        defaults: UserDefaults = .standard,
        ubiquitousStore: NSUbiquitousKeyValueStore? = .default
    ) {
        self.defaults = defaults
        self.ubiquitousStore = ubiquitousStore
        self.groups = loadInitialGroups()

        if let ubiquitousStore {
            ubiquitousStore.synchronize()
            observer = NotificationCenter.default.addObserver(
                forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                object: ubiquitousStore,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.reloadFromCloud()
                }
            }
        }
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Returns the group containing `conversation`, if any.
    public func group(containing conversation: Conversation) -> JoinedContactGroup? {
        let ref = JoinedConversationRef(conversation: conversation)
        return groups.first { $0.members.contains(ref) }
    }

    /// Joins `primary` with `others`, merging any existing groups they already belong to.
    @discardableResult
    public func join(_ primary: Conversation, with others: [Conversation]) -> JoinedContactGroup? {
        let targets = [primary] + others
        let targetRefs = Set(targets.map(JoinedConversationRef.init(conversation:)))
        guard targetRefs.count >= 2 else { return nil }

        var mergedRefs: [JoinedConversationRef] = []
        var seen = Set<JoinedConversationRef>()
        var remaining: [JoinedContactGroup] = []
        var reusedID: UUID?

        for existing in groups {
            if existing.members.contains(where: { targetRefs.contains($0) }) {
                if reusedID == nil { reusedID = existing.id }
                for member in existing.members where seen.insert(member).inserted {
                    mergedRefs.append(member)
                }
            } else {
                remaining.append(existing)
            }
        }

        for conv in targets {
            let ref = JoinedConversationRef(conversation: conv)
            if seen.insert(ref).inserted {
                mergedRefs.append(ref)
            }
        }

        let updatedGroup = JoinedContactGroup(
            id: reusedID ?? UUID(),
            members: mergedRefs,
            updatedAt: Date()
        )
        remaining.append(updatedGroup)
        groups = remaining
        persist()
        return updatedGroup
    }

    /// Removes a conversation from its joined group (dissolving the group if fewer than 2 remain).
    public func unjoin(_ conversation: Conversation) {
        let ref = JoinedConversationRef(conversation: conversation)
        var updated: [JoinedContactGroup] = []
        for var group in groups {
            if group.members.contains(ref) {
                group.members.removeAll { $0 == ref }
                group.updatedAt = Date()
                if group.members.count >= 2 {
                    updated.append(group)
                }
            } else {
                updated.append(group)
            }
        }
        groups = updated
        persist()
    }

    /// Dissolves the entire group containing `conversation`.
    public func separateGroup(containing conversation: Conversation) {
        let ref = JoinedConversationRef(conversation: conversation)
        groups.removeAll { $0.members.contains(ref) }
        persist()
    }

    /// Returns the currently selected provider filter for the joined group containing `conversation`, if any.
    public func selectedProvider(for conversation: Conversation) -> ProviderID? {
        guard let raw = group(containing: conversation)?.selectedProviderID, !raw.isEmpty else {
            return nil
        }
        return ProviderID(rawValue: raw)
    }

    /// Toggles the selected provider filter for the joined group containing `conversation` and syncs via iCloud.
    public func toggleSelectedProvider(_ providerID: ProviderID, for conversation: Conversation) {
        let ref = JoinedConversationRef(conversation: conversation)
        guard let idx = groups.firstIndex(where: { $0.members.contains(ref) }) else { return }
        if groups[idx].selectedProviderID == providerID.rawValue {
            groups[idx].selectedProviderID = nil
        } else {
            groups[idx].selectedProviderID = providerID.rawValue
        }
        groups[idx].updatedAt = Date()
        persist()
    }

    private func loadInitialGroups() -> [JoinedContactGroup] {
        let decoder = JSONDecoder()
        if let cloudData = ubiquitousStore?.data(forKey: Self.storageKey),
           let decoded = try? decoder.decode([JoinedContactGroup].self, from: cloudData),
           !decoded.isEmpty {
            return decoded
        }
        if let localData = defaults.data(forKey: Self.storageKey),
           let decoded = try? decoder.decode([JoinedContactGroup].self, from: localData) {
            return decoded
        }
        return []
    }

    private func reloadFromCloud() {
        let decoder = JSONDecoder()
        guard let cloudData = ubiquitousStore?.data(forKey: Self.storageKey),
              let decoded = try? decoder.decode([JoinedContactGroup].self, from: cloudData) else {
            return
        }
        groups = decoded
        defaults.set(cloudData, forKey: Self.storageKey)
        onChange?()
    }

    private func persist() {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(groups) else { return }
        defaults.set(data, forKey: Self.storageKey)
        ubiquitousStore?.set(data, forKey: Self.storageKey)
        ubiquitousStore?.synchronize()
        onChange?()
    }
}
