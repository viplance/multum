import Foundation
import Testing
@testable import MultumCore

private struct ReceiptOnlyTestProvider: MessengerProvider, MessageReceiptRefreshing {
    let descriptor = ProviderDescriptor(id: ProviderID(rawValue: "receipt-test"), displayName: "Receipts", shortName: "R",
                                        brandColorHex: "#000000", sfSymbolName: "message", authStrategy: .webSession,
                                        authFields: [], capabilities: [.directMessages])
    func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        AuthResult(isAuthenticated: true, accountIdentifier: account.accountIdentifier)
    }
    func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] { [] }
    func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] { [] }
    func refreshMessageReceipts(account: Account, conversation: Conversation, messages: [Message], credentials: AccountCredentials) async throws -> [Message] {
        messages.map { $0.updatingDeliveryStatus(.read) }
    }
    func sendMessage(account: Account, conversation: Conversation, body: String, replyTo: Message?, subject: String?, credentials: AccountCredentials) async throws -> Message {
        throw ProviderError.unsupportedCapability("test")
    }
    func initiateCall(account: Account, conversation: Conversation, mediaKind: CallMediaKind, credentials: AccountCredentials) async throws -> CallSession {
        throw ProviderError.unsupportedCapability("test")
    }
    func disconnect(account: Account) async {}
}

@Suite("Message read receipt refresh")
struct MessageReceiptRefreshTests {
    @Test("Receipts update an active chat and request a UI reload even without new messages or metadata")
    func receiptsWithoutNewMessages() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let provider = ReceiptOnlyTestProvider()
        let account = Account(providerID: provider.descriptor.id, displayName: "Account", accountIdentifier: "me")
        try await store.upsertAccount(account)
        let chat = Conversation(accountID: account.id, providerID: account.providerID, remoteID: "chat", title: "Peer")
        try await store.upsertConversation(chat)
        let sent = Message(conversationID: chat.id, accountID: account.id, providerID: account.providerID, remoteID: "sent",
                            senderID: "me", senderName: "You", body: "Keep this body", isOutgoing: true, deliveryStatus: .sent)
        let failed = Message(conversationID: chat.id, accountID: account.id, providerID: account.providerID, remoteID: "failed",
                              senderID: "me", senderName: "You", body: "Unsent", isOutgoing: true, deliveryStatus: .failed)
        try await store.upsertMessages([sent, failed])
        let registry = ProviderRegistry()
        registry.register(provider)
        let coordinator = SyncCoordinator(store: store, registry: registry, keychain: KeychainStore(inMemoryOnly: true),
                                           notifications: NotificationCoordinator(allowSystemCenter: false))
        await coordinator.setPrioritizedConversation(chat.id)
        let summary = await coordinator.syncAllAccounts()
        let saved = try await store.fetchMessages(conversationID: chat.id)
        #expect(saved.first(where: { $0.remoteID == "sent" })?.deliveryStatus == .read)
        #expect(saved.first(where: { $0.remoteID == "sent" })?.body == "Keep this body")
        #expect(saved.first(where: { $0.remoteID == "failed" })?.deliveryStatus == .failed)
        #expect(summary.newMessages == 0)
        #expect(summary.updatedConversations > 0)
    }
}
