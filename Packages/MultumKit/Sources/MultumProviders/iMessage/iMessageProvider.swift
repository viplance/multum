import Foundation
import MultumCore
import OSLog
#if os(macOS)
import AppKit
import SQLite3
#endif

public extension ProviderID {
    static let imessage = ProviderID("imessage")
}

private let imessageLogger = Logger(subsystem: "enotix.MultumChat", category: "iMessageProvider")

/// Local macOS iMessage/SMS provider backed by `~/Library/Messages/chat.db` (read-only,
/// requires Full Disk Access), AppleScript via `Messages.app` for sending, and native
/// `facetime://` / `facetime-audio://` handoff for audio & video calls.
public final class iMessageProvider: MessengerProvider, @unchecked Sendable {
    public let descriptor = ProviderDescriptor(
        id: .imessage,
        displayName: "iMessage & FaceTime",
        shortName: "IM",
        brandColorHex: "#34C759",
        sfSymbolName: "message.fill",
        assetIconName: nil,
        authStrategy: .token,
        authFields: [],
        capabilities: [.directMessages, .groupChats, .audioCalls, .videoCalls],
        unofficialProtocolNote: "Reads local ~/Library/Messages/chat.db (requires Full Disk Access). Sends via Messages.app AppleScript and launches FaceTime for calls.",
        webLoginURL: nil,
        accountLabelPlaceholder: "Apple ID / Mac",
        identifierFieldLabel: "Local Messages DB",
        identifierRequired: false
    )

    public init() {}

    public func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        #if os(macOS)
        let dbURL = Self.chatDatabaseURL
        guard FileManager.default.isReadableFile(atPath: dbURL.path) else {
            throw ProviderError.authenticationFailed(
                "Full Disk Access required to read ~/Library/Messages/chat.db. Enable MultumChat in System Settings → Privacy & Security → Full Disk Access."
            )
        }
        return AuthResult(
            isAuthenticated: true,
            accountIdentifier: account.accountIdentifier.isEmpty ? "local-imessage" : account.accountIdentifier,
            updatedSecrets: credentials.secrets,
            updatedCookies: credentials.cookies
        )
        #else
        throw ProviderError.authenticationFailed("iMessage integration is only available on macOS.")
        #endif
    }

    public func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        #if os(macOS)
        guard let db = Self.openChatDB() else {
            imessageLogger.warning("Cannot open ~/Library/Messages/chat.db (check Full Disk Access)")
            return []
        }
        defer { sqlite3_close(db) }

        let sql = """
        SELECT
            c.ROWID,
            c.chat_identifier,
            COALESCE(NULLIF(c.display_name, ''), c.chat_identifier) AS title,
            c.style,
            (
                SELECT COALESCE(m.text, '')
                FROM message m
                JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
                WHERE cmj.chat_id = c.ROWID
                ORDER BY m.date DESC
                LIMIT 1
            ) AS last_text,
            (
                SELECT MAX(m.date)
                FROM message m
                JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
                WHERE cmj.chat_id = c.ROWID
            ) AS last_date,
            (
                SELECT COUNT(*)
                FROM message m
                JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
                WHERE cmj.chat_id = c.ROWID
                  AND m.is_from_me = 0
                  AND m.is_read = 0
                  AND m.item_type = 0
                  AND (COALESCE(m.text, '') != '' OR m.cache_has_attachments = 1)
            ) AS unread_count
        FROM chat c
        WHERE c.chat_identifier IS NOT NULL AND c.chat_identifier != ''
        ORDER BY last_date DESC
        LIMIT 100
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            return []
        }
        defer { sqlite3_finalize(stmt) }

        var conversations: [Conversation] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let identifier = Self.columnText(stmt, 1)
            guard !identifier.isEmpty else { continue }
            let title = Self.columnText(stmt, 2)
            let style = sqlite3_column_int(stmt, 3)
            let lastText = Self.columnText(stmt, 4)
            let rawDate = sqlite3_column_int64(stmt, 5)
            let unreadCount = Int(sqlite3_column_int64(stmt, 6))
            let lastDate = Self.dateFromAppleTimestamp(rawDate)
            let isGroup = style == 43 // 43 = group chat in chat.db

            conversations.append(
                Conversation(
                    accountID: account.id,
                    providerID: .imessage,
                    remoteID: identifier,
                    title: title.isEmpty ? identifier : title,
                    senderAddress: isGroup ? nil : identifier,
                    isGroup: isGroup,
                    unreadCount: max(0, unreadCount),
                    lastMessageAt: lastDate,
                    lastMessagePreview: lastText
                )
            )
        }
        return conversations
        #else
        return []
        #endif
    }

    public func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] {
        #if os(macOS)
        guard let db = Self.openChatDB() else { return [] }
        defer { sqlite3_close(db) }

        let sql = """
        SELECT
            m.ROWID,
            m.guid,
            COALESCE(m.text, ''),
            m.is_from_me,
            m.date,
            COALESCE(h.id, '')
        FROM message m
        JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
        JOIN chat c ON c.ROWID = cmj.chat_id
        LEFT JOIN handle h ON h.ROWID = m.handle_id
        WHERE c.chat_identifier = ?
        ORDER BY m.date DESC
        LIMIT 80
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            return []
        }
        defer { sqlite3_finalize(stmt) }

        let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, conversation.remoteID, -1, SQLITE_TRANSIENT)

        var messages: [Message] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let guid = Self.columnText(stmt, 1)
            let body = Self.columnText(stmt, 2)
            let isFromMe = sqlite3_column_int(stmt, 3) != 0
            let rawDate = sqlite3_column_int64(stmt, 4)
            let handleID = Self.columnText(stmt, 5)
            guard !body.isEmpty else { continue }

            messages.append(
                Message(
                    conversationID: conversation.id,
                    accountID: account.id,
                    providerID: .imessage,
                    remoteID: guid.isEmpty ? String(sqlite3_column_int64(stmt, 0)) : guid,
                    senderID: isFromMe ? "me" : (handleID.isEmpty ? conversation.remoteID : handleID),
                    senderName: isFromMe ? "Me" : (handleID.isEmpty ? conversation.title : handleID),
                    senderAddress: isFromMe ? nil : handleID,
                    body: body,
                    timestamp: Self.dateFromAppleTimestamp(rawDate),
                    isOutgoing: isFromMe,
                    deliveryStatus: isFromMe ? .sent : .delivered
                )
            )
        }
        return messages.reversed()
        #else
        return []
        #endif
    }

    public func sendMessage(
        account: Account,
        conversation: Conversation,
        body: String,
        replyTo: Message?,
        subject: String?,
        credentials: AccountCredentials
    ) async throws -> Message {
        #if os(macOS)
        let escapedText = Self.escapeAppleScript(body)
        let escapedTarget = Self.escapeAppleScript(conversation.remoteID)
        let script = """
        tell application "Messages"
            set targetService to 1st account whose service type = iMessage
            set targetBuddy to participant "\(escapedTarget)" of targetService
            send "\(escapedText)" to targetBuddy
        end tell
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "iMessageProvider",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "Failed to send message via Messages.app (osascript exit \(process.terminationStatus))."]
            )
        }
        return Message(
            conversationID: conversation.id,
            accountID: account.id,
            providerID: .imessage,
            remoteID: "imsg-local-\(UUID().uuidString)",
            senderID: "me",
            senderName: "Me",
            body: body,
            timestamp: Date(),
            isOutgoing: true,
            deliveryStatus: .sent
        )
        #else
        throw NSError(domain: "iMessageProvider", code: -1, userInfo: [NSLocalizedDescriptionKey: "iMessage sending is only available on macOS."])
        #endif
    }

    public func initiateCall(
        account: Account,
        conversation: Conversation,
        mediaKind: CallMediaKind,
        credentials: AccountCredentials
    ) async throws -> CallSession {
        #if os(macOS)
        let handle = conversation.senderAddress ?? conversation.remoteID
        let scheme = mediaKind == .video ? "facetime" : "facetime-audio"
        let encoded = handle.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) ?? handle
        if let url = URL(string: "\(scheme)://\(encoded)") {
            _ = await MainActor.run {
                NSWorkspace.shared.open(url)
            }
        }
        return CallSession(
            accountID: account.id,
            providerID: .imessage,
            conversationID: conversation.id,
            peerName: conversation.title,
            mediaKind: mediaKind,
            state: .ended
        )
        #else
        throw NSError(domain: "iMessageProvider", code: -1, userInfo: [NSLocalizedDescriptionKey: "FaceTime handoff is only available on macOS."])
        #endif
    }

    public func disconnect(account: Account) async {}

    // MARK: - Helpers

    #if os(macOS)
    private static var chatDatabaseURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library")
            .appendingPathComponent("Messages")
            .appendingPathComponent("chat.db")
    }

    private static func openChatDB() -> OpaquePointer? {
        var db: OpaquePointer?
        let path = chatDatabaseURL.path
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            return nil
        }
        return db
    }

    private static func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String {
        guard let cStr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cStr)
    }

    /// Apple's `chat.db` stores timestamps as nanoseconds (macOS 10.13+) or seconds since 2001-01-01.
    private static func dateFromAppleTimestamp(_ raw: Int64) -> Date {
        guard raw > 0 else { return Date.distantPast }
        let seconds = raw > 1_000_000_000_000 ? Double(raw) / 1_000_000_000.0 : Double(raw)
        return Date(timeIntervalSinceReferenceDate: seconds)
    }

    private static func escapeAppleScript(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
    #endif
}
