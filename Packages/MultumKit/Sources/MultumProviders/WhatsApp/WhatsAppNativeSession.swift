import Foundation
import MultumCore
import MultumProtocols

public struct WhatsAppNativeCallbacks: Sendable {
    public var onQRCode: @Sendable (UUID, String) -> Void
    public var onConnected: @Sendable (UUID, String, String) -> Void
    public var onDisconnected: @Sendable (UUID, String) -> Void
    public var onConversation: @Sendable (NativeConversationUpdate) -> Void
    public var onMessages: @Sendable (UUID, [NativeMessagePayload]) -> Void
    public var onReaction: @Sendable (UUID, NativeReactionPayload) -> Void
    public var onMessageDeleted: @Sendable (UUID, String, String) -> Void
    public var onReceipt: @Sendable (UUID, NativeReceiptPayload) -> Void
    public var onArchiveState: @Sendable (UUID, String, Bool) -> Void
    public var onPinState: @Sendable (UUID, String, Bool) -> Void
    public var onPresence: @Sendable (UUID, String, UserPresence) -> Void
    public var onIncomingCall: @Sendable (UUID, String, String, String, Bool) -> Void
    public var onCallEnded: @Sendable (UUID, String) -> Void

    public init(
        onQRCode: @escaping @Sendable (UUID, String) -> Void = { _, _ in },
        onConnected: @escaping @Sendable (UUID, String, String) -> Void = { _, _, _ in },
        onDisconnected: @escaping @Sendable (UUID, String) -> Void = { _, _ in },
        onConversation: @escaping @Sendable (NativeConversationUpdate) -> Void = { _ in },
        onMessages: @escaping @Sendable (UUID, [NativeMessagePayload]) -> Void = { _, _ in },
        onReaction: @escaping @Sendable (UUID, NativeReactionPayload) -> Void = { _, _ in },
        onMessageDeleted: @escaping @Sendable (UUID, String, String) -> Void = { _, _, _ in },
        onReceipt: @escaping @Sendable (UUID, NativeReceiptPayload) -> Void = { _, _ in },
        onArchiveState: @escaping @Sendable (UUID, String, Bool) -> Void = { _, _, _ in },
        onPinState: @escaping @Sendable (UUID, String, Bool) -> Void = { _, _, _ in },
        onPresence: @escaping @Sendable (UUID, String, UserPresence) -> Void = { _, _, _ in },
        onIncomingCall: @escaping @Sendable (UUID, String, String, String, Bool) -> Void = { _, _, _, _, _ in },
        onCallEnded: @escaping @Sendable (UUID, String) -> Void = { _, _ in }
    ) {
        self.onQRCode = onQRCode
        self.onConnected = onConnected
        self.onDisconnected = onDisconnected
        self.onConversation = onConversation
        self.onMessages = onMessages
        self.onReaction = onReaction
        self.onMessageDeleted = onMessageDeleted
        self.onReceipt = onReceipt
        self.onArchiveState = onArchiveState
        self.onPinState = onPinState
        self.onPresence = onPresence
        self.onIncomingCall = onIncomingCall
        self.onCallEnded = onCallEnded
    }
}

private final class WhatsAppBridgeDelegate: NSObject, WhatsmeowbridgeEventHandlerProtocol, @unchecked Sendable {
    let accountID: UUID
    let callbacks: WhatsAppNativeCallbacks

    init(accountID: UUID, callbacks: WhatsAppNativeCallbacks) {
        self.accountID = accountID
        self.callbacks = callbacks
    }

    func onQRCode(_ accountID: String?, qrCode: String?) {
        guard let qrCode, !qrCode.isEmpty else { return }
        callbacks.onQRCode(self.accountID, qrCode)
    }

    func onConnected(_ accountID: String?, phone: String?, pushName: String?) {
        callbacks.onConnected(self.accountID, phone ?? "", pushName ?? "")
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

    func onReactionJSON(_ accountID: String?, jsonPayload: String?) {
        guard let jsonPayload,
              let reaction = NativePayloadDecoder.decodeReaction(json: jsonPayload) else {
            return
        }
        callbacks.onReaction(self.accountID, reaction)
    }

    func onMessageDeleted(_ accountID: String?, chatRemoteID: String?, messageRemoteID: String?) {
        guard let chatRemoteID, let messageRemoteID, !messageRemoteID.isEmpty else { return }
        callbacks.onMessageDeleted(self.accountID, chatRemoteID, messageRemoteID)
    }

    func onReceiptJSON(_ accountID: String?, jsonPayload: String?) {
        guard let jsonPayload,
              let receipt = NativePayloadDecoder.decodeReceipt(json: jsonPayload) else {
            return
        }
        callbacks.onReceipt(self.accountID, receipt)
    }

    func onArchiveState(_ accountID: String?, chatRemoteID: String?, archived: Bool) {
        guard let chatRemoteID, !chatRemoteID.isEmpty else { return }
        callbacks.onArchiveState(self.accountID, chatRemoteID, archived)
    }

    func onPinState(_ accountID: String?, chatRemoteID: String?, pinned: Bool) {
        guard let chatRemoteID, !chatRemoteID.isEmpty else { return }
        callbacks.onPinState(self.accountID, chatRemoteID, pinned)
    }

    func onPresence(_ accountID: String?, chatRemoteID: String?, presence: String?) {
        guard let chatRemoteID, !chatRemoteID.isEmpty,
              let presence, let parsed = UserPresence(rawValue: presence) else { return }
        callbacks.onPresence(self.accountID, chatRemoteID, parsed)
    }

    func onIncomingCall(_ accountID: String?, chatRemoteID: String?, peerName: String?, callID: String?, isVideo: Bool) {
        guard let chatRemoteID, let callID, !callID.isEmpty else { return }
        callbacks.onIncomingCall(self.accountID, chatRemoteID, peerName ?? chatRemoteID, callID, isVideo)
    }

    func onCallEnded(_ accountID: String?, callID: String?) {
        guard let callID, !callID.isEmpty else { return }
        callbacks.onCallEnded(self.accountID, callID)
    }
}

/// Native Swift wrapper around `whatsmeow` Multi-Device Go client for a single WhatsApp account.
public final class WhatsAppNativeSession: @unchecked Sendable {
    public let accountID: UUID
    private let client: WhatsmeowbridgeWhatsMeowClient
    private let delegate: WhatsAppBridgeDelegate

    public init(
        accountID: UUID,
        dbPath: String,
        mediaDirectoryPath: String,
        callbacks: WhatsAppNativeCallbacks
    ) throws {
        self.accountID = accountID
        let del = WhatsAppBridgeDelegate(accountID: accountID, callbacks: callbacks)
        self.delegate = del

        var err: NSError?
        guard let created = WhatsmeowbridgeNewClient(
            accountID.uuidString,
            dbPath,
            mediaDirectoryPath,
            del,
            &err
        ) else {
            throw err ?? ProviderError.networkFailure("Failed to initialize native WhatsApp client.")
        }
        self.client = created
    }

    public func start() throws {
        try client.start()
    }

    public func stop() {
        client.stop()
    }

    public func logout() throws {
        try client.logout()
    }

    public var isLoggedIn: Bool {
        client.isLoggedIn()
    }

    public var ownPhone: String {
        client.ownPhone()
    }

    public func sendTextMessage(chatRemoteID: String, body: String, replyToID: String?) throws -> String {
        var sendErr: NSError?
        let messageID = client.sendTextMessage(chatRemoteID, body: body, replyToID: replyToID ?? "", error: &sendErr)
        if let sendErr {
            throw sendErr
        }
        return messageID
    }

    public func sendMediaMessage(
        chatRemoteID: String,
        filePath: String,
        filename: String,
        mimeType: String,
        caption: String,
        replyToID: String?
    ) throws -> String {
        var sendErr: NSError?
        let messageID = client.sendMediaMessage(
            chatRemoteID,
            filePath: filePath,
            filename: filename,
            mimeType: mimeType,
            caption: caption,
            replyToID: replyToID ?? "",
            error: &sendErr
        )
        if let sendErr {
            throw sendErr
        }
        return messageID
    }

    public func requestOlderHistory(
        chatRemoteID: String,
        oldestMessageID: String,
        oldestSenderID: String,
        oldestIsFromMe: Bool,
        oldestTimestamp: Date,
        count: Int = 50
    ) throws {
        try client.requestOlderHistory(
            chatRemoteID,
            oldestMessageID: oldestMessageID,
            oldestSenderID: oldestSenderID,
            oldestIsFromMe: oldestIsFromMe,
            oldestTimestampUnix: Int64(oldestTimestamp.timeIntervalSince1970),
            count: count
        )
    }

    public func requestMessage(chatRemoteID: String, senderID: String, messageRemoteID: String) throws {
        try client.requestMessage(chatRemoteID, senderID: senderID, messageID: messageRemoteID)
    }

    public func downloadMedia(messageRemoteID: String, filename: String, remotePayload: String) throws -> String {
        var dlErr: NSError?
        let path = client.downloadMedia(messageRemoteID, filename: filename, remotePayloadJSON: remotePayload, error: &dlErr)
        if let dlErr {
            throw dlErr
        }
        return path
    }

    public func sendReaction(
        chatRemoteID: String,
        targetMessageID: String,
        targetSenderID: String,
        targetIsFromMe: Bool,
        emoji: String
    ) throws {
        try client.sendReaction(
            chatRemoteID,
            targetMessageID: targetMessageID,
            targetSenderID: targetSenderID,
            targetIsFromMe: targetIsFromMe,
            emoji: emoji
        )
    }

    public func revokeMessage(
        chatRemoteID: String,
        targetMessageID: String,
        targetSenderID: String,
        targetIsFromMe: Bool
    ) throws {
        try client.revokeMessage(
            chatRemoteID,
            targetMessageID: targetMessageID,
            targetSenderID: targetSenderID,
            targetIsFromMe: targetIsFromMe
        )
    }

    public func editMessage(
        chatRemoteID: String,
        targetMessageID: String,
        newBody: String
    ) throws {
        try client.editMessage(
            chatRemoteID,
            targetMessageID: targetMessageID,
            newBody: newBody
        )
    }

    public func pinMessage(
        chatRemoteID: String,
        targetMessageID: String,
        targetSenderID: String,
        targetIsFromMe: Bool,
        pinned: Bool
    ) throws {
        try client.pinMessage(
            chatRemoteID,
            targetMessageID: targetMessageID,
            targetSenderID: targetSenderID,
            targetIsFromMe: targetIsFromMe,
            pinned: pinned
        )
    }

    public func setArchived(chatRemoteID: String, archived: Bool) throws {
        try client.setArchived(chatRemoteID, archived: archived)
    }

    public func setPinned(chatRemoteID: String, pinned: Bool) throws {
        try client.setPinned(chatRemoteID, pinned: pinned)
    }

    public func markRead(chatRemoteID: String, messageIDs: [String], senderID: String = "") throws {
        guard !messageIDs.isEmpty else { return }
        let data = try JSONEncoder().encode(messageIDs)
        let json = String(data: data, encoding: .utf8) ?? "[]"
        try client.markRead(chatRemoteID, messageIDsJSON: json, senderID: senderID)
    }

    public func rejectCall(chatRemoteID: String, callID: String) throws {
        try client.rejectCall(chatRemoteID, callID: callID)
    }

    public func getGroupParticipants(chatRemoteID: String) throws -> [ContactInformation] {
        var callErr: NSError?
        let rawJSON = client.getGroupParticipants(chatRemoteID, error: &callErr)
        if let callErr {
            throw callErr
        }
        guard let data = rawJSON.data(using: .utf8),
              let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return items.compactMap { item in
            guard let id = item["id"] as? String,
                  let name = item["name"] as? String else { return nil }
            var fields: [InformationField] = []
            if let role = item["role"] as? String, !role.isEmpty {
                fields.append(InformationField("Role", role))
            }
            if let phone = item["phone"] as? String, !phone.isEmpty {
                fields.append(InformationField("Phone", phone))
            }
            let isSelf = (item["isSelf"] as? Bool) ?? false
            return ContactInformation(id: id, name: name, fields: fields, isSelf: isSelf)
        }
    }

    public static func convertMessages(
        _ payloads: [NativeMessagePayload],
        accountID: UUID,
        conversationID: UUID
    ) -> [Message] {
        NativePayloadDecoder.toMessages(payloads, accountID: accountID, conversationID: conversationID, providerID: .whatsapp)
    }
}
