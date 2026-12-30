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
    public var onInboxRead: @Sendable (UUID, String, Int) -> Void
    public var onMessageReactions: @Sendable (UUID, String, String, [NativeReactionPayload]) -> Void
    public var onArchiveState: @Sendable (UUID, String, Bool) -> Void
    public var onPresence: @Sendable (UUID, String, UserPresence) -> Void
    public var onIncomingCall: @Sendable (UUID, String, String, String, Bool) -> Void
    public var onCallReady: @Sendable (UUID, TelegramCallReadyPayload) -> Void
    public var onCallSignalingData: @Sendable (UUID, String, String) -> Void
    public var onCallEnded: @Sendable (UUID, String, String) -> Void

    public init(
        onQRCode: @escaping @Sendable (UUID, String) -> Void = { _, _ in },
        onNeedPassword: @escaping @Sendable (UUID, String) -> Void = { _, _ in },
        onConnected: @escaping @Sendable (UUID, String, String) -> Void = { _, _, _ in },
        onDisconnected: @escaping @Sendable (UUID, String) -> Void = { _, _ in },
        onConversation: @escaping @Sendable (NativeConversationUpdate) -> Void = { _ in },
        onMessages: @escaping @Sendable (UUID, [NativeMessagePayload]) -> Void = { _, _ in },
        onOutboxRead: @escaping @Sendable (UUID, String, Int) -> Void = { _, _, _ in },
        onInboxRead: @escaping @Sendable (UUID, String, Int) -> Void = { _, _, _ in },
        onMessageReactions: @escaping @Sendable (UUID, String, String, [NativeReactionPayload]) -> Void = { _, _, _, _ in },
        onArchiveState: @escaping @Sendable (UUID, String, Bool) -> Void = { _, _, _ in },
        onPresence: @escaping @Sendable (UUID, String, UserPresence) -> Void = { _, _, _ in },
        onIncomingCall: @escaping @Sendable (UUID, String, String, String, Bool) -> Void = { _, _, _, _, _ in },
        onCallReady: @escaping @Sendable (UUID, TelegramCallReadyPayload) -> Void = { _, _ in },
        onCallSignalingData: @escaping @Sendable (UUID, String, String) -> Void = { _, _, _ in },
        onCallEnded: @escaping @Sendable (UUID, String, String) -> Void = { _, _, _ in }
    ) {
        self.onQRCode = onQRCode
        self.onNeedPassword = onNeedPassword
        self.onConnected = onConnected
        self.onDisconnected = onDisconnected
        self.onConversation = onConversation
        self.onMessages = onMessages
        self.onOutboxRead = onOutboxRead
        self.onInboxRead = onInboxRead
        self.onMessageReactions = onMessageReactions
        self.onArchiveState = onArchiveState
        self.onPresence = onPresence
        self.onIncomingCall = onIncomingCall
        self.onCallReady = onCallReady
        self.onCallSignalingData = onCallSignalingData
        self.onCallEnded = onCallEnded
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

    func onInboxRead(_ accountID: String?, chatRemoteID: String?, unreadCount: Int) {
        guard let chatRemoteID, !chatRemoteID.isEmpty else { return }
        callbacks.onInboxRead(self.accountID, chatRemoteID, unreadCount)
    }

    func onMessageReactionsJSON(_ accountID: String?, chatRemoteID: String?, messageRemoteID: String?, jsonPayload: String?) {
        guard let chatRemoteID, !chatRemoteID.isEmpty,
              let messageRemoteID, !messageRemoteID.isEmpty,
              let jsonPayload else { return }
        let reactions = NativePayloadDecoder.decodeReactions(json: jsonPayload)
        callbacks.onMessageReactions(self.accountID, chatRemoteID, messageRemoteID, reactions)
    }

    func onArchiveState(_ accountID: String?, chatRemoteID: String?, archived: Bool) {
        guard let chatRemoteID, !chatRemoteID.isEmpty else { return }
        callbacks.onArchiveState(self.accountID, chatRemoteID, archived)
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

    func onCallReadyJSON(_ accountID: String?, callID: String?, jsonPayload: String?) {
        guard let jsonPayload, let data = jsonPayload.data(using: .utf8),
              let payload = try? JSONDecoder().decode(TelegramCallReadyPayload.self, from: data) else {
            return
        }
        callbacks.onCallReady(self.accountID, payload)
    }

    func onCallSignalingData(_ accountID: String?, callID: String?, dataBase64: String?) {
        guard let callID, !callID.isEmpty, let dataBase64, !dataBase64.isEmpty else { return }
        callbacks.onCallSignalingData(self.accountID, callID, dataBase64)
    }

    func onCallEnded(_ accountID: String?, callID: String?, reason: String?) {
        guard let callID, !callID.isEmpty else { return }
        callbacks.onCallEnded(self.accountID, callID, reason ?? "ended")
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

    public func syncForumTopics(chatRemoteID: String, limit: Int = 100) throws {
        try client.syncForumTopics(chatRemoteID, limit: limit)
    }

    public func fetchHistory(chatRemoteID: String, offsetMessageID: Int = 0, limit: Int = 50) throws {
        try client.fetchHistory(chatRemoteID, offsetMessageID: offsetMessageID, limit: limit)
    }

    public func sendTextMessage(chatRemoteID: String, body: String, replyToMessageID: Int = 0) throws -> Int {
        var sentID = 0
        try client.sendTextMessage(chatRemoteID, body: body, replyToMessageID: replyToMessageID, ret0_: &sentID)
        return sentID
    }

    public func sendMediaMessage(
        chatRemoteID: String,
        filePath: String,
        filename: String,
        mimeType: String,
        caption: String,
        replyToMessageID: Int = 0
    ) throws -> Int {
        var sentID = 0
        try client.sendMediaMessage(
            chatRemoteID,
            filePath: filePath,
            filename: filename,
            mimeType: mimeType,
            caption: caption,
            replyToMessageID: replyToMessageID,
            ret0_: &sentID
        )
        return sentID
    }

    public func refreshReactions(chatRemoteID: String, messageRemoteIDs: [String]) throws {
        let ids = messageRemoteIDs.compactMap { remoteID -> Int? in
            let rawID = remoteID.hasPrefix("tg-") ? String(remoteID.dropFirst(3)) : remoteID
            guard let id = Int(rawID), id > 0 else { return nil }
            return id
        }
        guard !ids.isEmpty else { return }
        let json = String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
        try client.refreshReactions(chatRemoteID, messageIDsJSON: json)
    }

    public struct StickerItem: Identifiable, Codable, Sendable, Hashable {
        public let id: String
        public let accessHash: String
        public let fileReference: String
        public let emoji: String
        public let mimeType: String
    }

    public func listRecentStickers() throws -> [StickerItem] {
        var listErr: NSError?
        let json = client.listRecentStickers(&listErr)
        if let listErr { throw listErr }
        guard let data = json.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([StickerItem].self, from: data)) ?? []
    }

    public func downloadSticker(_ sticker: StickerItem) throws -> String {
        var dlErr: NSError?
        let path = client.downloadSticker(
            sticker.id,
            accessHashStr: sticker.accessHash,
            fileRefB64: sticker.fileReference,
            mimeType: sticker.mimeType,
            error: &dlErr
        )
        if let dlErr { throw dlErr }
        return path
    }

    public func sendSticker(
        chatRemoteID: String,
        sticker: StickerItem,
        replyToMessageID: Int = 0
    ) throws -> Int {
        var msgID: Int = 0
        try client.sendSticker(
            chatRemoteID,
            docIDStr: sticker.id,
            accessHashStr: sticker.accessHash,
            fileRefB64: sticker.fileReference,
            replyToMessageID: replyToMessageID,
            ret0_: &msgID
        )
        return msgID
    }

    public func sendReaction(chatRemoteID: String, messageRemoteID: String, emoji: String) throws {
        let trimmedID = messageRemoteID.hasPrefix("tg-")
            ? String(messageRemoteID.dropFirst(3))
            : messageRemoteID
        guard let msgInt = Int(trimmedID), msgInt > 0 else {
            throw ProviderError.networkFailure("Invalid Telegram message ID for reaction.")
        }
        // Telegram's free reaction set does not accept 😂 (U+1F602) in many chats; map it to 🤣.
        let normalizedEmoji = emoji == "😂" ? "🤣" : emoji
        try client.sendReaction(chatRemoteID, messageID: msgInt, emoji: normalizedEmoji)
    }

    public func editMessage(chatRemoteID: String, messageRemoteID: String, newBody: String) throws {
        let trimmedID = messageRemoteID.hasPrefix("tg-")
            ? String(messageRemoteID.dropFirst(3))
            : messageRemoteID
        guard let msgInt = Int(trimmedID), msgInt > 0 else {
            throw ProviderError.networkFailure("Invalid Telegram message ID for edit.")
        }
        try client.editMessage(chatRemoteID, messageID: msgInt, newBody: newBody)
    }

    public func setArchived(chatRemoteID: String, archived: Bool) throws {
        try client.setArchived(chatRemoteID, archived: archived)
    }

    public func setPinned(chatRemoteID: String, pinned: Bool) throws {
        try client.setPinned(chatRemoteID, pinned: pinned)
    }

    public func markRead(chatRemoteID: String, maxMessageID: Int) throws {
        try client.markRead(chatRemoteID, maxMessageID: maxMessageID)
    }

    public func deleteMessages(chatRemoteID: String, messageRemoteIDs: [String], revoke: Bool = true) throws {
        let csv = messageRemoteIDs
            .map { $0.hasPrefix("tg-") ? String($0.dropFirst(3)) : $0 }
            .filter { !$0.isEmpty }
            .joined(separator: ",")
        guard !csv.isEmpty else { return }
        try client.deleteMessages(chatRemoteID, messageIDsCSV: csv, revoke: revoke)
    }

    public func forwardMessages(fromChatRemoteID: String, toChatRemoteID: String, messageRemoteIDs: [String]) throws {
        let csv = messageRemoteIDs
            .map { $0.hasPrefix("tg-") ? String($0.dropFirst(3)) : $0 }
            .filter { !$0.isEmpty }
            .joined(separator: ",")
        guard !csv.isEmpty else { return }
        try client.forwardMessages(fromChatRemoteID, toChatRemoteID: toChatRemoteID, messageIDsCSV: csv)
    }

    public func getPeerProfile(chatRemoteID: String) throws -> [InformationField] {
        var callErr: NSError?
        let rawJSON = client.getPeerProfile(chatRemoteID, error: &callErr)
        if let callErr { throw callErr }
        guard let data = rawJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        var fields: [InformationField] = []
        if let username = dict["username"] as? String, !username.isEmpty {
            fields.append(InformationField("Username", username))
        }
        if let phone = dict["phone"] as? String, !phone.isEmpty {
            fields.append(InformationField("Phone", phone))
        }
        if let bio = dict["bio"] as? String, !bio.isEmpty {
            fields.append(InformationField("Bio", bio))
        }
        if let count = dict["participantsCount"] as? Int, count > 0 {
            fields.append(InformationField("Members", "\(count)"))
        }
        return fields
    }

    public func getChatParticipants(chatRemoteID: String) throws -> [ContactInformation] {
        var callErr: NSError?
        let rawJSON = client.getChatParticipants(chatRemoteID, error: &callErr)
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
            if let username = item["username"] as? String, !username.isEmpty {
                fields.append(InformationField("Username", "@\(username)"))
            }
            if let phone = item["phone"] as? String, !phone.isEmpty {
                fields.append(InformationField("Phone", phone))
            }
            let isSelf = (item["isSelf"] as? Bool) ?? false
            return ContactInformation(id: id, name: name, fields: fields, isSelf: isSelf)
        }
    }

    public func pinMessage(chatRemoteID: String, messageRemoteID: String, pinned: Bool) throws {
        let trimmedID = messageRemoteID.hasPrefix("tg-") ? String(messageRemoteID.dropFirst(3)) : messageRemoteID
        guard let msgInt = Int(trimmedID), msgInt > 0 else {
            throw ProviderError.networkFailure("Invalid Telegram message ID for pin.")
        }
        try client.pinMessage(chatRemoteID, messageID: msgInt, unpin: !pinned)
    }

    public func startCall(chatRemoteID: String, isVideo: Bool) throws -> String {
        var callErr: NSError?
        let callID = client.startCall(chatRemoteID, isVideo: isVideo, error: &callErr)
        if let callErr {
            throw callErr
        }
        return callID
    }

    public func discardCall(callID: String) throws {
        try client.discardCall(callID)
    }

    public func acceptCall(callID: String) throws {
        try client.acceptCall(callID)
    }

    public func sendSignalingData(callID: String, dataBase64: String) throws {
        try client.sendSignalingData(callID, dataBase64: dataBase64)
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

    public struct BotCallbackAnswer: Decodable, Sendable {
        public let message: String?
        public let alert: Bool
        public let url: String?
    }

    public struct WebViewSession: Decodable, Sendable {
        public let url: String
        public let queryID: Int64?
    }

    public struct BotMenuButton: Decodable, Sendable {
        public let text: String?
        public let url: String?
    }

    public func pressCallbackButton(chatRemoteID: String, messageRemoteID: String, dataBase64: String) throws -> BotCallbackAnswer {
        let trimmedID = messageRemoteID.hasPrefix("tg-") ? String(messageRemoteID.dropFirst(3)) : messageRemoteID
        guard let msgInt = Int(trimmedID), msgInt > 0 else {
            throw ProviderError.networkFailure("Invalid Telegram message ID for callback button.")
        }
        var callErr: NSError?
        let json = client.pressCallbackButton(chatRemoteID, msgID: msgInt, dataBase64: dataBase64, error: &callErr)
        if let callErr { throw callErr }
        guard let data = json.data(using: .utf8) else {
            return BotCallbackAnswer(message: nil, alert: false, url: nil)
        }
        return (try? JSONDecoder().decode(BotCallbackAnswer.self, from: data))
            ?? BotCallbackAnswer(message: nil, alert: false, url: nil)
    }

    public func requestWebView(chatRemoteID: String, url: String = "", platform: String = "macos") throws -> WebViewSession {
        var callErr: NSError?
        let json = client.requestWebView(chatRemoteID, rawURL: url, platform: platform, error: &callErr)
        if let callErr { throw callErr }
        guard let data = json.data(using: .utf8),
              let session = try? JSONDecoder().decode(WebViewSession.self, from: data),
              !session.url.isEmpty else {
            throw ProviderError.networkFailure("Telegram did not return a Web App URL.")
        }
        return session
    }

    public func getBotMenuButton(chatRemoteID: String) throws -> BotMenuButton? {
        var callErr: NSError?
        let json = client.getBotMenuButton(chatRemoteID, error: &callErr)
        if let callErr { throw callErr }
        guard let data = json.data(using: .utf8),
              let button = try? JSONDecoder().decode(BotMenuButton.self, from: data),
              let url = button.url, !url.isEmpty else {
            return nil
        }
        return button
    }

    public static func convertMessages(
        _ payloads: [NativeMessagePayload],
        accountID: UUID,
        conversationID: UUID
    ) -> [Message] {
        NativePayloadDecoder.toMessages(payloads, accountID: accountID, conversationID: conversationID, providerID: .telegram)
    }
}
