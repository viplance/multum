import Foundation
import CryptoKit
import UniformTypeIdentifiers
import MultumCore
import MultumProtocols
import OSLog

// Native calls block while waiting for network I/O and can synchronously call
// the SQLite sink. Keep them off Swift's cooperative executor so the sink's
// database task always has a worker available, including on iOS devices.
private func runFacebookNative<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(with: Result(catching: operation))
        }
    }
}

private final class FacebookDiagnosticJournal: NSObject, MessengerbridgeDiagnosticLoggerProtocol, @unchecked Sendable {
    static let shared = FacebookDiagnosticJournal()
    private let logger = Logger(subsystem: "enotix.MultumChat", category: "MessengerDelivery")

    func log(_ eventJSON: String?) {
        guard let eventJSON else { return }
        // The bridge emits fixed event names, counts, flags and hashed references only.
        logger.notice("\(eventJSON, privacy: .public)")
    }

    func recordMapping(accountID: UUID, remoteID: String, received: Int, mapped: Int) {
        func reference(_ value: String) -> String {
            SHA256.hash(data: Data(value.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        }
        let accountRef = reference(accountID.uuidString)
        let threadRef = reference(accountID.uuidString + "\u{0}" + remoteID.replacingOccurrences(of: "fb:", with: ""))
        logger.notice("message_mapping_completed account_ref=\(accountRef, privacy: .public) thread_ref=\(threadRef, privacy: .public) received=\(received) mapped=\(mapped)")
    }
}

final class FacebookKeychainState: NSObject, MessengerbridgeStateStoreProtocol, @unchecked Sendable {
    let accountID: UUID
    let userID: String
    private let lock = NSLock()
    private var savedSignature: String
    private let keychain: KeychainStore
    var cookieSignature: String {
        lock.lock()
        defer { lock.unlock() }
        return savedSignature
    }

    init(accountID: UUID, credentials: AccountCredentials, keychain: KeychainStore = .shared) {
        self.accountID = accountID
        self.keychain = keychain
        self.userID = credentials.cookies["c_user"] ?? ""
        self.savedSignature = FacebookNativeSession.signature(credentials)
    }

    func save(_ stateJSON: String?) throws {
        guard let stateJSON else { throw ProviderError.protocolError("Empty Messenger device state.") }
        lock.lock()
        defer { lock.unlock() }
        let object = try JSONSerialization.jsonObject(with: Data(stateJSON.utf8)) as? [String: Any]
        guard object?["accountID"] as? String == accountID.uuidString,
              object?["userID"] as? String == userID,
              object?["version"] as? Int == 1 else {
            throw ProviderError.authenticationFailed("Messenger device snapshot belongs to a different account or is invalid.")
        }
        let cookies = object?["cookies"] as? [String: String] ?? [:]
        let updated = try keychain.update(for: accountID) { credentials in
            guard credentials.cookies["c_user"] == userID,
                  FacebookNativeSession.signature(credentials) == savedSignature,
                  cookies["c_user"] == nil || cookies["c_user"] == userID else {
                throw ProviderError.authenticationFailed("Messenger session changed; refusing to overwrite cookies or device keys.")
            }
            credentials.cookies.merge(cookies) { _, new in new }
            credentials.secrets["facebookNativeState"] = stateJSON
        }
        savedSignature = FacebookNativeSession.signature(updated)
    }
}

private final class FacebookNativeSession: @unchecked Sendable {
    let client: MessengerbridgeSession
    let stateStore: FacebookKeychainState
    var cookieSignature: String { stateStore.cookieSignature }
    private let liveLock = NSLock()
    private var liveSink: FacebookLiveMessageSink?

    init(accountID: UUID, credentials: AccountCredentials) throws {
        stateStore = FacebookKeychainState(accountID: accountID, credentials: credentials)
        let cookies = credentials.cookies.filter { !$0.key.hasPrefix("_") }
        let json = String(decoding: try JSONEncoder().encode(cookies), as: UTF8.self)
        var error: NSError?
        guard let client = MessengerbridgeNewClient(accountID.uuidString, json, credentials.secrets["facebookNativeState"] ?? "", stateStore, &error) else {
            throw error ?? ProviderError.networkFailure("Could not initialize Messenger's native client.")
        }
        self.client = client
        client.setDiagnosticLogger(FacebookDiagnosticJournal.shared)
    }

    static func signature(_ credentials: AccountCredentials) -> String {
        let identity = ["c_user", "xs", "datr"].map { credentials.cookies[$0] ?? "" }.joined(separator: "\u{0}")
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func startReceiving(account: Account, store: SQLiteStore, onMessagesSaved: @escaping @Sendable (UUID, [Message]) -> Void) throws {
        liveLock.lock()
        defer { liveLock.unlock() }
        if liveSink == nil {
            let sink = FacebookLiveMessageSink(account: account, store: store, onMessagesSaved: onMessagesSaved)
            liveSink = sink
            client.setMessageSink(sink)
        }
        try client.start()
    }

    func conversations() throws -> String {
        var error: NSError?
        let json = client.syncConversationsJSON(&error)
        if let error { throw error }
        return json
    }

    func openDirectConversation(participantID: String) throws -> String {
        var error: NSError?
        let id = client.openDirectConversation(participantID, error: &error)
        if let error { throw error }
        return id
    }

    func messages(remoteID: String) throws -> String {
        var error: NSError?
        let json = client.syncMessagesJSON(remoteID, error: &error)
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
    private var lastSavedKeyAttempt: [UUID: Date] = [:]
    private struct LiveConfiguration: Sendable {
        let account: Account
        let store: SQLiteStore
        let onMessagesSaved: @Sendable (UUID, [Message]) -> Void
    }
    private var liveConfigurations: [UUID: LiveConfiguration] = [:]

    private func session(account: Account, credentials: AccountCredentials) async throws -> FacebookNativeSession {
        let savedCredentials = KeychainStore.shared.load(for: account.id)
        let credentials = savedCredentials == .empty ? credentials : savedCredentials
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
            if let previous {
                // A replacement sign-in deliberately invalidates the old writer.
                // Stop still closes its device DB even when the final save is refused.
                _ = try? await runFacebookNative { previous.stop() }
            }
            // A stopped session may have saved fresher ratchet/history keys.
            let saved = KeychainStore.shared.load(for: account.id)
            guard saved.cookies["c_user"] == credentials.cookies["c_user"] else { throw CancellationError() }
            let current = saved
            let created = try FacebookNativeSession(accountID: account.id, credentials: current)
            sessions[account.id] = created
            if let configuration = liveConfigurations[account.id] {
                try await runFacebookNative {
                    try created.startReceiving(account: configuration.account, store: configuration.store,
                                               onMessagesSaved: configuration.onMessagesSaved)
                }
            }
            return created
        }
        pendingSessions[account.id] = pending
        return try await pending.value
    }

    public func startReceiving(account: Account, credentials: AccountCredentials, store: SQLiteStore,
                               onMessagesSaved: @escaping @Sendable (UUID, [Message]) -> Void) async throws {
        liveConfigurations[account.id] = LiveConfiguration(account: account, store: store, onMessagesSaved: onMessagesSaved)
        let current = try await session(account: account, credentials: credentials)
        try await runFacebookNative {
            try current.startReceiving(account: account, store: store, onMessagesSaved: onMessagesSaved)
        }
    }

    public func conversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        let session = try await session(account: account, credentials: credentials)
        let json = try await runFacebookNative { try session.conversations() }
        return try FacebookNativeMapper.conversations(json: json, accountID: account.id)
    }

    public func openDirectConversation(account: Account, participantID: String, credentials: AccountCredentials) async throws -> String {
        let session = try await session(account: account, credentials: credentials)
        return try await runFacebookNative { try session.openDirectConversation(participantID: participantID) }
    }

    public func messages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] {
        let session = try await session(account: account, credentials: credentials)
        let json: String
        do {
            json = try await runFacebookNative { try session.messages(remoteID: conversation.remoteID) }
        } catch where error.localizedDescription.contains("MESSENGER_KEYS_REQUIRED") {
            let last = lastSavedKeyAttempt[account.id] ?? .distantPast
            guard Date().timeIntervalSince(last) > 120 else { throw WebMessageRecoveryRequired() }
            lastSavedKeyAttempt[account.id] = Date()
            guard await FacebookSavedKeyRecovery.attempt(account: account, conversation: conversation) else {
                throw WebMessageRecoveryRequired()
            }
            let recovered = try await self.session(account: account, credentials: KeychainStore.shared.load(for: account.id))
            json = try await runFacebookNative { try recovered.messages(remoteID: conversation.remoteID) }
        }
        let mapped = try FacebookNativeMapper.messages(json: json, account: account, conversation: conversation)
        let received = (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [Any])?.count ?? 0
        FacebookDiagnosticJournal.shared.recordMapping(accountID: account.id, remoteID: conversation.remoteID,
                                                       received: received, mapped: mapped.count)
        return mapped
    }

    public func send(account: Account, conversation: Conversation, body: String, replyTo: Message?, credentials: AccountCredentials) async throws -> Message {
        let session = try await session(account: account, credentials: credentials)
        let remoteID = try await runFacebookNative {
            try session.send(remoteID: conversation.remoteID, body: body, replyID: replyTo?.remoteID ?? "")
        }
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
        let data = try await runFacebookNative { try session.download(payload: payload) }
        try data.write(to: target, options: .atomic)
        return target.path
    }

    public func restoreFromWeb(account: Account, conversation: Conversation?, userID: String, deviceJSON: String) async throws -> Int {
        let credentials = KeychainStore.shared.load(for: account.id)
        guard credentials.cookies["c_user"] == userID else { throw ProviderError.authenticationFailed("Messenger recovery account mismatch.") }
        let session = try await session(account: account, credentials: credentials)
        return try await runFacebookNative {
            try session.restoreWeb(userID: userID, deviceJSON: deviceJSON, verificationThread: conversation?.remoteID ?? "")
        }
    }

    public func disconnect(accountID: UUID) async {
        liveConfigurations.removeValue(forKey: accountID)
        if let pending = pendingSessions[accountID] { _ = try? await pending.value }
        guard let session = sessions.removeValue(forKey: accountID) else { return }
        _ = try? await runFacebookNative { session.stop() }
    }
}

public enum FacebookNativeMapper {
    private struct ConversationPayload: Decodable {
        let remoteID: String
        let title: String
        let isGroup: Bool
        let participantCount: Int?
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
                         lastMessagePreview: item.lastMessagePreview, avatarURL: item.avatarURL.isEmpty ? nil : item.avatarURL, participantCount: item.participantCount)
        }
    }

    public static func messages(json: String, account: Account, conversation: Conversation) throws -> [Message] {
        let payloads = try JSONDecoder().decode([NativeMessagePayload].self, from: Data(json.utf8))
        return NativeProtocolMapper.toMessages(payloads.filter { $0.conversationRemoteID == conversation.remoteID },
                                             accountID: account.id, conversationID: conversation.id, providerID: .facebook)
    }
}
