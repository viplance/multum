import Foundation
import Testing
@testable import MultumCore

private actor DelayedAccountSync {
    private var pending: CheckedContinuation<Void, Never>?
    func wait() async {
        await withCheckedContinuation { pending = $0 }
    }
    func waitUntilStarted() async {
        while pending == nil { await Task.yield() }
    }
    func finish() { pending?.resume(); pending = nil }
}

private struct RefreshTestProvider: MessengerProvider {
    let delayedAccountID: UUID
    let delay: DelayedAccountSync
    let descriptor = ProviderDescriptor(
        id: ProviderID(rawValue: "refresh-test"), displayName: "Refresh Test", shortName: "RT",
        brandColorHex: "#000000", sfSymbolName: "message", authStrategy: .webSession,
        authFields: [], capabilities: [.directMessages]
    )
    func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        AuthResult(isAuthenticated: true, accountIdentifier: account.accountIdentifier)
    }
    func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        if account.id == delayedAccountID { await delay.wait() }
        return [Conversation(accountID: account.id, providerID: account.providerID, remoteID: "chat", title: "Contact")]
    }
    func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] { [] }
    func sendMessage(account: Account, conversation: Conversation, body: String, replyTo: Message?, subject: String?, credentials: AccountCredentials) async throws -> Message {
        throw ProviderError.unsupportedCapability("test")
    }
    func initiateCall(account: Account, conversation: Conversation, mediaKind: CallMediaKind, credentials: AccountCredentials) async throws -> CallSession {
        throw ProviderError.unsupportedCapability("test")
    }
    func disconnect(account: Account) async {}
}

@Suite("Account history refresh")
struct AccountRefreshSyncTests {
    @Test("A sync started before Refresh cannot repopulate old history after Refresh finishes")
    func ignoresOldSyncResponse() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let providerID = ProviderID(rawValue: "refresh-test")
        let target = Account(providerID: providerID, displayName: "First", accountIdentifier: "first")
        let other = Account(providerID: providerID, displayName: "Other", accountIdentifier: "other")
        try await store.upsertAccount(target)
        try await store.upsertAccount(other)
        let delay = DelayedAccountSync()
        let registry = ProviderRegistry()
        registry.register(RefreshTestProvider(delayedAccountID: target.id, delay: delay))
        let coordinator = SyncCoordinator(store: store, registry: registry,
                                          keychain: KeychainStore(inMemoryOnly: true),
                                          notifications: NotificationCoordinator(allowSystemCenter: false))
        let pending = Task { await coordinator.syncAllAccounts() }
        await delay.waitUntilStarted()
        await coordinator.setAccountRefreshInProgress(accountID: target.id, active: true)
        try await store.clearAccountHistory(accountID: target.id)
        await coordinator.setAccountRefreshInProgress(accountID: target.id, active: false)
        await delay.finish()
        _ = await pending.value
        #expect(try await store.fetchConversations(accountID: target.id).isEmpty)
        #expect(try await store.fetchConversations(accountID: other.id).count == 1)
    }
}
