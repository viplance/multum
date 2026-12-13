import Foundation
import MultumCore
import MultumProtocols

public struct TelegramNativeCallbacks: Sendable {
    public var onQRCode: @Sendable (UUID, String) -> Void
    public var onNeedPassword: @Sendable (UUID, String) -> Void
    public var onConnected: @Sendable (UUID, String, String) -> Void
    public var onDisconnected: @Sendable (UUID, String) -> Void
    public var onConversation: @Sendable (NativeConversationUpdate) -> Void
    public var onMessages: @Sendable (UUID, [NativeMessagePayload]) -> Void
    public var onOutboxRead: @Sendable (UUID, String, Int) -> Void

    public init(
        onQRCode: @escaping @Sendable (UUID, String) -> Void = { _, _ in },
        onNeedPassword: @escaping @Sendable (UUID, String) -> Void = { _, _ in },
        onConnected: @escaping @Sendable (UUID, String, String) -> Void = { _, _, _ in },
        onDisconnected: @escaping @Sendable (UUID, String) -> Void = { _, _ in },
        onConversation: @escaping @Sendable (NativeConversationUpdate) -> Void = { _ in },
        onMessages: @escaping @Sendable (UUID, [NativeMessagePayload]) -> Void = { _, _ in },
        onOutboxRead: @escaping @Sendable (UUID, String, Int) -> Void = { _, _, _ in }
    ) {
        self.onQRCode = onQRCode
        self.onNeedPassword = onNeedPassword
        self.onConnected = onConnected
        self.onDisconnected = onDisconnected
        self.onConversation = onConversation
        self.onMessages = onMessages
        self.onOutboxRead = onOutboxRead
    }
}

private final class TelegramBridgeDelegate: NSObject, TelegrambridgeTelegramEventHandlerProtocol, @unchecked Sendable {
    let accountID: UUID
    let callbacks: TelegramNativeCallbacks

    init(accountID: UUID, callbacks: TelegramNativeCallbacks) {
        self.accountID = accountID
        self.callbacks = callbacks
    }

    func onQRCode(_ accountID: String?, loginURL: String?) {
        guard let loginURL, !loginURL.isEmpty else { return }
        callbacks.onQRCode(self.accountID, loginURL)
    }

    func onNeedPassword(_ accountID: String?, hint: String?) {
        callbacks.onNeedPassword(self.accountID, hint ?? "")
    }

    func onConnected(_ accountID: String?, identifier: String?, displayName: String?) {
        callbacks.onConnected(self.accountID, identifier ?? "", displayName ?? "")
    }

    func onDisconnected(_ accountID: String?, reason: String?) {
        callbacks.onDisconnected(self.accountID, reason ?? "Disconnected")
    }

    func onConversationJSON(_ accountID: String?, jsonPayload: String?) {
        guard let jsonPayload,
              let conv = NativePayloadDecoder.decodeConversation(accountID: self.accountID, json: jsonPayload) else {
            return
        }
        callbacks.onConversation(conv)
    }

    func onMessagesJSON(_ accountID: String?, jsonPayload: String?) {
        guard let jsonPayload else { return }
        let msgs = NativePayloadDecoder.decodeMessages(json: jsonPayload)
        if !msgs.isEmpty {
            callbacks.onMessages(self.accountID, msgs)
        }
    }

    func onOutboxRead(_ accountID: String?, chatRemoteID: String?, maxMessageID: Int) {
        guard let chatRemoteID, !chatRemoteID.isEmpty, maxMessageID > 0 else { return }
        callbacks.onOutboxRead(self.accountID, chatRemoteID, maxMessageID)
    }
}

/// Native Swift wrapper around `gotd/td` MTProto Go client for a single Telegram account.
public final class TelegramNativeSession: @unchecked Sendable {
    public let accountID: UUID
    private let client: TelegrambridgeTelegramClient
    private let delegate: TelegramBridgeDelegate

    public init(
        accountID: UUID,
        apiID: Int,
        apiHash: String,
        sessionPath: String,
        mediaDirectoryPath: String,
        callbacks: TelegramNativeCallbacks
    ) throws {
        self.accountID = accountID
        let del = TelegramBridgeDelegate(accountID: accountID, callbacks: callbacks)
        self.delegate = del

        var err: NSError?
        guard let created = TelegrambridgeNewClient(
            accountID.uuidString,
            apiID,
            apiHash,
            sessionPath,
            mediaDirectoryPath,
            del,
            &err
        ) else {
            throw err ?? ProviderError.networkFailure("Failed to initialize native Telegram client.")
        }
        self.client = created
    }

    public func start() throws {
        try client.start()
    }

    public func submitPassword(_ password: String) {
        client.submitPassword(password)
    }

    public func stop() {
        client.stop()
    }

    public func logout() throws {
        try client.logout()
    }

    public var isConnected: Bool {
        client.isConnected()
    }

    public func syncDialogs(limit: Int = 60) throws {
        try client.syncDialogs(limit)
    }

    public func fetchHistory(chatRemoteID: String, offsetMessageID: Int = 0, limit: Int = 50) throws {
        try client.fetchHistory(chatRemoteID, offsetMessageID: offsetMessageID, limit: limit)
    }

    public func sendTextMessage(chatRemoteID: String, body: String, replyToMessageID: Int = 0) throws -> Int {
        var sentID = 0
        try client.sendTextMessage(chatRemoteID, body: body, replyToMessageID: replyToMessageID, ret0_: &sentID)
        return sentID
    }

    public func downloadMedia(messageRemoteID: String, filename: String, remotePayload: String) throws -> String {
        let strippedID = messageRemoteID.hasPrefix("tg-")
            ? String(messageRemoteID.dropFirst(3))
            : messageRemoteID
        var dlErr: NSError?
        let path = client.downloadMedia(strippedID, filename: filename, remotePayloadJSON: remotePayload, error: &dlErr)
        if let dlErr {
            throw dlErr
        }
        return path
    }

    public static func convertMessages(
        _ payloads: [NativeMessagePayload],
        accountID: UUID,
        conversationID: UUID
    ) -> [Message] {
        NativePayloadDecoder.toMessages(payloads, accountID: accountID, conversationID: conversationID, providerID: .telegram)
    }
}
