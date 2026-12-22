import Foundation
import OSLog
import CryptoKit
import UniformTypeIdentifiers
import MultumCore
import MultumProtocols

private final class LinkedInNativeSession: @unchecked Sendable {
    let client: LinkedinbridgeSession
    var signature: String

    init(account: Account, credentials: AccountCredentials) throws {
        var cookies = credentials.cookies.filter { !$0.key.hasPrefix("_") || $0.key == "_linkedin_user_agent" }
        if cookies["li_at"]?.isEmpty != false { cookies["li_at"] = credentials.secrets["li_at"] }
        signature = Self.signature(credentials)
        let json = String(decoding: try JSONEncoder().encode(cookies), as: UTF8.self)
        var error: NSError?
        guard let client = LinkedinbridgeNewClient(account.id.uuidString, json, &error) else {
            throw error ?? ProviderError.authenticationFailed("Finish LinkedIn sign-in in Settings.")
        }
        self.client = client
    }
    static func signature(_ credentials: AccountCredentials) -> String {
        let value = (credentials.cookies["_linkedin_user_agent"] ?? "") + "\u{0}" + (credentials.cookies["li_at"] ?? credentials.secrets["li_at"] ?? "") + "\u{0}" + (credentials.cookies["JSESSIONID"] ?? "")
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    func readReceipts(_ remoteID: String) throws -> String {
        var error: NSError?
        let json = client.readReceiptsJSON(remoteID, error: &error)
        if let error { throw error }
        return json
    }
    func stop() { client.stop() }

    func conversations() throws -> String {
        var error: NSError?
        let json = client.syncConversationsJSON(&error)
        if let error { throw error }
        return json
    }
    func latestMessages(_ remoteID: String) throws -> String {
        var error: NSError?
        let json = client.syncLatestMessagesJSON(remoteID, error: &error)
        if let error { throw error }
        return json
    }
    func olderMessages(_ remoteID: String, beforeTimestamp: Double) throws -> String {
        var error: NSError?
        let json = client.syncOlderMessagesJSON(remoteID, beforeTimestamp: beforeTimestamp, error: &error)
        if let error { throw error }
        return json
    }
    func messages(_ remoteID: String) throws -> String {
        var error: NSError?
        let json = client.syncMessagesJSON(remoteID, error: &error)
        if let error { throw error }
        return json
    }
    func delete(_ messageID: String) throws {
        try client.deleteMessage(messageID)
    }
    func edit(_ messageID: String, body: String) throws {
        try client.editText(messageID, body: body)
    }
    func send(_ remoteID: String, body: String, replyID: String) throws -> String {
        var error: NSError?
        let id = client.sendText(remoteID, body: body, replyID: replyID, error: &error)
        if let error { throw error }
        return id
    }
    func sendAttachment(_ remoteID: String, path: String, mime: String, body: String, replyID: String) throws -> String {
        var error: NSError?
        let id = client.sendAttachment(remoteID, path: path, mime: mime, body: body, replyID: replyID, error: &error)
        if let error { throw error }
        return id
    }
    func cookies() throws -> [String: String] {
        var error: NSError?
        let json = client.cookiesJSON(&error)
        if let error { throw error }
        return try JSONDecoder().decode([String: String].self, from: Data(json.utf8))
    }
}

public actor LinkedInNativeService {
    public static let shared = LinkedInNativeService()
    private var sessions: [UUID: LinkedInNativeSession] = [:]
    private struct MessageLoadKey: Hashable {
        let accountID: UUID
        let conversationID: UUID
        let sessionSignature: String
    }
    private var latestMessageLoads: [MessageLoadKey: Task<[Message], Error>] = [:]


    private func perform<T: Sendable>(account: Account, credentials: AccountCredentials,
                                     _ operation: @escaping @Sendable (LinkedInNativeSession) throws -> T) async throws -> T {
        let savedCredentials = KeychainStore.shared.load(for: account.id)
        let credentials = savedCredentials == .empty ? credentials : savedCredentials
        let session: LinkedInNativeSession
        if let cached = sessions[account.id], cached.signature == LinkedInNativeSession.signature(credentials) { session = cached }
        else {
            if let previous = sessions.removeValue(forKey: account.id) { Task.detached { previous.stop() } }
            session = try LinkedInNativeSession(account: account, credentials: credentials)
            sessions[account.id] = session
        }
        let result = try await Task.detached(priority: .userInitiated) { try operation(session) }.value
        let expectedSignature = session.signature
        if let cookies = try? await Task.detached(operation: { try session.cookies() }).value,
           sessions[account.id] === session, session.signature == expectedSignature {
            do {
                let saved = try KeychainStore.shared.update(for: account.id) { current in
                    guard LinkedInNativeSession.signature(current) == expectedSignature else { throw CancellationError() }
                    current.cookies.merge(cookies) { _, new in new }
                }
                session.signature = LinkedInNativeSession.signature(saved)
            } catch is CancellationError {
                // A new sign-in replaced this session while the API request was running.
            } catch {
                Logger(subsystem: "enotix.MultumChat", category: "LinkedInSession").error("Could not persist updated LinkedIn cookies")
            }
        }
        return result
    }
    public func validateSignIn(account: Account, cookies: [String: String]) async throws -> [String: String] {
        try await Task.detached(priority: .userInitiated) {
            let session = try LinkedInNativeSession(account: account, credentials: AccountCredentials(cookies: cookies))
            try session.client.validate()
            return cookies.merging(try session.cookies()) { _, fresh in fresh }
        }.value
    }

    public func conversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        let json = try await perform(account: account, credentials: credentials) { try $0.conversations() }
        return try LinkedInNativeMapper.conversations(json: json, accountID: account.id)
    }
    public func openDirectConversation(account: Account, participantID: String, credentials: AccountCredentials) async throws -> String {
        try await perform(account: account, credentials: credentials) { session in
            var error: NSError?
            let id = session.client.openDirectConversation(participantID, error: &error)
            if let error { throw error }
            return id
        }
    }

    public func messages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] {
        let key = MessageLoadKey(accountID: account.id, conversationID: conversation.id,
                                 sessionSignature: LinkedInNativeSession.signature(credentials))
        if let pending = latestMessageLoads[key] {
            return try await pending.value
        }
        // Selecting a chat and periodic sync can request the same history at once.
        // Share the pending request (including its rate-limit retries) per session.
        let pending = Task {
            let json = try await self.perform(account: account, credentials: credentials) { session in
                try session.latestMessages(conversation.remoteID)
            }
            return try LinkedInNativeMapper.messages(json: json, account: account, conversation: conversation)
        }
        latestMessageLoads[key] = pending
        defer { latestMessageLoads[key] = nil }
        return try await pending.value
    }
    public func refreshReadReceipts(account: Account, conversation: Conversation, messages: [Message], credentials: AccountCredentials) async throws -> [Message] {
        let json = try await perform(account: account, credentials: credentials) { session in
            try session.readReceipts(conversation.remoteID)
        }
        return try LinkedInNativeMapper.applyingReadReceipts(json: json, to: messages)
    }

    public func olderMessages(account: Account, conversation: Conversation, before oldestMessage: Message?, credentials: AccountCredentials) async throws -> [Message] {
        let beforeTimestamp = oldestMessage?.timestamp.timeIntervalSince1970 ?? 0
        let json = try await perform(account: account, credentials: credentials) { session in
            try session.olderMessages(conversation.remoteID, beforeTimestamp: beforeTimestamp)
        }
        return try LinkedInNativeMapper.messages(json: json, account: account, conversation: conversation)
    }
    public func delete(account: Account, message: Message, credentials: AccountCredentials) async throws {
        try await perform(account: account, credentials: credentials) { session in
            try session.delete(message.remoteID)
        }
    }
    public func edit(account: Account, message: Message, body: String, credentials: AccountCredentials) async throws {
        try await perform(account: account, credentials: credentials) { session in
            try session.edit(message.remoteID, body: body)
        }
    }
    public func send(account: Account, conversation: Conversation, body: String, replyTo: Message?, credentials: AccountCredentials) async throws -> Message {
        let id = try await perform(account: account, credentials: credentials) { session in
            if replyTo != nil { _ = try? session.latestMessages(conversation.remoteID) }
            return try session.send(conversation.remoteID, body: body, replyID: replyTo?.remoteID ?? "")
        }
        return Message(conversationID: conversation.id, accountID: account.id, providerID: .linkedin, remoteID: id,
                       senderID: "self", senderName: "You", body: body, isOutgoing: true, deliveryStatus: .sent,
                       replyToMessageID: replyTo?.remoteID)
    }
    public func sendAttachment(account: Account, conversation: Conversation, fileURL: URL, caption: String,
                               replyTo: Message?, credentials: AccountCredentials) async throws -> Message {
        let mime = UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let id = try await perform(account: account, credentials: credentials) { session in
            if replyTo != nil { _ = try? session.latestMessages(conversation.remoteID) }
            return try session.sendAttachment(conversation.remoteID, path: fileURL.path, mime: mime, body: caption, replyID: replyTo?.remoteID ?? "")
        }
        return Message(conversationID: conversation.id, accountID: account.id, providerID: .linkedin, remoteID: id,
                       senderID: "self", senderName: "You", body: caption, isOutgoing: true, deliveryStatus: .sent,
                       replyToMessageID: replyTo?.remoteID)
    }
    public func react(account: Account, message: Message, emoji: String, credentials: AccountCredentials) async throws {
        try await perform(account: account, credentials: credentials) {
            try $0.client.react(message.remoteID, emoji: emoji, previous: message.reactions.first(where: \.isFromMe)?.emoji ?? "")
        }
    }
    public func markRead(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws {
        try await perform(account: account, credentials: credentials) {
            try $0.client.markRead(conversation.remoteID)
        }
    }
    public func download(account: Account, attachment: MessageAttachment, credentials: AccountCredentials) async throws -> String {
        guard let payload = attachment.remotePayload else { throw ProviderError.protocolError("LinkedIn media reference is missing.") }
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MultumChat/LinkedIn/\(account.id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let key = SHA256.hash(data: Data(payload.utf8)).map { String(format: "%02x", $0) }.joined()
        let ext = UTType(mimeType: attachment.mimeType)?.preferredFilenameExtension ?? "bin"
        let file = directory.appendingPathComponent(key).appendingPathExtension(ext)
        if FileManager.default.fileExists(atPath: file.path) { return file.path }
        let data = try await perform(account: account, credentials: credentials) { try $0.client.downloadMedia(payload) }
        guard !data.isEmpty else { throw ProviderError.networkFailure("LinkedIn returned empty media.") }
        try data.write(to: file, options: .atomic)
        return file.path
    }
    public func prepareForHistoryRefresh(accountID: UUID) async {
        let pending = latestMessageLoads.filter { $0.key.accountID == accountID }.map(\.value)
        for task in pending { _ = try? await task.value }
        if let previous = sessions.removeValue(forKey: accountID) { await Task.detached { previous.stop() }.value }
    }

    public func disconnect(accountID: UUID) async {
        if let previous = sessions.removeValue(forKey: accountID) { await Task.detached { previous.stop() }.value }
    }
}

public enum LinkedInNativeMapper {
    public static func applyingReadReceipts(json: String, to messages: [Message]) throws -> [Message] {
        struct ReadState: Decodable { let readThrough: Int64; let messageIDs: [String] }
        let state = try JSONDecoder().decode(ReadState.self, from: Data(json.utf8))
        let ids = Set(state.messageIDs)
        return messages.map { message in
            guard message.isOutgoing, message.deliveryStatus == .sent || message.deliveryStatus == .delivered else { return message }
            if ids.contains(message.remoteID) || (state.readThrough > 0 && message.timestamp.timeIntervalSince1970 * 1000 <= Double(state.readThrough)) {
                return message.updatingDeliveryStatus(.read)
            }
            return message
        }
    }

    private struct Chat: Decodable {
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
        try JSONDecoder().decode([Chat].self, from: Data(json.utf8)).map {
            Conversation(accountID: accountID, providerID: .linkedin, remoteID: $0.remoteID, title: $0.title,
                         subtitle: "LinkedIn", isGroup: $0.isGroup, unreadCount: $0.unreadCount,
                         lastMessageAt: Date(timeIntervalSince1970: TimeInterval($0.lastMessageTimestamp)),
                         lastMessagePreview: $0.lastMessagePreview, avatarURL: $0.avatarURL.isEmpty ? nil : $0.avatarURL, participantCount: $0.participantCount)
        }
    }
    public static func messages(json: String, account: Account, conversation: Conversation) throws -> [Message] {
        let payloads = try JSONDecoder().decode([NativeMessagePayload].self, from: Data(json.utf8))
        guard payloads.allSatisfy({ $0.conversationRemoteID == conversation.remoteID && !$0.remoteID.isEmpty }) else {
            throw ProviderError.protocolError("LinkedIn returned messages for a different conversation or without identifiers.")
        }
        return NativeProtocolMapper.toMessages(payloads, accountID: account.id, conversationID: conversation.id, providerID: .linkedin)
    }
}
