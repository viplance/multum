import Foundation
import MultumCore
import MultumProtocols

/// A separate actor lets Go's network callback wait for a SQLite commit without
/// blocking the UI or depending on the Facebook service actor's current operation.
actor FacebookIncomingMessageStore {
    let account: Account
    let store: SQLiteStore
    let onMessagesSaved: @Sendable (UUID, [Message]) -> Void

    init(account: Account, store: SQLiteStore, onMessagesSaved: @escaping @Sendable (UUID, [Message]) -> Void) {
        self.account = account
        self.store = store
        self.onMessagesSaved = onMessagesSaved
    }

    func save(conversationJSON: String, messageJSON: String) async throws {
        guard let incoming = try FacebookNativeMapper.conversations(json: "[" + conversationJSON + "]", accountID: account.id).first else {
            throw ProviderError.protocolError("Incoming Messenger chat is missing.")
        }
        guard !(try FacebookNativeMapper.messages(json: messageJSON, account: account, conversation: incoming)).isEmpty else {
            throw ProviderError.protocolError("Incoming Messenger message belongs to another chat.")
        }
        try await store.upsertConversation(incoming)
        guard let conversation = try await store.fetchConversations(accountID: account.id, remoteID: incoming.remoteID).first else {
            throw ProviderError.protocolError("Incoming Messenger chat could not be stored.")
        }
        let messages = try FacebookNativeMapper.messages(json: messageJSON, account: account, conversation: conversation)
        guard !messages.isEmpty else { throw ProviderError.protocolError("Incoming Messenger message belongs to another chat.") }
        let fresh = try await store.upsertIncomingMessages(messages)
        onMessagesSaved(conversation.id, fresh)
    }
}

private final class IncomingSaveResult: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<Void, Error>?
    func set(_ result: Result<Void, Error>) { lock.lock(); defer { lock.unlock() }; value = result }
    func get() throws {
        lock.lock()
        defer { lock.unlock() }
        guard let value else { throw ProviderError.protocolError("Messenger persistence did not complete.") }
        try value.get()
    }
}

final class FacebookLiveMessageSink: NSObject, MessengerbridgeMessageSinkProtocol, @unchecked Sendable {
    private let incoming: FacebookIncomingMessageStore

    init(account: Account, store: SQLiteStore, onMessagesSaved: @escaping @Sendable (UUID, [Message]) -> Void) {
        incoming = FacebookIncomingMessageStore(account: account, store: store, onMessagesSaved: onMessagesSaved)
    }

    func storeMessage(_ conversationJSON: String?, messageJSON: String?) throws {
        guard let conversationJSON, let messageJSON else { throw ProviderError.protocolError("Empty incoming Messenger message.") }
        let finished = DispatchSemaphore(value: 0)
        let result = IncomingSaveResult()
        let incoming = incoming
        Task.detached(priority: .userInitiated) {
            do {
                try await incoming.save(conversationJSON: conversationJSON, messageJSON: messageJSON)
                result.set(.success(()))
            } catch { result.set(.failure(error)) }
            finished.signal()
        }
        finished.wait()
        try result.get()
    }
}
