import Foundation

/// A persistent rule that automatically forwards incoming messages from one conversation to another.
public struct AutoForwardRule: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let fromProvider: ProviderID
    public let fromID: String
    public let toProvider: ProviderID
    public let toID: String
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        fromProvider: ProviderID,
        fromID: String,
        toProvider: ProviderID,
        toID: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.fromProvider = fromProvider
        self.fromID = fromID
        self.toProvider = toProvider
        self.toID = toID
        self.createdAt = createdAt
    }

    /// Canonical key representing the target destination inside `messages.forward_logs`.
    public var targetKey: String {
        Self.targetKey(toProvider: toProvider, toID: toID)
    }

    public static func targetKey(toProvider: ProviderID, toID: String) -> String {
        "\(toProvider.rawValue):\(toID)"
    }
}
