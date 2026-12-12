import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum SQLiteStoreError: LocalizedError, Sendable {
    case openFailed(String)
    case prepareFailed(String)
    case stepFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let m): "SQLite open failed: \(m)"
        case .prepareFailed(let m): "SQLite prepare failed: \(m)"
        case .stepFailed(let m): "SQLite step failed: \(m)"
        }
    }
}

private final class SQLiteHandleBox: @unchecked Sendable {
    var pointer: OpaquePointer?

    init(_ pointer: OpaquePointer?) {
        self.pointer = pointer
    }

    deinit {
        if let pointer {
            sqlite3_close(pointer)
        }
    }
}

/// Low-overhead local SQLite store using WAL mode and FTS5 full-text search.
public actor SQLiteStore {
    private let handleBox: SQLiteHandleBox
    private var db: OpaquePointer? { handleBox.pointer }
    public let path: String

    public init(path: String = ":memory:") throws {
        self.path = path
        if path != ":memory:" {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(path, &handle, flags, nil) != SQLITE_OK {
            let err = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown error"
            sqlite3_close(handle)
            throw SQLiteStoreError.openFailed(err)
        }
        self.handleBox = SQLiteHandleBox(handle)
        try Self.configurePragmas(db: handle)
        try Self.createSchema(db: handle)
    }

    private static func configurePragmas(db: OpaquePointer?) throws {
        try executeRaw(db: db, sql: "PRAGMA journal_mode = WAL;")
        try executeRaw(db: db, sql: "PRAGMA synchronous = NORMAL;")
        try executeRaw(db: db, sql: "PRAGMA foreign_keys = ON;")
        try executeRaw(db: db, sql: "PRAGMA temp_store = MEMORY;")
    }

    private static func createSchema(db: OpaquePointer?) throws {
        try executeRaw(db: db, sql: """
        CREATE TABLE IF NOT EXISTS accounts (
            id TEXT PRIMARY KEY,
            provider_id TEXT NOT NULL,
            display_name TEXT NOT NULL,
            account_identifier TEXT NOT NULL,
            notifications_enabled INTEGER NOT NULL DEFAULT 1,
            status TEXT NOT NULL,
            is_demo INTEGER NOT NULL DEFAULT 0,
            config_json TEXT NOT NULL,
            created_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS conversations (
            id TEXT PRIMARY KEY,
            account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
            provider_id TEXT NOT NULL,
            remote_id TEXT NOT NULL,
            title TEXT NOT NULL,
            subtitle TEXT,
            sender_address TEXT,
            is_group INTEGER NOT NULL DEFAULT 0,
            participants_json TEXT NOT NULL,
            unread_count INTEGER NOT NULL DEFAULT 0,
            last_message_at REAL NOT NULL,
            last_message_preview TEXT NOT NULL,
            is_pinned INTEGER NOT NULL DEFAULT 0,
            UNIQUE(account_id, remote_id)
        );

        CREATE INDEX IF NOT EXISTS idx_conversations_last_msg
            ON conversations(is_pinned DESC, last_message_at DESC);

        CREATE TABLE IF NOT EXISTS messages (
            id TEXT PRIMARY KEY,
            conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
            account_id TEXT NOT NULL,
            provider_id TEXT NOT NULL,
            remote_id TEXT NOT NULL,
            sender_id TEXT NOT NULL,
            sender_name TEXT NOT NULL,
            sender_address TEXT,
            body TEXT NOT NULL,
            subject TEXT,
            timestamp REAL NOT NULL,
            is_outgoing INTEGER NOT NULL DEFAULT 0,
            reply_to_message_id TEXT,
            email_message_id TEXT,
            in_reply_to_header TEXT,
            references_json TEXT NOT NULL,
            thread_id TEXT,
            attachments_json TEXT NOT NULL,
            UNIQUE(account_id, remote_id)
        );

        CREATE INDEX IF NOT EXISTS idx_messages_conv_time
            ON messages(conversation_id, timestamp ASC);

        CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
            message_id UNINDEXED,
            conversation_id UNINDEXED,
            sender_name,
            subject,
            body
        );
        """)
    }

    private static func executeRaw(db: OpaquePointer?, sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "Unknown SQLite error"
            sqlite3_free(errMsg)
            throw SQLiteStoreError.stepFailed(msg)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
            let err = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown prepare error"
            throw SQLiteStoreError.prepareFailed(err)
        }
        return stmt
    }

    private func lastErrorMessage() -> String {
        db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown error"
    }

    // MARK: - Accounts

    public func upsertAccount(_ account: Account) throws {
        let sql = """
        INSERT INTO accounts (id, provider_id, display_name, account_identifier, notifications_enabled, status, is_demo, config_json, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            provider_id = excluded.provider_id,
            display_name = excluded.display_name,
            account_identifier = excluded.account_identifier,
            notifications_enabled = excluded.notifications_enabled,
            status = excluded.status,
            is_demo = excluded.is_demo,
            config_json = excluded.config_json;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }

        let configData = try JSONEncoder().encode(account.config)
        let configJSON = String(data: configData, encoding: .utf8) ?? "{}"

        sqlite3_bind_text(stmt, 1, account.id.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, account.providerID.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, account.displayName, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, account.accountIdentifier, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 5, account.notificationsEnabled ? 1 : 0)
        sqlite3_bind_text(stmt, 6, account.status.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 7, account.isDemo ? 1 : 0)
        sqlite3_bind_text(stmt, 8, configJSON, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 9, account.createdAt.timeIntervalSince1970)

        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    public func fetchAccounts() throws -> [Account] {
        let sql = "SELECT id, provider_id, display_name, account_identifier, notifications_enabled, status, is_demo, config_json, created_at FROM accounts ORDER BY created_at ASC;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }

        var results: [Account] = []
        let decoder = JSONDecoder()
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard
                let idStr = colText(stmt, 0), let id = UUID(uuidString: idStr),
                let providerStr = colText(stmt, 1),
                let displayName = colText(stmt, 2),
                let identifier = colText(stmt, 3),
                let statusStr = colText(stmt, 5)
            else { continue }

            let notif = sqlite3_column_int(stmt, 4) != 0
            let isDemo = sqlite3_column_int(stmt, 6) != 0
            let configJSON = colText(stmt, 7) ?? "{}"
            let config = (try? decoder.decode([String: String].self, from: Data(configJSON.utf8))) ?? [:]
            let created = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8))

            results.append(Account(
                id: id,
                providerID: ProviderID(rawValue: providerStr),
                displayName: displayName,
                accountIdentifier: identifier,
                notificationsEnabled: notif,
                status: AccountStatus(rawValue: statusStr) ?? .connected,
                isDemo: isDemo,
                config: config,
                createdAt: created
            ))
        }
        return results
    }

    public func setNotificationsEnabled(accountID: UUID, enabled: Bool) throws {
        let sql = "UPDATE accounts SET notifications_enabled = ? WHERE id = ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, enabled ? 1 : 0)
        sqlite3_bind_text(stmt, 2, accountID.uuidString, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    public func deleteAccount(id: UUID) throws {
        let sql = "DELETE FROM accounts WHERE id = ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id.uuidString, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    public func clearDemoData() throws {
        let sql = "DELETE FROM accounts WHERE is_demo = 1;"
        try Self.executeRaw(db: db, sql: sql)
    }

    // MARK: - Conversations

    public func upsertConversation(_ conv: Conversation) throws {
        let sql = """
        INSERT INTO conversations (id, account_id, provider_id, remote_id, title, subtitle, sender_address, is_group, participants_json, unread_count, last_message_at, last_message_preview, is_pinned)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(account_id, remote_id) DO UPDATE SET
            title = excluded.title,
            subtitle = excluded.subtitle,
            sender_address = excluded.sender_address,
            is_group = excluded.is_group,
            participants_json = excluded.participants_json,
            unread_count = excluded.unread_count,
            last_message_at = excluded.last_message_at,
            last_message_preview = excluded.last_message_preview,
            is_pinned = excluded.is_pinned;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }

        let participantsData = try JSONEncoder().encode(conv.participantNames)
        let participantsJSON = String(data: participantsData, encoding: .utf8) ?? "[]"

        sqlite3_bind_text(stmt, 1, conv.id.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, conv.accountID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, conv.providerID.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, conv.remoteID, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, conv.title, -1, SQLITE_TRANSIENT)
        bindOptionalText(stmt, 6, conv.subtitle)
        bindOptionalText(stmt, 7, conv.senderAddress)
        sqlite3_bind_int(stmt, 8, conv.isGroup ? 1 : 0)
        sqlite3_bind_text(stmt, 9, participantsJSON, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 10, Int32(conv.unreadCount))
        sqlite3_bind_double(stmt, 11, conv.lastMessageAt.timeIntervalSince1970)
        sqlite3_bind_text(stmt, 12, conv.lastMessagePreview, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 13, conv.isPinned ? 1 : 0)

        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    public func fetchConversations(accountID: UUID? = nil, providerID: ProviderID? = nil) throws -> [Conversation] {
        var clauses: [String] = []
        if accountID != nil { clauses.append("account_id = ?") }
        if providerID != nil { clauses.append("provider_id = ?") }
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        let sql = """
        SELECT id, account_id, provider_id, remote_id, title, subtitle, sender_address, is_group, participants_json, unread_count, last_message_at, last_message_preview, is_pinned
        FROM conversations \(whereSQL)
        ORDER BY is_pinned DESC, last_message_at DESC;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }

        var bindIdx: Int32 = 1
        if let accountID {
            sqlite3_bind_text(stmt, bindIdx, accountID.uuidString, -1, SQLITE_TRANSIENT)
            bindIdx += 1
        }
        if let providerID {
            sqlite3_bind_text(stmt, bindIdx, providerID.rawValue, -1, SQLITE_TRANSIENT)
        }

        var results: [Conversation] = []
        let decoder = JSONDecoder()
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard
                let idStr = colText(stmt, 0), let id = UUID(uuidString: idStr),
                let accStr = colText(stmt, 1), let accID = UUID(uuidString: accStr),
                let provStr = colText(stmt, 2),
                let remoteID = colText(stmt, 3),
                let title = colText(stmt, 4)
            else { continue }

            let participantsJSON = colText(stmt, 8) ?? "[]"
            let participants = (try? decoder.decode([String].self, from: Data(participantsJSON.utf8))) ?? []

            results.append(Conversation(
                id: id,
                accountID: accID,
                providerID: ProviderID(rawValue: provStr),
                remoteID: remoteID,
                title: title,
                subtitle: colText(stmt, 5),
                senderAddress: colText(stmt, 6),
                isGroup: sqlite3_column_int(stmt, 7) != 0,
                participantNames: participants,
                unreadCount: Int(sqlite3_column_int(stmt, 9)),
                lastMessageAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 10)),
                lastMessagePreview: colText(stmt, 11) ?? "",
                isPinned: sqlite3_column_int(stmt, 12) != 0
            ))
        }
        return results
    }

    public func markConversationRead(conversationID: UUID) throws {
        let sql = "UPDATE conversations SET unread_count = 0 WHERE id = ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, conversationID.uuidString, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    // MARK: - Messages & FTS5

    public func upsertMessages(_ messages: [Message]) throws {
        guard !messages.isEmpty else { return }
        let msgSQL = """
        INSERT INTO messages (
            id, conversation_id, account_id, provider_id, remote_id,
            sender_id, sender_name, sender_address, body, subject,
            timestamp, is_outgoing, reply_to_message_id, email_message_id,
            in_reply_to_header, references_json, thread_id, attachments_json
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(account_id, remote_id) DO UPDATE SET
            body = excluded.body,
            subject = excluded.subject,
            timestamp = excluded.timestamp,
            thread_id = excluded.thread_id,
            attachments_json = excluded.attachments_json;
        """
        let ftsDeleteSQL = "DELETE FROM messages_fts WHERE message_id = ?;"
        let ftsInsertSQL = "INSERT INTO messages_fts (message_id, conversation_id, sender_name, subject, body) VALUES (?, ?, ?, ?, ?);"

        let encoder = JSONEncoder()
        try Self.executeRaw(db: db, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let msgStmt = try prepare(msgSQL)
            defer { sqlite3_finalize(msgStmt) }
            let ftsDelStmt = try prepare(ftsDeleteSQL)
            defer { sqlite3_finalize(ftsDelStmt) }
            let ftsInsStmt = try prepare(ftsInsertSQL)
            defer { sqlite3_finalize(ftsInsStmt) }

            for m in messages {
                sqlite3_reset(msgStmt)
                sqlite3_clear_bindings(msgStmt)

                let refsJSON = String(data: (try? encoder.encode(m.referencesHeader)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
                let attJSON = String(data: (try? encoder.encode(m.attachments)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"

                sqlite3_bind_text(msgStmt, 1, m.id.uuidString, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(msgStmt, 2, m.conversationID.uuidString, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(msgStmt, 3, m.accountID.uuidString, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(msgStmt, 4, m.providerID.rawValue, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(msgStmt, 5, m.remoteID, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(msgStmt, 6, m.senderID, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(msgStmt, 7, m.senderName, -1, SQLITE_TRANSIENT)
                bindOptionalText(msgStmt, 8, m.senderAddress)
                sqlite3_bind_text(msgStmt, 9, m.body, -1, SQLITE_TRANSIENT)
                bindOptionalText(msgStmt, 10, m.subject)
                sqlite3_bind_double(msgStmt, 11, m.timestamp.timeIntervalSince1970)
                sqlite3_bind_int(msgStmt, 12, m.isOutgoing ? 1 : 0)
                bindOptionalText(msgStmt, 13, m.replyToMessageID)
                bindOptionalText(msgStmt, 14, m.emailMessageID)
                bindOptionalText(msgStmt, 15, m.inReplyToHeader)
                sqlite3_bind_text(msgStmt, 16, refsJSON, -1, SQLITE_TRANSIENT)
                bindOptionalText(msgStmt, 17, m.threadID)
                sqlite3_bind_text(msgStmt, 18, attJSON, -1, SQLITE_TRANSIENT)

                if sqlite3_step(msgStmt) != SQLITE_DONE {
                    throw SQLiteStoreError.stepFailed(lastErrorMessage())
                }

                sqlite3_reset(ftsDelStmt)
                sqlite3_clear_bindings(ftsDelStmt)
                sqlite3_bind_text(ftsDelStmt, 1, m.id.uuidString, -1, SQLITE_TRANSIENT)
                _ = sqlite3_step(ftsDelStmt)

                sqlite3_reset(ftsInsStmt)
                sqlite3_clear_bindings(ftsInsStmt)
                sqlite3_bind_text(ftsInsStmt, 1, m.id.uuidString, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(ftsInsStmt, 2, m.conversationID.uuidString, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(ftsInsStmt, 3, m.senderName, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(ftsInsStmt, 4, m.subject ?? "", -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(ftsInsStmt, 5, m.body, -1, SQLITE_TRANSIENT)
                _ = sqlite3_step(ftsInsStmt)
            }
            try Self.executeRaw(db: db, sql: "COMMIT;")
        } catch {
            try? Self.executeRaw(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    public func fetchMessages(conversationID: UUID, limit: Int = 250) throws -> [Message] {
        let sql = """
        SELECT id, conversation_id, account_id, provider_id, remote_id,
               sender_id, sender_name, sender_address, body, subject,
               timestamp, is_outgoing, reply_to_message_id, email_message_id,
               in_reply_to_header, references_json, thread_id, attachments_json
        FROM messages
        WHERE conversation_id = ?
        ORDER BY timestamp ASC
        LIMIT ?;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, conversationID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, Int32(limit))

        return decodeMessageRows(stmt)
    }

    /// Full-text search across messages via FTS5, returning matching conversation IDs.
    public func searchConversationIDs(query: String) throws -> Set<UUID> {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let tokens = trimmed
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map { "\($0)*" }
        guard !tokens.isEmpty else { return [] }
        let ftsQuery = tokens.joined(separator: " ")

        let sql = "SELECT DISTINCT conversation_id FROM messages_fts WHERE messages_fts MATCH ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, ftsQuery, -1, SQLITE_TRANSIENT)

        var ids: Set<UUID> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let s = colText(stmt, 0), let uuid = UUID(uuidString: s) {
                ids.insert(uuid)
            }
        }
        return ids
    }

    public func statsSummary() throws -> (accounts: Int, conversations: Int, messages: Int) {
        let a = try countRows("accounts")
        let c = try countRows("conversations")
        let m = try countRows("messages")
        return (a, c, m)
    }

    private func countRows(_ table: String) throws -> Int {
        let stmt = try prepare("SELECT COUNT(*) FROM \(table);")
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    }

    private func decodeMessageRows(_ stmt: OpaquePointer?) -> [Message] {
        var results: [Message] = []
        let decoder = JSONDecoder()
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard
                let idStr = colText(stmt, 0), let id = UUID(uuidString: idStr),
                let convStr = colText(stmt, 1), let convID = UUID(uuidString: convStr),
                let accStr = colText(stmt, 2), let accID = UUID(uuidString: accStr),
                let provStr = colText(stmt, 3),
                let remoteID = colText(stmt, 4),
                let senderID = colText(stmt, 5),
                let senderName = colText(stmt, 6),
                let body = colText(stmt, 8)
            else { continue }

            let refsJSON = colText(stmt, 15) ?? "[]"
            let refs = (try? decoder.decode([String].self, from: Data(refsJSON.utf8))) ?? []
            let attJSON = colText(stmt, 17) ?? "[]"
            let attachments = (try? decoder.decode([MessageAttachment].self, from: Data(attJSON.utf8))) ?? []

            results.append(Message(
                id: id,
                conversationID: convID,
                accountID: accID,
                providerID: ProviderID(rawValue: provStr),
                remoteID: remoteID,
                senderID: senderID,
                senderName: senderName,
                senderAddress: colText(stmt, 7),
                body: body,
                subject: colText(stmt, 9),
                timestamp: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 10)),
                isOutgoing: sqlite3_column_int(stmt, 11) != 0,
                replyToMessageID: colText(stmt, 12),
                emailMessageID: colText(stmt, 13),
                inReplyToHeader: colText(stmt, 14),
                referencesHeader: refs,
                threadID: colText(stmt, 16),
                attachments: attachments
            ))
        }
        return results
    }

    private func colText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let cStr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: cStr)
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }
}
