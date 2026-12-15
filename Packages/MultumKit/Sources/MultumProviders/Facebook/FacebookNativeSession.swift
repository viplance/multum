import Foundation
import CryptoKit
import UniformTypeIdentifiers
import MultumCore
import MultumProtocols

/// Providers with a local transport may use a web sign-in without using DOM sync.
public protocol LocalClientProvider: MessengerProvider {}

public protocol NativeAttachmentDownloading: MessengerProvider {
    func downloadAttachment(account: Account, attachment: MessageAttachment, credentials: AccountCredentials) async throws -> String
}

private final class FacebookKeychainState: NSObject, MessengerbridgeStateStoreProtocol, @unchecked Sendable {
    let accountID: UUID
    let userID: String
    private let lock = NSLock()

    init(accountID: UUID, userID: String) {
        self.accountID = accountID
        self.userID = userID
    }

    func save(_ stateJSON: String?) throws {
        guard let stateJSON else { throw ProviderError.protocolError("Empty Messenger device state.") }
        lock.lock()
        defer { lock.unlock() }
        var credentials = KeychainStore.shared.load(for: accountID)
        guard credentials.cookies["c_user"] == userID else {
            throw ProviderError.authenticationFailed("Messenger account changed; reconnect before saving device keys.")
        }
        credentials.secrets["facebookNativeState"] = stateJSON
        try KeychainStore.shared.save(credentials, for: accountID)
    }
}

private final class FacebookNativeSession: @unchecked Sendable {
    let client: MessengerbridgeSession
    let stateStore: FacebookKeychainState
    let cookieSignature: String

    init(accountID: UUID, credentials: AccountCredentials) throws {
        stateStore = FacebookKeychainState(accountID: accountID, userID: credentials.cookies["c_user"] ?? "")
        cookieSignature = Self.signature(credentials)
        let cookies = credentials.cookies.filter { !$0.key.hasPrefix("_") }
        let json = String(decoding: try JSONEncoder().encode(cookies), as: UTF8.self)
        var error: NSError?
        guard let client = MessengerbridgeNewClient(accountID.uuidString, json, credentials.secrets["facebookNativeState"] ?? "", stateStore, &error) else {
            throw error ?? ProviderError.networkFailure("Could not initialize Messenger's native client.")
        }
        self.client = client
    }

    static func signature(_ credentials: AccountCredentials) -> String {
        let identity = ["c_user", "xs", "datr"].map { credentials.cookies[$0] ?? "" }.joined(separator: "\u{0}")
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func conversations() throws -> String {
        var error: NSError?
        let json = client.syncConversationsJSON(&error)
        if let error { throw error }
        return json
    }

    func messages(remoteID: String, pin: String) throws -> String {
        var error: NSError?
        let json = client.syncMessagesJSON(remoteID, pin: pin, error: &error)
        if let error { throw error }
        return json
    }

    func send(remoteID: String, body: String, replyID: String) throws -> String {
        var error: NSError?
        let remoteID = client.sendText(remoteID, body: body, replyID: replyID, error: &error)
        if let error { throw error }
        return remoteID
    }

    func restoreWeb(userID: String, deviceJSON: String, verificationThread: String) throws -> Int {
        var count = 0
        try client.importWebHistoryDevice(userID, deviceJSON: deviceJSON, verificationThread: verificationThread, ret0_: &count)
        return count
    }

    func download(payload: String) throws -> Data {
        let data = try client.downloadMedia(payload)
        guard !data.isEmpty else { throw ProviderError.networkFailure("Messenger returned an empty attachment.") }
        return data
    }

    func stop() { try? client.stop() }
}

public actor FacebookNativeService {
    public static let shared = FacebookNativeService()
    private var sessions: [UUID: FacebookNativeSession] = [:]
    private var pendingSessions: [UUID: Task<FacebookNativeSession, Error>] = [:]

    private func session(account: Account, credentials: AccountCredentials) async throws -> FacebookNativeSession {
        if let pending = pendingSessions[account.id] {
            _ = try await pending.value
            return try await session(account: account, credentials: credentials)
        }
        if let existing = sessions[account.id], existing.cookieSignature == FacebookNativeSession.signature(credentials) {
            return existing
        }
        let previous = sessions.removeValue(forKey: account.id)
        let pending = Task<FacebookNativeSession, Error> {
            defer { pendingSessions.removeValue(forKey: account.id) }
            if let previous { await Task.detached { previous.stop() }.value }
            // A stopped session may have saved fresher ratchet/history keys.
            var current = credentials
            let saved = KeychainStore.shared.load(for: account.id)
            if saved.cookies["c_user"] == credentials.cookies["c_user"],
               let state = saved.secrets["facebookNativeState"] { current.secrets["facebookNativeState"] = state }
            let created = try FacebookNativeSession(accountID: account.id, credentials: current)
            sessions[account.id] = created
            return created
        }
        pendingSessions[account.id] = pending
        return try await pending.value
    }

    public func conversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        let session = try await session(account: account, credentials: credentials)
        let json = try await Task.detached(priority: .userInitiated) { try session.conversations() }.value
        return try FacebookNativeMapper.conversations(json: json, accountID: account.id)
    }

    public func messages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] {
        let session = try await session(account: account, credentials: credentials)
        let pin = credentials.secrets["messengerPIN"] ?? ""
        let json = try await Task.detached(priority: .userInitiated) { try session.messages(remoteID: conversation.remoteID, pin: pin) }.value
        return try FacebookNativeMapper.messages(json: json, account: account, conversation: conversation)
    }

    public func send(account: Account, conversation: Conversation, body: String, replyTo: Message?, credentials: AccountCredentials) async throws -> Message {
        let session = try await session(account: account, credentials: credentials)
        let remoteID = try await Task.detached(priority: .userInitiated) {
            try session.send(remoteID: conversation.remoteID, body: body, replyID: replyTo?.remoteID ?? "")
        }.value
        return Message(conversationID: conversation.id, accountID: account.id, providerID: .facebook, remoteID: remoteID,
                       senderID: credentials.cookies["c_user"] ?? "me", senderName: "You", body: body, timestamp: Date(),
                       isOutgoing: true, deliveryStatus: .sent, replyToMessageID: replyTo?.remoteID)
    }

    public func download(account: Account, attachment: MessageAttachment, credentials: AccountCredentials) async throws -> String {
        guard let payload = attachment.remotePayload else { throw ProviderError.protocolError("Messenger media reference is missing.") }
        let session = try await session(account: account, credentials: credentials)
        let directory = (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("MultumChat/Messenger/\(account.id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let key = SHA256.hash(data: Data(payload.utf8)).map { String(format: "%02x", $0) }.joined()
        let ext = UTType(mimeType: attachment.mimeType)?.preferredFilenameExtension ?? "bin"
        let target = directory.appendingPathComponent(key).appendingPathExtension(ext)
        if FileManager.default.fileExists(atPath: target.path) { return target.path }
        let data = try await Task.detached(priority: .userInitiated) { try session.download(payload: payload) }.value
        try data.write(to: target, options: .atomic)
        return target.path
    }

    public func restoreFromWeb(account: Account, conversation: Conversation?, userID: String, deviceJSON: String) async throws -> Int {
        let credentials = KeychainStore.shared.load(for: account.id)
        guard credentials.cookies["c_user"] == userID else { throw ProviderError.authenticationFailed("Messenger recovery account mismatch.") }
        let session = try await session(account: account, credentials: credentials)
        return try await Task.detached(priority: .userInitiated) {
            try session.restoreWeb(userID: userID, deviceJSON: deviceJSON, verificationThread: conversation?.remoteID ?? "")
        }.value
    }

    public func disconnect(accountID: UUID) async {
        if let pending = pendingSessions[accountID] { _ = try? await pending.value }
        guard let session = sessions.removeValue(forKey: accountID) else { return }
        await Task.detached { session.stop() }.value
    }
}

public enum FacebookNativeMapper {
    private struct ConversationPayload: Decodable {
        let remoteID: String
        let title: String
        let isGroup: Bool
        let unreadCount: Int
        let lastMessageTimestamp: Int64
        let lastMessagePreview: String
        let avatarURL: String
    }

    public static func conversations(json: String, accountID: UUID) throws -> [Conversation] {
        try JSONDecoder().decode([ConversationPayload].self, from: Data(json.utf8)).map { item in
            Conversation(accountID: accountID, providerID: .facebook, remoteID: item.remoteID, title: item.title,
                         subtitle: "Facebook Messenger", isGroup: item.isGroup, unreadCount: item.unreadCount,
                         lastMessageAt: Date(timeIntervalSince1970: TimeInterval(item.lastMessageTimestamp)),
                         lastMessagePreview: item.lastMessagePreview, avatarURL: item.avatarURL.isEmpty ? nil : item.avatarURL)
        }
    }

    public static func messages(json: String, account: Account, conversation: Conversation) throws -> [Message] {
        let payloads = try JSONDecoder().decode([NativeMessagePayload].self, from: Data(json.utf8))
        return NativeProtocolMapper.toMessages(payloads.filter { $0.conversationRemoteID == conversation.remoteID },
                                             accountID: account.id, conversationID: conversation.id, providerID: .facebook)
    }
}
