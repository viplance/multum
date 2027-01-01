import Foundation

/// A persistent rule that automatically forwards incoming messages from one conversation to another.
public struct AutoForwardRule: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let fromAccountID: UUID?
    public let fromProvider: ProviderID
    public let fromID: String
    public let toAccountID: UUID?
    public let toProvider: ProviderID
    public let toID: String
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        fromAccountID: UUID? = nil,
        fromProvider: ProviderID,
        fromID: String,
        toAccountID: UUID? = nil,
        toProvider: ProviderID,
        toID: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.fromAccountID = fromAccountID
        self.fromProvider = fromProvider
        self.fromID = fromID
        self.toAccountID = toAccountID
        self.toProvider = toProvider
        self.toID = toID
        self.createdAt = createdAt
    }

    /// Canonical key representing the target destination inside `messages.forward_logs`.
    public var targetKey: String {
        Self.targetKey(toAccountID: toAccountID, toProvider: toProvider, toID: toID)
    }

    public static func targetKey(toAccountID: UUID? = nil, toProvider: ProviderID, toID: String) -> String {
        if let toAccountID {
            return "\(toAccountID.uuidString):\(toProvider.rawValue):\(toID)"
        }
        return "\(toProvider.rawValue):\(toID)"
    }
}
