import Foundation
import Testing
@testable import MultumCore

private actor SyncVisits {
    var remoteIDs: [String] = []
    func add(_ id: String) { remoteIDs.append(id) }
}

private actor HistoryGate {
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func started() async { while continuation == nil { await Task.yield() } }
    func release() { continuation?.resume(); continuation = nil }
}

private final class SyncProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var updates = 0
    func record(_ summary: SyncSummary) { lock.withLock { updates += summary.updatedConversations } }
    var count: Int { lock.withLock { updates } }
}

private struct RotationProvider: MessengerProvider {
    let rows: [Conversation]
    let visits: SyncVisits
    var gate: HistoryGate? = nil
    let descriptor = ProviderDescriptor(id: ProviderID(rawValue: "rotation"), displayName: "Rotation", shortName: "R",
        brandColorHex: "#000000", sfSymbolName: "message", authStrategy: .webSession, authFields: [], capabilities: [.reactions])
    func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        AuthResult(isAuthenticated: true, accountIdentifier: account.accountIdentifier)
    }
    func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] { rows }
    func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] {
        await visits.add(conversation.remoteID)
        await gate?.wait()
        return []
    }
    func sendMessage(account: Account, conversation: Conversation, body: String, replyTo: Message?, subject: String?, credentials: AccountCredentials) async throws -> Message {
        throw ProviderError.unsupportedCapability("test")
    }
    func initiateCall(account: Account, conversation: Conversation, mediaKind: CallMediaKind, credentials: AccountCredentials) async throws -> CallSession {
        throw ProviderError.unsupportedCapability("test")
    }
    func disconnect(account: Account) async {}
}

@Suite("Background sync rotation")
struct BackgroundSyncRotationTests {
    @Test("Sidebar progress publishes before slow message history finishes")
    func incrementalProgress() async throws {
        let store = try SQLiteStore()
        let account = Account(providerID: ProviderID(rawValue: "rotation"), displayName: "Test", accountIdentifier: "me")
        try await store.upsertAccount(account)
        let row = Conversation(accountID: account.id, providerID: account.providerID, remoteID: "chat", title: "Updated")
        let gate = HistoryGate()
        let registry = ProviderRegistry()
        registry.register(RotationProvider(rows: [row], visits: SyncVisits(), gate: gate))
        let coordinator = SyncCoordinator(store: store, registry: registry, keychain: KeychainStore(inMemoryOnly: true),
                                          notifications: NotificationCoordinator(allowSystemCenter: false))
        let progress = SyncProgress()
        let task = Task { await coordinator.syncAllAccounts(onProgress: { progress.record($0) }) }
        await gate.started()
        #expect(progress.count == 1)
        #expect(try await store.fetchConversations(accountID: account.id).first?.title == "Updated")
        await gate.release()
        _ = await task.value
    }

    @Test("Unchanged unopened chats beyond the first 15 are eventually checked for reactions")
    func unchangedChats() async throws {
        let store = try SQLiteStore()
        let account = Account(providerID: ProviderID(rawValue: "rotation"), displayName: "Test", accountIdentifier: "me")
        try await store.upsertAccount(account)
        let rows = (0..<21).map { index in
            Conversation(accountID: account.id, providerID: account.providerID, remoteID: "chat-\(index)", title: "Chat \(index)", lastMessageAt: .distantPast)
        }
        for row in rows { try await store.upsertConversation(row) }
        let visits = SyncVisits()
        let registry = ProviderRegistry()
        registry.register(RotationProvider(rows: rows, visits: visits))
        let coordinator = SyncCoordinator(store: store, registry: registry, keychain: KeychainStore(inMemoryOnly: true),
                                          notifications: NotificationCoordinator(allowSystemCenter: false))
        for _ in 0..<11 { _ = await coordinator.syncAllAccounts() }
        let checked = await visits.remoteIDs
        #expect(Set(checked) == Set(rows.map(\.remoteID)))
        #expect(checked.count <= 11 * 5)
    }
}
