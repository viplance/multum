import Foundation

/// Optional provider transport that commits incoming messages as they arrive.
/// Its message snapshots are incremental, not authoritative deletion snapshots.
public protocol LiveMessageReceiving: MessengerProvider {
    func startReceivingMessages(
        account: Account,
        credentials: AccountCredentials,
        store: SQLiteStore,
        onMessagesSaved: @escaping @Sendable (UUID, [Message]) -> Void
    ) async throws
}
