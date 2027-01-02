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

    private struct PendingReaction {
        let operationID: UUID
        let reaction: MessageReaction
        var confirmed: Bool = false
        var deadline: Date = Date().addingTimeInterval(120)
    }
    private var pendingReactions: [String: PendingReaction] = [:]

    private func reactionKey(_ accountID: UUID, _ remoteID: String) -> String { "\(accountID):\(remoteID)" }

    private func reactionsForSnapshot(_ incoming: [MessageReaction], accountID: UUID, remoteID: String, allowConfirmation: Bool = true) -> [MessageReaction] {
        let key = reactionKey(accountID, remoteID)
        guard let pending = pendingReactions[key] else { return incoming }
        let own = incoming.first(where: \.isFromMe)?.emoji ?? ""
        if pending.confirmed && (pending.deadline < Date() || (allowConfirmation && own == pending.reaction.emoji)) {
            pendingReactions.removeValue(forKey: key)
            return incoming
        }
        return incoming.filter { !$0.isFromMe } + (pending.reaction.emoji.isEmpty ? [] : [pending.reaction])
    }

    public func beginReaction(accountID: UUID, remoteID: String, reaction: MessageReaction, operationID: UUID) throws {
        try applyReaction(accountID: accountID, targetMessageRemoteID: remoteID, reaction: reaction, preservePending: false)
        pendingReactions[reactionKey(accountID, remoteID)] = PendingReaction(operationID: operationID, reaction: reaction)
    }

    public func finishReaction(accountID: UUID, remoteID: String, operationID: UUID, rollback: MessageReaction? = nil) throws {
        let key = reactionKey(accountID, remoteID)
        guard var pending = pendingReactions[key], pending.operationID == operationID else { return }
        if let rollback {
            try applyReaction(accountID: accountID, targetMessageRemoteID: remoteID, reaction: rollback, preservePending: false)
            pendingReactions.removeValue(forKey: key)
        } else {
            pending.confirmed = true
            pending.deadline = Date().addingTimeInterval(120)
            pendingReactions[key] = pending
        }
    }

    private final class PendingMessageMutation {
        let operationID: UUID
        let mutation: MessageMutation
        let baseline: Message
        var confirmed = false
        var deadline = Date.distantFuture
        var previous: PendingMessageMutation?

        init(operationID: UUID, mutation: MessageMutation, baseline: Message, previous: PendingMessageMutation?) {
            self.operationID = operationID
            self.mutation = mutation
            self.baseline = baseline
            self.previous = previous
        }
    }
    private var pendingMessageMutations: [String: [MessageMutation.Field: PendingMessageMutation]] = [:]

    private func pruneConfirmedMessageMutations() {
        let now = Date()
        for (key, changes) in pendingMessageMutations {
            for (field, change) in changes where change.confirmed && change.deadline < now {
                pendingMessageMutations[key]?[field] = nil
            }
            if pendingMessageMutations[key]?.isEmpty == true { pendingMessageMutations[key] = nil }
        }
    }

    private func messageForMutationSnapshot(_ incoming: Message) -> Message? {
        let key = reactionKey(incoming.accountID, incoming.remoteID)
        guard let pending = pendingMessageMutations[key] else { return incoming }
        var result: Message? = incoming
        for (field, change) in pending {
            if change.confirmed && (change.deadline < Date() || change.mutation.matches(incoming)) {
                pendingMessageMutations[key]?[field] = nil
            } else {
                result = result.flatMap { change.mutation.applying(to: $0) }
            }
        }
        if pendingMessageMutations[key]?.isEmpty == true { pendingMessageMutations[key] = nil }
        return result
    }

    /// Registers a sync guard and persists the optimistic change atomically on the store actor.
    @discardableResult
    public func beginMessageMutation(message: Message, mutation: MessageMutation, operationID: UUID) throws -> Message {
        let stmt = try prepare("""
            SELECT id, conversation_id, account_id, provider_id, remote_id,
                   sender_id, sender_name, sender_address, body, subject,
                   timestamp, is_outgoing, delivery_status, reply_to_message_id, reply_to_sender, reply_to_preview,
                   email_message_id, in_reply_to_header, references_json, thread_id, attachments_json, reactions_json, is_pinned, is_edited, mentions_json, translated_body, translated_language, buttons_json
            FROM messages WHERE account_id = ? AND remote_id = ? LIMIT 1;
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, message.accountID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, message.remoteID, -1, SQLITE_TRANSIENT)
        guard let baseline = decodeMessageRows(stmt).first else {
            throw SQLiteStoreError.stepFailed("Message is no longer available")
        }
        pruneConfirmedMessageMutations()
        try Self.executeRaw(db: db, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            switch mutation {
            case .body(let text): try updateMessageBody(accountID: baseline.accountID, remoteID: baseline.remoteID, body: text)
            case .pinned(let pinned): try setMessagePinned(id: baseline.id, pinned: pinned)
            case .delete: try deleteMessage(id: baseline.id)
            }
            try refreshConversationPreview(conversationID: baseline.conversationID)
            try Self.executeRaw(db: db, sql: "COMMIT;")
        } catch {
            try? Self.executeRaw(db: db, sql: "ROLLBACK;")
            throw error
        }
        pendingMessageMutations[reactionKey(message.accountID, message.remoteID), default: [:]][mutation.field] =
            PendingMessageMutation(operationID: operationID, mutation: mutation, baseline: baseline,
                                   previous: pendingMessageMutations[reactionKey(message.accountID, message.remoteID)]?[mutation.field])
        return baseline
    }

    public func finishMessageMutation(message: Message, mutation: MessageMutation, operationID: UUID, rollback: Bool = false) throws {
        let key = reactionKey(message.accountID, message.remoteID)
        guard let pending = pendingMessageMutations[key]?[mutation.field], pending.operationID == operationID else { return }
        if rollback {
            pendingMessageMutations[key]?[mutation.field] = pending.previous
            let baseline = pending.baseline
            switch mutation {
            case .body: try updateMessageBody(accountID: baseline.accountID, remoteID: baseline.remoteID, body: baseline.body, isEdited: baseline.isEdited)
            case .pinned: try setMessagePinned(id: baseline.id, pinned: baseline.isPinned)
            case .delete: try upsertMessages([baseline])
            }
        } else {
            // Native push events can use targeted SQL setters instead of snapshot upserts.
            switch mutation {
            case .body(let text): try updateMessageBody(accountID: message.accountID, remoteID: message.remoteID, body: text)
            case .pinned(let pinned): try setMessagePinned(id: message.id, pinned: pinned)
            case .delete: try deleteMessage(id: message.id)
            }
            pending.confirmed = true
            pending.previous = nil
            pending.deadline = Date().addingTimeInterval(120)
            pendingMessageMutations[key]?[mutation.field] = pending
        }
        if pendingMessageMutations[key]?.isEmpty == true { pendingMessageMutations[key] = nil }
        try refreshConversationPreview(conversationID: message.conversationID)
    }

    /// Read-only connections share committed WAL snapshots without queueing
    /// behind this store's history imports or running schema migrations.
    public init(path: String = ":memory:", readOnly: Bool = false) throws {
        self.path = path
        if !readOnly, path != ":memory:" {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        }

        var handle: OpaquePointer?
        let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(path, &handle, flags, nil) != SQLITE_OK {
            let err = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown error"
            sqlite3_close(handle)
            throw SQLiteStoreError.openFailed(err)
        }
        self.handleBox = SQLiteHandleBox(handle)
        if readOnly {
            try Self.executeRaw(db: handle, sql: "PRAGMA query_only = ON;")
            return
        }
        try Self.configurePragmas(db: handle)
        try Self.createSchema(db: handle)
        try Self.migrateSchema(db: handle)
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
            is_edited INTEGER NOT NULL DEFAULT 0,
            is_archived INTEGER NOT NULL DEFAULT 0,
            avatar_url TEXT,
            parent_remote_id TEXT,
            has_subchats INTEGER NOT NULL DEFAULT 0,
            presence TEXT NOT NULL DEFAULT 'unknown',
            auto_translate_language TEXT,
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
            delivery_status TEXT NOT NULL DEFAULT 'sent',
            reply_to_message_id TEXT,
            reply_to_sender TEXT,
            reply_to_preview TEXT,
            email_message_id TEXT,
            in_reply_to_header TEXT,
            references_json TEXT NOT NULL,
            thread_id TEXT,
            attachments_json TEXT NOT NULL,
            reactions_json TEXT NOT NULL DEFAULT '[]',
            is_pinned INTEGER NOT NULL DEFAULT 0,
            is_edited INTEGER NOT NULL DEFAULT 0,
            mentions_json TEXT,
            translated_body TEXT,
            translated_language TEXT,
            buttons_json TEXT,
            forward_logs TEXT NOT NULL DEFAULT '[]',
            UNIQUE(account_id, remote_id)
        );

        CREATE INDEX IF NOT EXISTS idx_messages_conv_time
            ON messages(conversation_id, timestamp ASC);

        CREATE TABLE IF NOT EXISTS auto_forward_rules (
            id TEXT PRIMARY KEY,
            from_account_id TEXT NOT NULL DEFAULT '',
            from_provider TEXT NOT NULL,
            from_id TEXT NOT NULL,
            to_account_id TEXT NOT NULL DEFAULT '',
            to_provider TEXT NOT NULL,
            to_id TEXT NOT NULL,
            created_at REAL NOT NULL,
            UNIQUE(from_account_id, from_provider, from_id, to_account_id, to_provider, to_id)
        );

        CREATE INDEX IF NOT EXISTS idx_auto_forward_from
            ON auto_forward_rules(from_provider, from_id);

        CREATE TABLE IF NOT EXISTS calendar_events (
            id TEXT PRIMARY KEY,
            account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
            starts_at REAL NOT NULL,
            ends_at REAL NOT NULL,
            payload TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_calendar_events_range ON calendar_events(account_id, starts_at, ends_at);
        CREATE TABLE IF NOT EXISTS calendar_sync_state (
            account_id TEXT PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,
            range_start REAL NOT NULL,
            range_end REAL NOT NULL,
            refreshed_at REAL NOT NULL
        );

        CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
            message_id UNINDEXED,
            conversation_id UNINDEXED,
            sender_name,
            subject,
            body
        );
        """)
    }

    private static func migrateSchema(db: OpaquePointer?) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(messages);", -1, &stmt, nil) == SQLITE_OK else {
            return
        }
        defer { sqlite3_finalize(stmt) }
        var columns: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cStr = sqlite3_column_text(stmt, 1) {
                columns.insert(String(cString: cStr))
            }
        }
        if !columns.contains("reply_to_sender") {
            try executeRaw(db: db, sql: "ALTER TABLE messages ADD COLUMN reply_to_sender TEXT;")
        }
        if !columns.contains("reply_to_preview") {
            try executeRaw(db: db, sql: "ALTER TABLE messages ADD COLUMN reply_to_preview TEXT;")
        }
        if !columns.contains("mentions_json") {
            try executeRaw(db: db, sql: "ALTER TABLE messages ADD COLUMN mentions_json TEXT;")
        }
        if !columns.contains("reactions_json") {
            try executeRaw(db: db, sql: "ALTER TABLE messages ADD COLUMN reactions_json TEXT NOT NULL DEFAULT '[]';")
        }
        if !columns.contains("delivery_status") {
            try executeRaw(db: db, sql: "ALTER TABLE messages ADD COLUMN delivery_status TEXT NOT NULL DEFAULT 'sent';")
        }
        if !columns.contains("is_pinned") {
            try executeRaw(db: db, sql: "ALTER TABLE messages ADD COLUMN is_pinned INTEGER NOT NULL DEFAULT 0;")
        }
        if !columns.contains("is_edited") {
            try executeRaw(db: db, sql: "ALTER TABLE messages ADD COLUMN is_edited INTEGER NOT NULL DEFAULT 0;")
        }
        if !columns.contains("forward_logs") {
            try executeRaw(db: db, sql: "ALTER TABLE messages ADD COLUMN forward_logs TEXT NOT NULL DEFAULT '[]';")
        }
        if !columns.contains("translated_body") {
            try executeRaw(db: db, sql: "ALTER TABLE messages ADD COLUMN translated_body TEXT;")
        }
        if !columns.contains("translated_language") {
            try executeRaw(db: db, sql: "ALTER TABLE messages ADD COLUMN translated_language TEXT;")
        }
        if !columns.contains("buttons_json") {
            try executeRaw(db: db, sql: "ALTER TABLE messages ADD COLUMN buttons_json TEXT;")
        }

        var convStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(conversations);", -1, &convStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(convStmt) }
            var convCols: Set<String> = []
            while sqlite3_step(convStmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(convStmt, 1) {
                    convCols.insert(String(cString: cStr))
                }
            }
            if !convCols.contains("is_archived") {
                try executeRaw(db: db, sql: "ALTER TABLE conversations ADD COLUMN is_archived INTEGER NOT NULL DEFAULT 0;")
            }
            if !convCols.contains("avatar_url") {
                try executeRaw(db: db, sql: "ALTER TABLE conversations ADD COLUMN avatar_url TEXT;")
            }
            if !convCols.contains("parent_remote_id") {
                try executeRaw(db: db, sql: "ALTER TABLE conversations ADD COLUMN parent_remote_id TEXT;")
            }
            if !convCols.contains("has_subchats") {
                try executeRaw(db: db, sql: "ALTER TABLE conversations ADD COLUMN has_subchats INTEGER NOT NULL DEFAULT 0;")
            }
            if !convCols.contains("participant_count") {
                try executeRaw(db: db, sql: "ALTER TABLE conversations ADD COLUMN participant_count INTEGER;")
            }
            if !convCols.contains("presence") {
                try executeRaw(db: db, sql: "ALTER TABLE conversations ADD COLUMN presence TEXT NOT NULL DEFAULT 'unknown';")
            }
            if !convCols.contains("auto_translate_language") {
                try executeRaw(db: db, sql: "ALTER TABLE conversations ADD COLUMN auto_translate_language TEXT;")
            }
        }
        // Rebuild auto_forward_rules if it lacks the account-scoped UNIQUE constraint.
        var afSqlStmt: OpaquePointer?
        var needsAFRebuild = false
        var hasFromAccountCol = false
        var hasToAccountCol = false
        if sqlite3_prepare_v2(db, "SELECT sql FROM sqlite_master WHERE type='table' AND name='auto_forward_rules';", -1, &afSqlStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(afSqlStmt) }
            if sqlite3_step(afSqlStmt) == SQLITE_ROW, let sqlPtr = sqlite3_column_text(afSqlStmt, 0) {
                let tableSQL = String(cString: sqlPtr)
                needsAFRebuild = !tableSQL.contains("from_account_id, from_provider")
            }
        }
        var afStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(auto_forward_rules);", -1, &afStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(afStmt) }
            while sqlite3_step(afStmt) == SQLITE_ROW {
                if let namePtr = sqlite3_column_text(afStmt, 1) {
                    let colName = String(cString: namePtr)
                    if colName == "from_account_id" { hasFromAccountCol = true }
                    if colName == "to_account_id" { hasToAccountCol = true }
                }
            }
        }
        if needsAFRebuild {
            let fromColExpr = hasFromAccountCol ? "COALESCE(from_account_id, '')" : "''"
            let toColExpr = hasToAccountCol ? "COALESCE(to_account_id, '')" : "''"
            try executeRaw(db: db, sql: """
            BEGIN IMMEDIATE;
            CREATE TABLE auto_forward_rules_new (
                id TEXT PRIMARY KEY,
                from_account_id TEXT NOT NULL DEFAULT '',
                from_provider TEXT NOT NULL,
                from_id TEXT NOT NULL,
                to_account_id TEXT NOT NULL DEFAULT '',
                to_provider TEXT NOT NULL,
                to_id TEXT NOT NULL,
                created_at REAL NOT NULL,
                UNIQUE(from_account_id, from_provider, from_id, to_account_id, to_provider, to_id)
            );
            INSERT OR IGNORE INTO auto_forward_rules_new (id, from_account_id, from_provider, from_id, to_account_id, to_provider, to_id, created_at)
            SELECT id, \(fromColExpr), from_provider, from_id, \(toColExpr), to_provider, to_id, created_at
            FROM auto_forward_rules;
            DROP TABLE auto_forward_rules;
            ALTER TABLE auto_forward_rules_new RENAME TO auto_forward_rules;
            CREATE INDEX IF NOT EXISTS idx_auto_forward_from
                ON auto_forward_rules(from_provider, from_id);
            COMMIT;
            """)
        }
        // Repair 1:1 Teams chats that were titled with the account owner's own name.
        try executeRaw(db: db, sql: """
        UPDATE conversations
        SET title = (
            SELECT TRIM(m.sender_name) FROM messages m
            WHERE m.conversation_id = conversations.id AND m.is_outgoing = 0
              AND TRIM(m.sender_name) != ''
              AND LOWER(TRIM(m.sender_name)) NOT IN ('you', 'me', 'microsoft teams', 'teams chat')
            ORDER BY m.timestamp DESC LIMIT 1
        )
        WHERE provider_id = 'teams' AND is_group = 0
          AND EXISTS (SELECT 1 FROM messages o WHERE o.conversation_id = conversations.id AND o.is_outgoing = 1)
          AND EXISTS (SELECT 1 FROM messages m WHERE m.conversation_id = conversations.id AND m.is_outgoing = 0
                      AND TRIM(m.sender_name) != ''
                      AND LOWER(TRIM(m.sender_name)) NOT IN ('you', 'me', 'microsoft teams', 'teams chat'))
          AND NOT EXISTS (SELECT 1 FROM messages m WHERE m.conversation_id = conversations.id AND m.is_outgoing = 0
                          AND TRIM(m.sender_name) = TRIM(conversations.title));
        """)
        try executeRaw(db: db, sql: """
        UPDATE conversations
        SET title = (
            SELECT TRIM(m.sender_name)
            FROM messages m
            WHERE m.conversation_id = conversations.id
              AND m.is_outgoing = 0
              AND TRIM(m.sender_name) != ''
              AND LOWER(TRIM(m.sender_name)) NOT IN ('you', 'me', 'microsoft teams', 'teams chat')
            ORDER BY m.timestamp DESC
            LIMIT 1
        )
        WHERE is_group = 0
          AND (TRIM(title) = '' OR title = remote_id OR title = subtitle OR title IN ('Group', 'Chat', 'Conversation', 'Microsoft Teams', 'Teams Chat'))
          AND EXISTS (
            SELECT 1 FROM messages m
            WHERE m.conversation_id = conversations.id
              AND m.is_outgoing = 0
              AND TRIM(m.sender_name) != ''
              AND LOWER(TRIM(m.sender_name)) NOT IN ('you', 'me', 'microsoft teams', 'teams chat')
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

    /// Clears only this account's local history. Account credentials, chat identity,
    /// names, pinned/archive state and the other accounts remain intact.
    public func clearAccountHistory(accountID: UUID) throws {
        try Self.executeRaw(db: db, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            for sql in [
                "DELETE FROM messages_fts WHERE message_id IN (SELECT id FROM messages WHERE account_id = ?);",
                "DELETE FROM messages WHERE account_id = ?;",
                "UPDATE conversations SET last_message_preview = '', last_message_at = 0, unread_count = 0 WHERE account_id = ?;"
            ] {
                let stmt = try prepare(sql)
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, accountID.uuidString, -1, SQLITE_TRANSIENT)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw SQLiteStoreError.stepFailed(lastErrorMessage())
                }
            }
            try Self.executeRaw(db: db, sql: "COMMIT;")
        } catch {
            try? Self.executeRaw(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    public func clearDemoData() throws {
        let sql = "DELETE FROM accounts WHERE is_demo = 1;"
        try Self.executeRaw(db: db, sql: sql)
    }

    // MARK: - Conversations

    public func upsertConversation(_ conv: Conversation, authoritativePreview: Bool = false, authoritativeUnreadCount: Bool = false) throws {
        let sql = """
        INSERT INTO conversations (id, account_id, provider_id, remote_id, title, subtitle, sender_address, is_group, participants_json, unread_count, last_message_at, last_message_preview, is_pinned, is_archived, avatar_url, parent_remote_id, has_subchats, presence, participant_count, auto_translate_language)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(account_id, remote_id) DO UPDATE SET
            title = CASE
                WHEN TRIM(excluded.title) = '' OR excluded.title = excluded.remote_id
                    OR excluded.title = excluded.subtitle THEN conversations.title
                WHEN TRIM(conversations.title) = '' OR conversations.title = conversations.remote_id
                    OR conversations.title = conversations.subtitle
                    OR conversations.title IN ('Group', 'Chat', 'Conversation')
                    OR (excluded.provider_id = 'teams' AND excluded.is_group = 1) THEN excluded.title
                ELSE conversations.title
            END,
            subtitle = COALESCE(excluded.subtitle, conversations.subtitle),
            sender_address = COALESCE(excluded.sender_address, conversations.sender_address),
            is_group = excluded.is_group,
            participants_json = excluded.participants_json,
            participant_count = COALESCE(excluded.participant_count, conversations.participant_count),
            unread_count = CASE
                WHEN \(authoritativeUnreadCount ? 1 : 0) = 1 THEN excluded.unread_count
                ELSE MAX(conversations.unread_count, excluded.unread_count)
            END,
            last_message_at = CASE
                WHEN \(authoritativePreview ? 1 : 0) = 1 THEN excluded.last_message_at
                WHEN excluded.last_message_at <= 0 AND conversations.last_message_preview = '' THEN excluded.last_message_at
                WHEN excluded.last_message_at <= 0 THEN conversations.last_message_at
                WHEN conversations.last_message_preview = '' THEN excluded.last_message_at
                ELSE MAX(conversations.last_message_at, excluded.last_message_at)
            END,
            last_message_preview = CASE
                WHEN \(authoritativePreview ? 1 : 0) = 1 THEN excluded.last_message_preview
                WHEN excluded.last_message_preview != '' AND (conversations.last_message_preview = '' OR excluded.last_message_at >= conversations.last_message_at) THEN excluded.last_message_preview
                ELSE conversations.last_message_preview
            END,
            is_pinned = MAX(conversations.is_pinned, excluded.is_pinned),
            avatar_url = CASE
                WHEN excluded.avatar_url IS NOT NULL AND excluded.avatar_url != '' THEN excluded.avatar_url
                ELSE conversations.avatar_url
            END,
            parent_remote_id = COALESCE(excluded.parent_remote_id, conversations.parent_remote_id),
            has_subchats = MAX(conversations.has_subchats, excluded.has_subchats),
            presence = CASE
                WHEN excluded.presence != 'unknown' THEN excluded.presence
                ELSE conversations.presence
            END,
            auto_translate_language = COALESCE(excluded.auto_translate_language, conversations.auto_translate_language);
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
        sqlite3_bind_int(stmt, 14, conv.isArchived ? 1 : 0)
        bindOptionalText(stmt, 15, conv.avatarURL)
        bindOptionalText(stmt, 16, conv.parentRemoteID)
        sqlite3_bind_int(stmt, 17, conv.hasSubchats ? 1 : 0)
        sqlite3_bind_text(stmt, 18, conv.presence.rawValue, -1, SQLITE_TRANSIENT)
        if let count = conv.participantCount, count > 0 { sqlite3_bind_int64(stmt, 19, Int64(count)) }
        else { sqlite3_bind_null(stmt, 19) }
        bindOptionalText(stmt, 20, conv.autoTranslateLanguage)

        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
        // Provider snapshots may carry stale snippets or newly allocated local UUIDs.
        let identity = try prepare("SELECT id FROM conversations WHERE account_id = ? AND remote_id = ?;")
        defer { sqlite3_finalize(identity) }
        sqlite3_bind_text(identity, 1, conv.accountID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(identity, 2, conv.remoteID, -1, SQLITE_TRANSIENT)
        if sqlite3_step(identity) == SQLITE_ROW, let rawID = colText(identity, 0), let id = UUID(uuidString: rawID) {
            try refreshConversationPreview(conversationID: id, allowOlder: false)
        }

    }

    /// Batch-upserts conversations in a single SQLite transaction to avoid per-row WAL fsync/checkpoint storms.
    public func upsertConversations(_ conversations: [Conversation], authoritativePreview: Bool = false, authoritativeUnreadCount: Bool = false) throws {
        guard !conversations.isEmpty else { return }
        try Self.executeRaw(db: db, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            for conv in conversations {
                try upsertConversation(conv, authoritativePreview: authoritativePreview, authoritativeUnreadCount: authoritativeUnreadCount)
            }
            try Self.executeRaw(db: db, sql: "COMMIT;")
        } catch {
            try? Self.executeRaw(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    /// Merge provider-confirmed aliases within one account, retaining the canonical chat's identity and name.
    @discardableResult
    public func mergeConversationAliases(accountID: UUID, canonicalRemoteID: String, aliases: [String]) throws -> UUID? {
        try Self.executeRaw(db: db, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            var target = try fetchConversations(accountID: accountID, remoteID: canonicalRemoteID).first
            for alias in Set(aliases) where alias != canonicalRemoteID {
                guard let source = try fetchConversations(accountID: accountID, remoteID: alias).first else { continue }
                if target == nil {
                    let stmt = try prepare("UPDATE conversations SET remote_id = ? WHERE id = ?;")
                    defer { sqlite3_finalize(stmt) }
                    sqlite3_bind_text(stmt, 1, canonicalRemoteID, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(stmt, 2, source.id.uuidString, -1, SQLITE_TRANSIENT)
                    guard sqlite3_step(stmt) == SQLITE_DONE else { throw SQLiteStoreError.stepFailed(lastErrorMessage()) }
                    target = try fetchConversations(accountID: accountID, remoteID: canonicalRemoteID).first
                    continue
                }
                guard let destination = target else { continue }
                for sql in [
                    "UPDATE messages SET conversation_id = ? WHERE conversation_id = ?;",
                    "UPDATE messages_fts SET conversation_id = ? WHERE conversation_id = ?;",
                    "UPDATE conversations SET unread_count = unread_count + (SELECT unread_count FROM conversations WHERE id = ?), is_pinned = MAX(is_pinned, (SELECT is_pinned FROM conversations WHERE id = ?)) WHERE id = ?;",
                    "DELETE FROM conversations WHERE id = ?;"
                ] {
                    let stmt = try prepare(sql)
                    defer { sqlite3_finalize(stmt) }
                    if sql.hasPrefix("UPDATE conversations") {
                        sqlite3_bind_text(stmt, 1, source.id.uuidString, -1, SQLITE_TRANSIENT)
                        sqlite3_bind_text(stmt, 2, source.id.uuidString, -1, SQLITE_TRANSIENT)
                        sqlite3_bind_text(stmt, 3, destination.id.uuidString, -1, SQLITE_TRANSIENT)
                    } else if sql.hasPrefix("DELETE") {
                        sqlite3_bind_text(stmt, 1, source.id.uuidString, -1, SQLITE_TRANSIENT)
                    } else {
                        sqlite3_bind_text(stmt, 1, destination.id.uuidString, -1, SQLITE_TRANSIENT)
                        sqlite3_bind_text(stmt, 2, source.id.uuidString, -1, SQLITE_TRANSIENT)
                    }
                    guard sqlite3_step(stmt) == SQLITE_DONE else { throw SQLiteStoreError.stepFailed(lastErrorMessage()) }
                }
                try refreshConversationPreview(conversationID: destination.id)
            }
            try Self.executeRaw(db: db, sql: "COMMIT;")
            return target?.id
        } catch {
            try? Self.executeRaw(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    public func clearEmptyConversations(accountID: UUID) throws {
        let sql = "DELETE FROM conversations WHERE account_id = ? AND last_message_preview = '';"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, accountID.uuidString, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    public func fetchConversations(accountID: UUID? = nil, providerID: ProviderID? = nil, remoteID: String? = nil,
                                   directParticipantID: String? = nil) throws -> [Conversation] {
        var clauses: [String] = []
        if accountID != nil { clauses.append("account_id = ?") }
        if providerID != nil { clauses.append("provider_id = ?") }
        if remoteID != nil { clauses.append("remote_id = ?") }
        if directParticipantID != nil {
            // Participant IDs and chat IDs are different in several protocols.
            // Match saved incoming-message identity, never a display name.
            clauses.append("is_group = 0")
            clauses.append("(remote_id = ? OR EXISTS (SELECT 1 FROM messages m WHERE m.conversation_id = conversations.id AND m.account_id = conversations.account_id AND m.is_outgoing = 0 AND m.sender_id = ?))")
        }
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        let sql = """
        SELECT id, account_id, provider_id, remote_id, title, subtitle, sender_address, is_group, participants_json, unread_count, last_message_at, last_message_preview, is_pinned, is_archived, avatar_url, parent_remote_id, has_subchats, presence, participant_count, auto_translate_language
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
            bindIdx += 1
        }
        if let remoteID {
            sqlite3_bind_text(stmt, bindIdx, remoteID, -1, SQLITE_TRANSIENT)
            bindIdx += 1
        }
        if let directParticipantID {
            sqlite3_bind_text(stmt, bindIdx, directParticipantID, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, bindIdx + 1, directParticipantID, -1, SQLITE_TRANSIENT)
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
                isPinned: sqlite3_column_int(stmt, 12) != 0,
                isArchived: sqlite3_column_int(stmt, 13) != 0,
                avatarURL: colText(stmt, 14),
                parentRemoteID: colText(stmt, 15),
                hasSubchats: sqlite3_column_int(stmt, 16) != 0,
                presence: UserPresence(rawValue: colText(stmt, 17) ?? "") ?? .unknown,
                participantCount: sqlite3_column_type(stmt, 18) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 18)),
                autoTranslateLanguage: colText(stmt, 19)
            ))
        }
        return results
    }

    public func setConversationAutoTranslate(conversationID: UUID, language: String?) throws {
        let sql = "UPDATE conversations SET auto_translate_language = ? WHERE id = ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        bindOptionalText(stmt, 1, language)
        sqlite3_bind_text(stmt, 2, conversationID.uuidString, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    public func updateMessageTranslation(id: UUID, translatedBody: String?, translatedLanguage: String?, expectedBody: String? = nil) throws {
        let sql = "UPDATE messages SET translated_body = ?, translated_language = ? WHERE id = ? AND (? IS NULL OR body = ?);"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        bindOptionalText(stmt, 1, translatedBody)
        bindOptionalText(stmt, 2, translatedLanguage)
        sqlite3_bind_text(stmt, 3, id.uuidString, -1, SQLITE_TRANSIENT)
        bindOptionalText(stmt, 4, expectedBody)
        bindOptionalText(stmt, 5, expectedBody)
        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    public func setConversationArchived(conversationID: UUID, archived: Bool) throws {
        let sql = "UPDATE conversations SET is_archived = ? WHERE id = ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, archived ? 1 : 0)
        sqlite3_bind_text(stmt, 2, conversationID.uuidString, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    public func setConversationArchived(accountID: UUID, remoteID: String, archived: Bool) throws {
        let sql = "UPDATE conversations SET is_archived = ? WHERE account_id = ? AND remote_id = ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, archived ? 1 : 0)
        sqlite3_bind_text(stmt, 2, accountID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, remoteID, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    public func setConversationPinned(conversationID: UUID, pinned: Bool) throws {
        let sql = "UPDATE conversations SET is_pinned = ? WHERE id = ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, pinned ? 1 : 0)
        sqlite3_bind_text(stmt, 2, conversationID.uuidString, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    public func setConversationPinned(accountID: UUID, remoteID: String, pinned: Bool) throws {
        let sql = "UPDATE conversations SET is_pinned = ? WHERE account_id = ? AND remote_id = ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, pinned ? 1 : 0)
        sqlite3_bind_text(stmt, 2, accountID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, remoteID, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    public func updateConversationPresence(accountID: UUID, remoteID: String, presence: UserPresence) throws {
        let sql = "UPDATE conversations SET presence = ? WHERE account_id = ? AND remote_id = ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, presence.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, accountID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, remoteID, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    public func markConversationRead(conversationID: UUID, upTo: Date? = nil) throws {
        let sql: String
        if upTo != nil {
            sql = "UPDATE conversations SET unread_count = 0 WHERE id = ? AND last_message_at <= ?;"
        } else {
            sql = "UPDATE conversations SET unread_count = 0 WHERE id = ?;"
        }
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, conversationID.uuidString, -1, SQLITE_TRANSIENT)
        if let upTo {
            sqlite3_bind_double(stmt, 2, upTo.timeIntervalSince1970)
        }
        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    public func setConversationUnreadCount(conversationID: UUID, unreadCount: Int) throws {
        let sql = "UPDATE conversations SET unread_count = ? WHERE id = ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(max(0, unreadCount)))
        sqlite3_bind_text(stmt, 2, conversationID.uuidString, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    // MARK: - Messages & FTS5

    /// Atomically import a live batch and identify genuinely new messages for notifications.
    public func upsertIncomingMessages(_ incoming: [Message]) throws -> [Message] {
        try Self.executeRaw(db: db, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let exists = try prepare("SELECT 1 FROM messages WHERE account_id = ? AND remote_id = ? LIMIT 1;")
            defer { sqlite3_finalize(exists) }
            var fresh: [Message] = []
            var seen = Set<String>()
            for message in incoming {
                sqlite3_reset(exists)
                sqlite3_clear_bindings(exists)
                sqlite3_bind_text(exists, 1, message.accountID.uuidString, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(exists, 2, message.remoteID, -1, SQLITE_TRANSIENT)
                let result = sqlite3_step(exists)
                guard result == SQLITE_ROW || result == SQLITE_DONE else { throw SQLiteStoreError.stepFailed(lastErrorMessage()) }
                if result == SQLITE_DONE, seen.insert(message.accountID.uuidString + "|" + message.remoteID).inserted {
                    fresh.append(message)
                }
            }
            try upsertMessages(incoming, manageTransaction: false)
            try Self.executeRaw(db: db, sql: "COMMIT;")
            return fresh
        } catch {
            try? Self.executeRaw(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    public func upsertMessages(_ messages: [Message]) throws {
        try upsertMessages(messages, manageTransaction: true)
    }

    private func upsertMessages(_ messages: [Message], manageTransaction: Bool) throws {
        guard !messages.isEmpty else { return }
        pruneConfirmedMessageMutations()
        let msgSQL = """
        INSERT INTO messages (
            id, conversation_id, account_id, provider_id, remote_id,
            sender_id, sender_name, sender_address, body, subject,
            timestamp, is_outgoing, delivery_status, reply_to_message_id, reply_to_sender, reply_to_preview,
            email_message_id, in_reply_to_header, references_json, thread_id, attachments_json, reactions_json, is_pinned, is_edited, mentions_json, translated_body, translated_language, buttons_json
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(account_id, remote_id) DO UPDATE SET
            body = excluded.body,
            subject = excluded.subject,
            timestamp = excluded.timestamp,
            delivery_status = CASE
                WHEN messages.delivery_status = 'read' OR excluded.delivery_status = 'read' THEN 'read'
                WHEN messages.delivery_status = 'delivered' OR excluded.delivery_status = 'delivered' THEN 'delivered'
                WHEN excluded.delivery_status != '' THEN excluded.delivery_status
                ELSE messages.delivery_status
            END,
            reply_to_sender = COALESCE(excluded.reply_to_sender, messages.reply_to_sender),
            reply_to_preview = COALESCE(excluded.reply_to_preview, messages.reply_to_preview),
            thread_id = excluded.thread_id,
            attachments_json = excluded.attachments_json,
            reactions_json = CASE WHEN ? THEN excluded.reactions_json ELSE messages.reactions_json END,
            is_pinned = CASE WHEN excluded.provider_id = 'telegram' THEN excluded.is_pinned ELSE MAX(messages.is_pinned, excluded.is_pinned) END,
            is_edited = MAX(messages.is_edited, excluded.is_edited),
            mentions_json = CASE WHEN excluded.mentions_json IS NOT NULL THEN excluded.mentions_json WHEN excluded.body != messages.body THEN NULL ELSE messages.mentions_json END,
            translated_body = CASE WHEN excluded.translated_body IS NOT NULL THEN excluded.translated_body WHEN excluded.body != messages.body THEN NULL ELSE messages.translated_body END,
            translated_language = CASE WHEN excluded.translated_language IS NOT NULL THEN excluded.translated_language WHEN excluded.body != messages.body THEN NULL ELSE messages.translated_language END,
            buttons_json = CASE WHEN excluded.buttons_json IS NOT NULL THEN excluded.buttons_json ELSE messages.buttons_json END;
        """
        let ftsDeleteSQL = "DELETE FROM messages_fts WHERE message_id = ?;"
        let ftsInsertSQL = "INSERT INTO messages_fts (message_id, conversation_id, sender_name, subject, body) VALUES (?, ?, ?, ?, ?);"

        let encoder = JSONEncoder()
        if manageTransaction { try Self.executeRaw(db: db, sql: "BEGIN IMMEDIATE TRANSACTION;") }
        do {
            let msgStmt = try prepare(msgSQL)
            defer { sqlite3_finalize(msgStmt) }
            let ftsDelStmt = try prepare(ftsDeleteSQL)
            defer { sqlite3_finalize(ftsDelStmt) }
            let ftsInsStmt = try prepare(ftsInsertSQL)
            defer { sqlite3_finalize(ftsInsStmt) }

            let existingAttachmentsStmt = try prepare("SELECT attachments_json, id, sender_name, subject, body FROM messages WHERE account_id = ? AND remote_id = ?;")
            defer { sqlite3_finalize(existingAttachmentsStmt) }

            for incoming in messages {
                guard let m = messageForMutationSnapshot(incoming) else { continue }
                sqlite3_reset(existingAttachmentsStmt)
                sqlite3_clear_bindings(existingAttachmentsStmt)
                sqlite3_bind_text(existingAttachmentsStmt, 1, m.accountID.uuidString, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(existingAttachmentsStmt, 2, m.remoteID, -1, SQLITE_TRANSIENT)
                let step = sqlite3_step(existingAttachmentsStmt)
                guard step == SQLITE_ROW || step == SQLITE_DONE else {
                    throw SQLiteStoreError.stepFailed(lastErrorMessage())
                }
                var previous: [MessageAttachment] = []
                var existingID: String?
                var ftsChanged = true
                if step == SQLITE_ROW {
                    if let text = sqlite3_column_text(existingAttachmentsStmt, 0) {
                        previous = (try? JSONDecoder().decode([MessageAttachment].self, from: Data(String(cString: text).utf8))) ?? []
                    }
                    if let idText = sqlite3_column_text(existingAttachmentsStmt, 1) {
                        existingID = String(cString: idText)
                    }
                    let oldSender = sqlite3_column_text(existingAttachmentsStmt, 2).map { String(cString: $0) } ?? ""
                    let oldSubject = sqlite3_column_text(existingAttachmentsStmt, 3).map { String(cString: $0) } ?? ""
                    let oldBody = sqlite3_column_text(existingAttachmentsStmt, 4).map { String(cString: $0) } ?? ""
                    ftsChanged = oldSender != m.senderName || oldSubject != (m.subject ?? "") || oldBody != m.body
                }
                // Provider snapshots omit downloaded files and may allocate fresh UUIDs.
                // Match within this account/message, consuming each old attachment once.
                let attachments = m.attachments.map { incoming in
                    guard let index = previous.firstIndex(where: { old in
                        old.matchesRemoteMedia(incoming)
                    }) else { return incoming }
                    let old = previous.remove(at: index)
                    func cached(_ path: String?) -> String? {
                        guard let path, !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return nil }
                        return path
                    }
                    return MessageAttachment(id: old.id, filename: incoming.filename, mimeType: incoming.mimeType,
                                             byteSize: incoming.byteSize > 0 ? incoming.byteSize : old.byteSize,
                                             localPath: cached(old.localPath) ?? cached(incoming.localPath),
                                             thumbnailPath: cached(old.thumbnailPath) ?? cached(incoming.thumbnailPath),
                                             remotePayload: incoming.remotePayload,
                                             isRoundVideo: incoming.isRoundVideo || old.isRoundVideo)
                }
                sqlite3_reset(msgStmt)
                sqlite3_clear_bindings(msgStmt)

                let refsJSON = String(data: (try? encoder.encode(m.referencesHeader)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
                let attJSON = String(data: (try? encoder.encode(attachments)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
                let reactions = reactionsForSnapshot(m.reactions, accountID: m.accountID, remoteID: m.remoteID)
                let reactJSON = String(data: (try? encoder.encode(reactions)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"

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
                sqlite3_bind_text(msgStmt, 13, m.deliveryStatus.rawValue, -1, SQLITE_TRANSIENT)
                bindOptionalText(msgStmt, 14, m.replyToMessageID)
                bindOptionalText(msgStmt, 15, m.replyToSenderName)
                bindOptionalText(msgStmt, 16, m.replyToPreview)
                bindOptionalText(msgStmt, 17, m.emailMessageID)
                bindOptionalText(msgStmt, 18, m.inReplyToHeader)
                sqlite3_bind_text(msgStmt, 19, refsJSON, -1, SQLITE_TRANSIENT)
                bindOptionalText(msgStmt, 20, m.threadID)
                sqlite3_bind_text(msgStmt, 21, attJSON, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(msgStmt, 22, reactJSON, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(msgStmt, 23, m.isPinned ? 1 : 0)
                sqlite3_bind_int(msgStmt, 24, m.isEdited ? 1 : 0)
                // Resolve optional-field authority at the same write that merges
                // the message. A prior read/merge would race another writer.
                let replaceReactions = m.reactionsAreAuthoritative ?? !reactions.isEmpty
                bindOptionalText(msgStmt, 25, try m.mentions.map { String(decoding: try encoder.encode($0), as: UTF8.self) })
                bindOptionalText(msgStmt, 26, m.translatedBody)
                bindOptionalText(msgStmt, 27, m.translatedLanguage)
                bindOptionalText(msgStmt, 28, try m.buttons.map { String(decoding: try encoder.encode($0), as: UTF8.self) })
                sqlite3_bind_int(msgStmt, 29, replaceReactions ? 1 : 0)

                if sqlite3_step(msgStmt) != SQLITE_DONE {
                    throw SQLiteStoreError.stepFailed(lastErrorMessage())
                }

                if ftsChanged {
                    let canonicalID = existingID ?? m.id.uuidString
                    if existingID != nil {
                        sqlite3_reset(ftsDelStmt)
                        sqlite3_clear_bindings(ftsDelStmt)
                        sqlite3_bind_text(ftsDelStmt, 1, canonicalID, -1, SQLITE_TRANSIENT)
                        _ = sqlite3_step(ftsDelStmt)
                    }

                    sqlite3_reset(ftsInsStmt)
                    sqlite3_clear_bindings(ftsInsStmt)
                    sqlite3_bind_text(ftsInsStmt, 1, canonicalID, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(ftsInsStmt, 2, m.conversationID.uuidString, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(ftsInsStmt, 3, m.senderName, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(ftsInsStmt, 4, m.subject ?? "", -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(ftsInsStmt, 5, m.body, -1, SQLITE_TRANSIENT)
                    _ = sqlite3_step(ftsInsStmt)
                }
            }
            let titleBackfillStmt = try prepare("""
            UPDATE conversations
            SET title = ?
            WHERE id = ?
              AND is_group = 0
              AND (TRIM(title) = '' OR title = remote_id OR title = subtitle OR title IN ('Group', 'Chat', 'Conversation', 'Microsoft Teams', 'Teams Chat'));
            """)
            defer { sqlite3_finalize(titleBackfillStmt) }
            var resolvedSenderByConv: [UUID: String] = [:]
            for m in messages where !m.isOutgoing {
                let candidate = m.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty,
                   !["you", "me", "microsoft teams", "teams chat"].contains(candidate.lowercased()) {
                    resolvedSenderByConv[m.conversationID] = candidate
                }
            }
            for (convID, senderName) in resolvedSenderByConv {
                sqlite3_reset(titleBackfillStmt)
                sqlite3_clear_bindings(titleBackfillStmt)
                sqlite3_bind_text(titleBackfillStmt, 1, senderName, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(titleBackfillStmt, 2, convID.uuidString, -1, SQLITE_TRANSIENT)
                _ = sqlite3_step(titleBackfillStmt)
            }
            for conversationID in Set(messages.map(\.conversationID)) {
                try refreshConversationPreview(conversationID: conversationID, allowOlder: false)
            }
            if manageTransaction { try Self.executeRaw(db: db, sql: "COMMIT;") }
        } catch {
            if manageTransaction { try? Self.executeRaw(db: db, sql: "ROLLBACK;") }
            throw error
        }
    }

    /// Keeps the local row identity even when a server echo arrived before send completed.
    /// Removes stuck outgoing `local-...` rows when a confirmed outgoing message
    /// (non-local `remote_id`, status `sent`/`delivered`/`read`) with matching body,
    /// attachment count/filenames, and nearby timestamp exists in the same conversation.
    @discardableResult
    public func removeConfirmedLocalDuplicates(conversationID: UUID, maxTimeSkew: TimeInterval = 120) throws -> Int {
        let cutoff = Date().addingTimeInterval(-86_400)
        let messages = try fetchMessages(conversationID: conversationID, limit: 100).filter { $0.timestamp >= cutoff }
        let confirmed = messages.filter {
            $0.isOutgoing
                && !$0.remoteID.hasPrefix("local-")
                && ($0.deliveryStatus == .sent || $0.deliveryStatus == .delivered || $0.deliveryStatus == .read)
        }
        guard !confirmed.isEmpty else { return 0 }
        let locals = messages.filter {
            $0.isOutgoing
                && $0.remoteID.hasPrefix("local-")
                && ($0.deliveryStatus == .sending || $0.deliveryStatus == .failed)
        }
        guard !locals.isEmpty else { return 0 }

        func signature(_ m: Message) -> (body: String, attachments: [String]) {
            let body = m.body.trimmingCharacters(in: .whitespacesAndNewlines)
            let files = m.attachments.map { "\($0.filename)|\($0.mimeType)" }.sorted()
            return (body, files)
        }

        let confirmedSigs = confirmed.map { ($0.timestamp, signature($0)) }
        var removed = 0
        for local in locals {
            let sig = signature(local)
            // Never deduplicate completely empty messages with no attachments.
            guard !sig.body.isEmpty || !sig.attachments.isEmpty else { continue }
            let matched = confirmedSigs.contains { ts, cSig in
                abs(ts.timeIntervalSince(local.timestamp)) <= maxTimeSkew
                    && cSig.body == sig.body
                    && cSig.attachments == sig.attachments
            }
            if matched {
                try deleteMessage(id: local.id)
                removed += 1
            }
        }
        return removed
    }

    public func confirmOutgoingMessage(_ message: Message, oldRemoteID: String) throws {
        try Self.executeRaw(db: db, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            if oldRemoteID != message.remoteID {
                let duplicates = try prepare("SELECT id FROM messages WHERE account_id = ? AND remote_id = ? AND id != ?;")
                defer { sqlite3_finalize(duplicates) }
                sqlite3_bind_text(duplicates, 1, message.accountID.uuidString, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(duplicates, 2, message.remoteID, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(duplicates, 3, message.id.uuidString, -1, SQLITE_TRANSIENT)
                var ids: [UUID] = []
                while sqlite3_step(duplicates) == SQLITE_ROW {
                    if let id = colText(duplicates, 0).flatMap(UUID.init(uuidString:)) { ids.append(id) }
                }
                for id in ids { try deleteMessage(id: id) }
                let update = try prepare("UPDATE messages SET remote_id = ? WHERE id = ? AND account_id = ?;")
                defer { sqlite3_finalize(update) }
                sqlite3_bind_text(update, 1, message.remoteID, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(update, 2, message.id.uuidString, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(update, 3, message.accountID.uuidString, -1, SQLITE_TRANSIENT)
                guard sqlite3_step(update) == SQLITE_DONE else { throw SQLiteStoreError.stepFailed(lastErrorMessage()) }
            }
            try upsertMessages([message], manageTransaction: false)
            try Self.executeRaw(db: db, sql: "COMMIT;")
        } catch {
            try? Self.executeRaw(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    /// Updates the attachments JSON payload of a persisted message after on-demand media download.
    public func updateMessageAttachments(messageID: UUID, attachments: [MessageAttachment]) throws {
        let sql = "UPDATE messages SET attachments_json = ? WHERE id = ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        let attJSON = String(data: (try? JSONEncoder().encode(attachments)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
        sqlite3_bind_text(stmt, 1, attJSON, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, messageID.uuidString, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    public func setMessagePinned(id: UUID, pinned: Bool) throws {
        let sql = "UPDATE messages SET is_pinned = ? WHERE id = ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, pinned ? 1 : 0)
        sqlite3_bind_text(stmt, 2, id.uuidString, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    public func updateMessageBody(accountID: UUID, remoteID: String, body: String, isEdited: Bool = true) throws {
        let sql = "UPDATE messages SET body = ?, is_edited = ?, mentions_json = NULL WHERE account_id = ? AND remote_id = ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, body, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, isEdited ? 1 : 0)
        sqlite3_bind_text(stmt, 3, accountID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, remoteID, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
        let fts = try prepare("UPDATE messages_fts SET body = ? WHERE message_id IN (SELECT id FROM messages WHERE account_id = ? AND remote_id = ?);")
        defer { sqlite3_finalize(fts) }
        sqlite3_bind_text(fts, 1, body, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(fts, 2, accountID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(fts, 3, remoteID, -1, SQLITE_TRANSIENT)
        if sqlite3_step(fts) != SQLITE_DONE { throw SQLiteStoreError.stepFailed(lastErrorMessage()) }

    }

    /// Applies or removes a reaction on a persisted message and returns its conversationID if found.
    @discardableResult
    public func applyReaction(accountID: UUID, targetMessageRemoteID: String, reaction: MessageReaction, preservePending: Bool = true) throws -> UUID? {
        let selectSQL = "SELECT id, conversation_id, reactions_json FROM messages WHERE account_id = ? AND remote_id = ? LIMIT 1;"
        let selStmt = try prepare(selectSQL)
        defer { sqlite3_finalize(selStmt) }
        sqlite3_bind_text(selStmt, 1, accountID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(selStmt, 2, targetMessageRemoteID, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(selStmt) == SQLITE_ROW,
              let msgID = colText(selStmt, 0),
              let convStr = colText(selStmt, 1),
              let convID = UUID(uuidString: convStr) else {
            return nil
        }

        let currentJSON = colText(selStmt, 2) ?? "[]"
        var reactions = (try? JSONDecoder().decode([MessageReaction].self, from: Data(currentJSON.utf8))) ?? []
        reactions.removeAll { existing in
            (reaction.isFromMe && existing.isFromMe)
                || (!reaction.senderID.isEmpty && existing.senderID == reaction.senderID)
        }
        if !reaction.emoji.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            reactions.append(reaction)
        }

        if preservePending {
            reactions = reactionsForSnapshot(reactions, accountID: accountID, remoteID: targetMessageRemoteID, allowConfirmation: reaction.isFromMe)
        }
        let updatedJSON = String(data: (try? JSONEncoder().encode(reactions)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
        let updateSQL = "UPDATE messages SET reactions_json = ? WHERE id = ?;"
        let updStmt = try prepare(updateSQL)
        defer { sqlite3_finalize(updStmt) }
        sqlite3_bind_text(updStmt, 1, updatedJSON, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(updStmt, 2, msgID, -1, SQLITE_TRANSIENT)
        if sqlite3_step(updStmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
        return convID
    }

    /// Replaces the full reaction snapshot on a persisted message (used by Telegram reaction updates) and returns its conversationID.
    @discardableResult
    public func replaceReactions(accountID: UUID, targetMessageRemoteID: String, reactions: [MessageReaction]) throws -> UUID? {
        let selectSQL = "SELECT id, conversation_id FROM messages WHERE account_id = ? AND remote_id = ? LIMIT 1;"
        let selStmt = try prepare(selectSQL)
        defer { sqlite3_finalize(selStmt) }
        sqlite3_bind_text(selStmt, 1, accountID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(selStmt, 2, targetMessageRemoteID, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(selStmt) == SQLITE_ROW,
              let msgID = colText(selStmt, 0),
              let convStr = colText(selStmt, 1),
              let convID = UUID(uuidString: convStr) else {
            return nil
        }

        let cleaned = reactionsForSnapshot(reactions.filter { !$0.emoji.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }, accountID: accountID, remoteID: targetMessageRemoteID)
        let updatedJSON = String(data: (try? JSONEncoder().encode(cleaned)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
        let updateSQL = "UPDATE messages SET reactions_json = ? WHERE id = ?;"
        let updStmt = try prepare(updateSQL)
        defer { sqlite3_finalize(updStmt) }
        sqlite3_bind_text(updStmt, 1, updatedJSON, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(updStmt, 2, msgID, -1, SQLITE_TRANSIENT)
        if sqlite3_step(updStmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
        return convID
    }

    /// Deletes a persisted message by local UUID.
    public func deleteMessage(id: UUID) throws {
        let delSQL = "DELETE FROM messages WHERE id = ?;"
        let stmt = try prepare(delSQL)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id.uuidString, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) != SQLITE_DONE {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
        let ftsStmt = try prepare("DELETE FROM messages_fts WHERE message_id = ?;")
        defer { sqlite3_finalize(ftsStmt) }
        sqlite3_bind_text(ftsStmt, 1, id.uuidString, -1, SQLITE_TRANSIENT)
        _ = sqlite3_step(ftsStmt)
    }

    /// Deletes a persisted message by accountID + remoteID and returns its conversationID if it existed.
    @discardableResult
    public func deleteMessage(accountID: UUID, remoteID: String) throws -> UUID? {
        let selectSQL = "SELECT id, conversation_id FROM messages WHERE account_id = ? AND remote_id = ? LIMIT 1;"
        let selStmt = try prepare(selectSQL)
        defer { sqlite3_finalize(selStmt) }
        sqlite3_bind_text(selStmt, 1, accountID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(selStmt, 2, remoteID, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(selStmt) == SQLITE_ROW,
              let idStr = colText(selStmt, 0),
              let msgID = UUID(uuidString: idStr),
              let convStr = colText(selStmt, 1),
              let convID = UUID(uuidString: convStr) else {
            return nil
        }
        try deleteMessage(id: msgID)
        try refreshConversationPreview(conversationID: convID)
        return convID
    }

    /// Only a caller-confirmed complete server snapshot can infer deletions.
    /// Paginated history, topic lists and native batches are incomplete by default.
    @discardableResult
    public func reconcileMessagesInRange(
        conversationID: UUID,
        keepingRemoteIDs: Set<String>,
        minTimestamp: Date,
        maxTimestamp: Date,
        includeNewerThanMax: Bool = false,
        isCompleteSnapshot: Bool = false
    ) throws -> Int {
        guard isCompleteSnapshot, !keepingRemoteIDs.isEmpty else { return 0 }
        let sql = includeNewerThanMax
            ? "SELECT id, remote_id FROM messages WHERE conversation_id = ? AND timestamp >= ? AND remote_id NOT LIKE 'local-%';"
            : "SELECT id, remote_id FROM messages WHERE conversation_id = ? AND timestamp >= ? AND timestamp <= ? AND remote_id NOT LIKE 'local-%';"

        let selStmt = try prepare(sql)
        defer { sqlite3_finalize(selStmt) }
        sqlite3_bind_text(selStmt, 1, conversationID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(selStmt, 2, minTimestamp.timeIntervalSince1970)
        if !includeNewerThanMax {
            sqlite3_bind_double(selStmt, 3, maxTimestamp.timeIntervalSince1970)
        }

        var idsToDelete: [UUID] = []
        while sqlite3_step(selStmt) == SQLITE_ROW {
            guard let idStr = colText(selStmt, 0),
                  let msgID = UUID(uuidString: idStr),
                  let remoteID = colText(selStmt, 1) else {
                continue
            }
            if !keepingRemoteIDs.contains(remoteID) {
                idsToDelete.append(msgID)
            }
        }

        guard !idsToDelete.isEmpty else { return 0 }
        for msgID in idsToDelete {
            try deleteMessage(id: msgID)
        }
        try refreshConversationPreview(conversationID: conversationID)
        return idsToDelete.count
    }

    /// Attachments of the newest message when it has no text body (media-only message), else empty.
    /// Reads a single row, so it is cheap enough to call from chat list rows.
    public func latestMediaOnlyAttachments(conversationID: UUID) throws -> [MessageAttachment] {
        let stmt = try prepare("SELECT body, attachments_json FROM messages WHERE conversation_id = ? ORDER BY timestamp DESC, rowid DESC LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, conversationID.uuidString, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return [] }
        let body = (colText(stmt, 0) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard body.isEmpty, let json = colText(stmt, 1), json.count > 2 else { return [] }
        return (try? JSONDecoder().decode([MessageAttachment].self, from: Data(json.utf8))) ?? []
    }

    /// Recomputes a conversation's last_message_at and last_message_preview from its newest remaining message.
    public func refreshConversationPreview(conversationID: UUID, allowOlder: Bool = true) throws {
        let selectSQL = "SELECT m.body, m.timestamp, m.attachments_json, m.sender_name, m.is_outgoing, c.is_group FROM messages m JOIN conversations c ON c.id = m.conversation_id WHERE m.conversation_id = ? ORDER BY m.timestamp DESC, m.rowid DESC LIMIT 1;"
        let selStmt = try prepare(selectSQL)
        defer { sqlite3_finalize(selStmt) }
        sqlite3_bind_text(selStmt, 1, conversationID.uuidString, -1, SQLITE_TRANSIENT)

        if sqlite3_step(selStmt) == SQLITE_ROW {
            let body = (colText(selStmt, 0) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let ts = sqlite3_column_double(selStmt, 1)
            let attJSON = colText(selStmt, 2) ?? "[]"
            let attachments = (try? JSONDecoder().decode([MessageAttachment].self, from: Data(attJSON.utf8))) ?? []
            let rawPreview = body.isEmpty
                ? (attachments.first.map { TGSStickerDecoder.attachmentPreviewLabel(filename: $0.filename, mimeType: $0.mimeType) } ?? "")
                : TGSStickerDecoder.humanReadablePreview(body)

            let sender = sqlite3_column_int(selStmt, 4) != 0 ? "You" : (colText(selStmt, 3) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let preview = sqlite3_column_int(selStmt, 5) != 0 && !sender.isEmpty && !rawPreview.isEmpty && !rawPreview.hasPrefix("\(sender):")
                ? "\(sender): \(rawPreview)" : rawPreview
            let updSQL = "UPDATE conversations SET last_message_at = ?, last_message_preview = ? WHERE id = ? AND (? = 1 OR last_message_preview = '' OR last_message_at <= ?);"
            let updStmt = try prepare(updSQL)
            defer { sqlite3_finalize(updStmt) }
            sqlite3_bind_double(updStmt, 1, ts)
            sqlite3_bind_text(updStmt, 2, preview, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(updStmt, 3, conversationID.uuidString, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(updStmt, 4, allowOlder ? 1 : 0)
            sqlite3_bind_double(updStmt, 5, ts)
            if sqlite3_step(updStmt) != SQLITE_DONE {
                throw SQLiteStoreError.stepFailed(lastErrorMessage())
            }
        } else {
            guard allowOlder else { return }
            let updSQL = "UPDATE conversations SET last_message_preview = '' WHERE id = ?;"
            let updStmt = try prepare(updSQL)
            defer { sqlite3_finalize(updStmt) }
            sqlite3_bind_text(updStmt, 1, conversationID.uuidString, -1, SQLITE_TRANSIENT)
            if sqlite3_step(updStmt) != SQLITE_DONE {
                throw SQLiteStoreError.stepFailed(lastErrorMessage())
            }
        }
    }

    /// Upgrades delivery/read status for matching message remoteIDs and returns affected conversation IDs.
    @discardableResult
    public func updateDeliveryStatus(accountID: UUID, remoteIDs: [String], status: MessageDeliveryStatus) throws -> Set<UUID> {
        guard !remoteIDs.isEmpty else { return [] }
        let selectSQL = "SELECT id, conversation_id, delivery_status FROM messages WHERE account_id = ? AND remote_id = ? LIMIT 1;"
        let updateSQL = "UPDATE messages SET delivery_status = ? WHERE id = ?;"

        let selStmt = try prepare(selectSQL)
        defer { sqlite3_finalize(selStmt) }
        let updStmt = try prepare(updateSQL)
        defer { sqlite3_finalize(updStmt) }

        var affectedConversations: Set<UUID> = []
        for remoteID in remoteIDs where !remoteID.isEmpty {
            sqlite3_reset(selStmt)
            sqlite3_clear_bindings(selStmt)
            sqlite3_bind_text(selStmt, 1, accountID.uuidString, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(selStmt, 2, remoteID, -1, SQLITE_TRANSIENT)
            guard sqlite3_step(selStmt) == SQLITE_ROW,
                  let msgID = colText(selStmt, 0),
                  let convStr = colText(selStmt, 1),
                  let convID = UUID(uuidString: convStr) else {
                continue
            }
            let currentRaw = colText(selStmt, 2) ?? "sent"
            let currentStatus = MessageDeliveryStatus(rawValue: currentRaw) ?? .sent
            guard status.rank > currentStatus.rank else { continue }

            sqlite3_reset(updStmt)
            sqlite3_clear_bindings(updStmt)
            sqlite3_bind_text(updStmt, 1, status.rawValue, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(updStmt, 2, msgID, -1, SQLITE_TRANSIENT)
            if sqlite3_step(updStmt) != SQLITE_DONE {
                throw SQLiteStoreError.stepFailed(lastErrorMessage())
            }
            affectedConversations.insert(convID)
        }
        return affectedConversations
    }

    /// Marks outgoing messages (e.g., Telegram) as read when remote numeric ID <= maxNumericMessageID.
    @discardableResult
    public func markOutgoingReadUpTo(accountID: UUID, conversationRemoteID: String, maxNumericMessageID: Int) throws -> UUID? {
        guard maxNumericMessageID > 0 else { return nil }
        let convSQL = "SELECT id FROM conversations WHERE account_id = ? AND remote_id = ? LIMIT 1;"
        let convStmt = try prepare(convSQL)
        defer { sqlite3_finalize(convStmt) }
        sqlite3_bind_text(convStmt, 1, accountID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(convStmt, 2, conversationRemoteID, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(convStmt) == SQLITE_ROW,
              let convStr = colText(convStmt, 0),
              let convID = UUID(uuidString: convStr) else {
            return nil
        }

        let selectSQL = "SELECT id, remote_id FROM messages WHERE conversation_id = ? AND is_outgoing = 1 AND delivery_status != 'read';"
        let selStmt = try prepare(selectSQL)
        defer { sqlite3_finalize(selStmt) }
        sqlite3_bind_text(selStmt, 1, convStr, -1, SQLITE_TRANSIENT)

        var targetIDs: [String] = []
        while sqlite3_step(selStmt) == SQLITE_ROW {
            guard let msgID = colText(selStmt, 0),
                  let remoteID = colText(selStmt, 1) else { continue }
            let trimmed = remoteID.hasPrefix("tg-") ? String(remoteID.dropFirst(3)) : remoteID
            if let num = Int(trimmed), num <= maxNumericMessageID {
                targetIDs.append(msgID)
            }
        }
        guard !targetIDs.isEmpty else { return nil }

        let updSQL = "UPDATE messages SET delivery_status = 'read' WHERE id = ?;"
        let updStmt = try prepare(updSQL)
        defer { sqlite3_finalize(updStmt) }
        for msgID in targetIDs {
            sqlite3_reset(updStmt)
            sqlite3_clear_bindings(updStmt)
            sqlite3_bind_text(updStmt, 1, msgID, -1, SQLITE_TRANSIENT)
            if sqlite3_step(updStmt) != SQLITE_DONE {
                throw SQLiteStoreError.stepFailed(lastErrorMessage())
            }
        }
        return convID
    }

    /// A successful range read replaces that account's snapshot; failures keep the cached agenda.
    public func replaceCalendarEvents(accountID: UUID, interval: DateInterval, events: [CalendarEvent], refreshedAt: Date = Date()) throws {
        guard events.allSatisfy({ $0.accountID == accountID && $0.end >= $0.start }) else {
            throw SQLiteStoreError.stepFailed("Invalid calendar account or event range")
        }
        let encoded = try events.filter { $0.start < interval.end && $0.end >= interval.start }.map {
            ($0, String(decoding: try JSONEncoder().encode($0), as: UTF8.self))
        }
        try Self.executeRaw(db: db, sql: "BEGIN IMMEDIATE TRANSACTION;")
        do {
            let deletion = try prepare("DELETE FROM calendar_events WHERE account_id = ? AND starts_at < ? AND ends_at >= ?;")
            defer { sqlite3_finalize(deletion) }
            sqlite3_bind_text(deletion, 1, accountID.uuidString, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(deletion, 2, interval.end.timeIntervalSince1970)
            sqlite3_bind_double(deletion, 3, interval.start.timeIntervalSince1970)
            guard sqlite3_step(deletion) == SQLITE_DONE else { throw SQLiteStoreError.stepFailed(lastErrorMessage()) }
            let insertion = try prepare("INSERT OR REPLACE INTO calendar_events (id, account_id, starts_at, ends_at, payload) VALUES (?, ?, ?, ?, ?);")
            defer { sqlite3_finalize(insertion) }
            for (event, json) in encoded {
                sqlite3_reset(insertion)
                sqlite3_clear_bindings(insertion)
                sqlite3_bind_text(insertion, 1, event.id, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(insertion, 2, accountID.uuidString, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(insertion, 3, event.start.timeIntervalSince1970)
                sqlite3_bind_double(insertion, 4, event.end.timeIntervalSince1970)
                sqlite3_bind_text(insertion, 5, json, -1, SQLITE_TRANSIENT)
                guard sqlite3_step(insertion) == SQLITE_DONE else { throw SQLiteStoreError.stepFailed(lastErrorMessage()) }
            }
            let sync = try prepare("INSERT INTO calendar_sync_state (account_id, range_start, range_end, refreshed_at) VALUES (?, ?, ?, ?) ON CONFLICT(account_id) DO UPDATE SET range_start = excluded.range_start, range_end = excluded.range_end, refreshed_at = excluded.refreshed_at;")
            defer { sqlite3_finalize(sync) }
            sqlite3_bind_text(sync, 1, accountID.uuidString, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(sync, 2, interval.start.timeIntervalSince1970)
            sqlite3_bind_double(sync, 3, interval.end.timeIntervalSince1970)
            sqlite3_bind_double(sync, 4, refreshedAt.timeIntervalSince1970)
            guard sqlite3_step(sync) == SQLITE_DONE else { throw SQLiteStoreError.stepFailed(lastErrorMessage()) }
            try Self.executeRaw(db: db, sql: "COMMIT;")
        } catch {
            try? Self.executeRaw(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    public func fetchCalendarEvents(interval: DateInterval) throws -> [CalendarEvent] {
        let statement = try prepare("SELECT payload FROM calendar_events WHERE starts_at < ? AND ends_at >= ? ORDER BY starts_at ASC, id ASC;")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, interval.end.timeIntervalSince1970)
        sqlite3_bind_double(statement, 2, interval.start.timeIntervalSince1970)
        var events: [CalendarEvent] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let json = colText(statement, 0) else { continue }
            events.append(try JSONDecoder().decode(CalendarEvent.self, from: Data(json.utf8)))
        }
        return events
    }

    /// Successful empty calendars are cached too. Only a fully covered, recent range is fresh.
    public func calendarCacheIsFresh(accountID: UUID, interval: DateInterval, now: Date = Date(), maxAge: TimeInterval = 300) throws -> Bool {
        let statement = try prepare("SELECT range_start, range_end, refreshed_at FROM calendar_sync_state WHERE account_id = ?;")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, accountID.uuidString, -1, SQLITE_TRANSIENT)
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return false }
        guard result == SQLITE_ROW else { throw SQLiteStoreError.stepFailed(lastErrorMessage()) }
        let age = now.timeIntervalSince1970 - sqlite3_column_double(statement, 2)
        return sqlite3_column_double(statement, 0) <= interval.start.timeIntervalSince1970
            && sqlite3_column_double(statement, 1) >= interval.end.timeIntervalSince1970
            && age >= 0 && age < maxAge
    }

    public func fetchMessages(
        conversationID: UUID,
        limit: Int = 250,
        beforeTimestamp: Date? = nil,
        sinceTimestamp: Date? = nil
    ) throws -> [Message] {
        var conditions = ["conversation_id = ?"]
        if beforeTimestamp != nil { conditions.append("timestamp < ?") }
        if sinceTimestamp != nil { conditions.append("timestamp >= ?") }
        let whereClause = "WHERE " + conditions.joined(separator: " AND ")
        let sql = """
        SELECT id, conversation_id, account_id, provider_id, remote_id,
               sender_id, sender_name, sender_address, body, subject,
               timestamp, is_outgoing, delivery_status, reply_to_message_id, reply_to_sender, reply_to_preview,
               email_message_id, in_reply_to_header, references_json, thread_id, attachments_json, reactions_json, is_pinned, is_edited, mentions_json, translated_body, translated_language, buttons_json
        FROM messages
        \(whereClause)
        ORDER BY timestamp DESC
        LIMIT ?;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, conversationID.uuidString, -1, SQLITE_TRANSIENT)
        var parameter: Int32 = 2
        if let beforeTimestamp {
            sqlite3_bind_double(stmt, parameter, beforeTimestamp.timeIntervalSince1970)
            parameter += 1
        }
        if let sinceTimestamp {
            sqlite3_bind_double(stmt, parameter, sinceTimestamp.timeIntervalSince1970)
            parameter += 1
        }
        sqlite3_bind_int(stmt, parameter, Int32(clamping: limit))

        return Array(decodeMessageRows(stmt).reversed())
    }

    /// One chronological cursor across all joined sources. UUID breaks equal
    /// timestamps so page boundaries never skip messages from another source.
    public func fetchMessages(conversationIDs: [UUID], limit: Int = 250, before: Message? = nil) throws -> [Message] {
        let ids = Array(Set(conversationIDs)).sorted { $0.uuidString < $1.uuidString }
        guard !ids.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        let cursor = before == nil ? "" : " AND (timestamp < ? OR (timestamp = ? AND id < ?))"
        let statement = try prepare("""
        SELECT id, conversation_id, account_id, provider_id, remote_id,
               sender_id, sender_name, sender_address, body, subject,
               timestamp, is_outgoing, delivery_status, reply_to_message_id, reply_to_sender, reply_to_preview,
               email_message_id, in_reply_to_header, references_json, thread_id, attachments_json, reactions_json, is_pinned, is_edited, mentions_json, translated_body, translated_language, buttons_json
        FROM messages WHERE conversation_id IN (\(placeholders))\(cursor)
        ORDER BY timestamp DESC, id DESC LIMIT ?;
        """)
        defer { sqlite3_finalize(statement) }
        var parameter: Int32 = 1
        for id in ids {
            sqlite3_bind_text(statement, parameter, id.uuidString, -1, SQLITE_TRANSIENT)
            parameter += 1
        }
        if let before {
            sqlite3_bind_double(statement, parameter, before.timestamp.timeIntervalSince1970)
            sqlite3_bind_double(statement, parameter + 1, before.timestamp.timeIntervalSince1970)
            sqlite3_bind_text(statement, parameter + 2, before.id.uuidString, -1, SQLITE_TRANSIENT)
            parameter += 3
        }
        sqlite3_bind_int(statement, parameter, Int32(clamping: limit))
        return Array(decodeMessageRows(statement).reversed())
    }

    /// Expand the recent window only on explicit quote navigation. Keeping a
    /// contiguous tail lets regular refreshes preserve the navigated position.
    public func fetchMessagesIncluding(remoteID: String, conversationID: UUID, olderContext: Int = 10) throws -> [Message]? {
        let statement = try prepare("SELECT timestamp FROM messages WHERE conversation_id = ? AND (remote_id = ? OR id = ?) LIMIT 1;")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, conversationID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 2, remoteID, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 3, remoteID, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        let timestamp = Date(timeIntervalSince1970: sqlite3_column_double(statement, 0))
        let tail = try fetchMessages(conversationID: conversationID, limit: -1, sinceTimestamp: timestamp)
        let context = olderContext > 0
            ? try fetchMessages(conversationID: conversationID, limit: olderContext, beforeTimestamp: timestamp) : []
        return context + tail
    }

    /// Full-text search across messages via FTS5, returning matching conversation IDs.
    public func searchConversationIDs(query: String) throws -> Set<UUID> {
        try searchConversationIDs(queries: [query])
    }

    private func buildFTSQuery(from queries: [String]) -> String? {
        let clauses: [String] = queries.compactMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let tokens = trimmed
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map { "\($0)*" }
            guard !tokens.isEmpty else { return nil }
            return tokens.count == 1 ? tokens[0] : "(\(tokens.joined(separator: " ")))"
        }
        var uniqueClauses: [String] = []
        var seen: Set<String> = []
        for clause in clauses where seen.insert(clause).inserted {
            uniqueClauses.append(clause)
        }
        guard !uniqueClauses.isEmpty else { return nil }
        return uniqueClauses.joined(separator: " OR ")
    }

    public func searchConversationIDs(queries: [String]) throws -> Set<UUID> {
        guard let ftsQuery = buildFTSQuery(from: queries) else { return [] }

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

    /// Full-text search across cached messages within the given conversation IDs, ordered newest first.
    public func searchMessages(in conversationIDs: [UUID], queries: [String], limit: Int = 100) throws -> [Message] {
        guard !conversationIDs.isEmpty, limit > 0, let ftsQuery = buildFTSQuery(from: queries) else { return [] }
        let placeholders = Array(repeating: "?", count: conversationIDs.count).joined(separator: ", ")
        let sql = """
        SELECT id, conversation_id, account_id, provider_id, remote_id,
               sender_id, sender_name, sender_address, body, subject,
               timestamp, is_outgoing, delivery_status, reply_to_message_id, reply_to_sender, reply_to_preview,
               email_message_id, in_reply_to_header, references_json, thread_id, attachments_json, reactions_json, is_pinned, is_edited, mentions_json, translated_body, translated_language, buttons_json
        FROM messages
        WHERE conversation_id IN (\(placeholders))
          AND id IN (SELECT message_id FROM messages_fts WHERE messages_fts MATCH ?)
        ORDER BY timestamp DESC
        LIMIT ?;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        for (index, id) in conversationIDs.enumerated() {
            sqlite3_bind_text(stmt, Int32(index + 1), id.uuidString, -1, SQLITE_TRANSIENT)
        }
        sqlite3_bind_text(stmt, Int32(conversationIDs.count + 1), ftsQuery, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, Int32(conversationIDs.count + 2), Int32(limit))
        return decodeMessageRows(stmt)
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

            let statusRaw = colText(stmt, 12) ?? ""
            let isOutgoing = sqlite3_column_int(stmt, 11) != 0
            let deliveryStatus = MessageDeliveryStatus(rawValue: statusRaw) ?? (isOutgoing ? .sent : .read)
            let refsJSON = colText(stmt, 18) ?? "[]"
            let refs = (try? decoder.decode([String].self, from: Data(refsJSON.utf8))) ?? []
            let attJSON = colText(stmt, 20) ?? "[]"
            let attachments = (try? decoder.decode([MessageAttachment].self, from: Data(attJSON.utf8))) ?? []
            let reactJSON = colText(stmt, 21) ?? "[]"
            let reactions = (try? decoder.decode([MessageReaction].self, from: Data(reactJSON.utf8))) ?? []
            let isPinned = sqlite3_column_int(stmt, 22) != 0
            let isEdited = sqlite3_column_int(stmt, 23) != 0
            let mentions = colText(stmt, 24).flatMap { try? decoder.decode([MessageMention].self, from: Data($0.utf8)) }
            let translatedBody = colText(stmt, 25)
            let translatedLanguage = colText(stmt, 26)
            let buttons = colText(stmt, 27).flatMap { try? decoder.decode([[MessageButton]].self, from: Data($0.utf8)) }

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
                isOutgoing: isOutgoing,
                deliveryStatus: deliveryStatus,
                replyToMessageID: colText(stmt, 13),
                replyToSenderName: colText(stmt, 14),
                replyToPreview: colText(stmt, 15),
                emailMessageID: colText(stmt, 16),
                inReplyToHeader: colText(stmt, 17),
                referencesHeader: refs,
                threadID: colText(stmt, 19),
                attachments: attachments,
                reactions: reactions,
                isPinned: isPinned,
                isEdited: isEdited,
                mentions: mentions,
                translatedBody: translatedBody,
                translatedLanguage: translatedLanguage,
                buttons: buttons
            ))
        }
        return results
    }

    /// Removes `localPath` entries from `messages.attachments_json` when they point under `directoryPrefix`
    /// or no longer exist on disk, so UI views immediately know to re-download or show a placeholder.
    public func clearLocalAttachmentPaths(under directoryPrefix: String? = nil) throws {
        let selectStmt = try prepare("SELECT id, attachments_json FROM messages WHERE attachments_json LIKE '%localPath%';")
        defer { sqlite3_finalize(selectStmt) }

        var updates: [(id: String, json: String)] = []
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        let fm = FileManager.default

        while sqlite3_step(selectStmt) == SQLITE_ROW {
            guard let id = colText(selectStmt, 0),
                  let attJSON = colText(selectStmt, 1),
                  let attachments = try? decoder.decode([MessageAttachment].self, from: Data(attJSON.utf8)) else {
                continue
            }
            var changed = false
            let cleaned = attachments.map { att -> MessageAttachment in
                guard let localPath = att.localPath, !localPath.isEmpty else { return att }
                let shouldClear: Bool
                if let prefix = directoryPrefix {
                    shouldClear = localPath.hasPrefix(prefix) || !fm.fileExists(atPath: localPath)
                } else {
                    shouldClear = !fm.fileExists(atPath: localPath)
                }
                if shouldClear {
                    changed = true
                    return MessageAttachment(
                        id: att.id,
                        filename: att.filename,
                        mimeType: att.mimeType,
                        byteSize: att.byteSize,
                        localPath: nil,
                        thumbnailPath: att.thumbnailPath.flatMap { path in
                            if let prefix = directoryPrefix, path.hasPrefix(prefix) { return nil }
                            return fm.fileExists(atPath: path) ? path : nil
                        },
                        remotePayload: att.remotePayload,
                        isRoundVideo: att.isRoundVideo
                    )
                }
                return att
            }
            if changed, let data = try? encoder.encode(cleaned), let newJSON = String(data: data, encoding: .utf8) {
                updates.append((id: id, json: newJSON))
            }
        }

        guard !updates.isEmpty else { return }
        let updateStmt = try prepare("UPDATE messages SET attachments_json = ? WHERE id = ?;")
        defer { sqlite3_finalize(updateStmt) }
        try Self.executeRaw(db: db, sql: "BEGIN TRANSACTION;")
        do {
            for item in updates {
                sqlite3_reset(updateStmt)
                sqlite3_clear_bindings(updateStmt)
                sqlite3_bind_text(updateStmt, 1, item.json, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(updateStmt, 2, item.id, -1, SQLITE_TRANSIENT)
                if sqlite3_step(updateStmt) != SQLITE_DONE {
                    throw SQLiteStoreError.stepFailed(lastErrorMessage())
                }
            }
            try Self.executeRaw(db: db, sql: "COMMIT;")
        } catch {
            try? Self.executeRaw(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    /// Clears all locally cached messages, FTS index, and conversations while preserving configured accounts.
    public func clearMessageCache() throws {
        try Self.executeRaw(db: db, sql: "BEGIN TRANSACTION;")
        do {
            try Self.executeRaw(db: db, sql: "DELETE FROM messages_fts;")
            try Self.executeRaw(db: db, sql: "DELETE FROM messages;")
            try Self.executeRaw(db: db, sql: "DELETE FROM conversations;")
            try Self.executeRaw(db: db, sql: "COMMIT;")
        } catch {
            try? Self.executeRaw(db: db, sql: "ROLLBACK;")
            throw error
        }
        try vacuum()
    }

    /// Reclaims unused space in the SQLite database file and truncates the WAL log.
    public func vacuum() throws {
        try? Self.executeRaw(db: db, sql: "PRAGMA wal_checkpoint(TRUNCATE);")
        try Self.executeRaw(db: db, sql: "VACUUM;")
    }

    /// Returns IDs of conversations whose unread incoming messages contain a mention or quote/reply to the user.
    public func unreadMentionConversationIDs(for accounts: [Account]) throws -> Set<UUID> {
        let accountMap = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        let convSQL = "SELECT id, account_id, unread_count FROM conversations WHERE unread_count > 0;"
        var convStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, convSQL, -1, &convStmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastErrorMessage())
        }
        defer { sqlite3_finalize(convStmt) }

        var unreadConversations: [(id: UUID, accountID: UUID, unreadCount: Int)] = []
        while sqlite3_step(convStmt) == SQLITE_ROW {
            guard let idStr = colText(convStmt, 0), let id = UUID(uuidString: idStr),
                  let accStr = colText(convStmt, 1), let accID = UUID(uuidString: accStr) else { continue }
            let unread = Int(sqlite3_column_int(convStmt, 2))
            if unread > 0 {
                unreadConversations.append((id: id, accountID: accID, unreadCount: unread))
            }
        }
        guard !unreadConversations.isEmpty else { return [] }

        let msgSQL = """
        SELECT m.mentions_json, m.reply_to_message_id, m.reply_to_sender,
               EXISTS (
                   SELECT 1 FROM messages r
                   WHERE r.conversation_id = m.conversation_id
                     AND r.is_outgoing = 1
                     AND m.reply_to_message_id IS NOT NULL
                     AND m.reply_to_message_id != ''
                     AND (r.remote_id = m.reply_to_message_id OR r.id = m.reply_to_message_id)
               ) AS replies_to_me
        FROM messages m
        WHERE m.conversation_id = ? AND m.is_outgoing = 0
        ORDER BY m.timestamp DESC
        LIMIT ?;
        """
        var msgStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, msgSQL, -1, &msgStmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastErrorMessage())
        }
        defer { sqlite3_finalize(msgStmt) }

        let decoder = JSONDecoder()
        var result: Set<UUID> = []
        for entry in unreadConversations {
            let account = accountMap[entry.accountID]
            let selfNames: Set<String> = {
                var set: Set<String> = []
                if let name = account?.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !name.isEmpty {
                    set.insert(name)
                }
                if let ident = account?.accountIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !ident.isEmpty {
                    set.insert(ident)
                }
                return set
            }()
            let selfIDs: Set<String> = {
                var set: Set<String> = []
                if let ident = account?.accountIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !ident.isEmpty {
                    set.insert(ident)
                }
                if let config = account?.config {
                    for key in ["selfID", "userID", "selfMRI", "meID"] {
                        if let val = config[key]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !val.isEmpty {
                            set.insert(val)
                        }
                    }
                }
                return set
            }()

            sqlite3_reset(msgStmt)
            sqlite3_clear_bindings(msgStmt)
            sqlite3_bind_text(msgStmt, 1, entry.id.uuidString, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(msgStmt, 2, Int32(min(entry.unreadCount, 100)))

            var matched = false
            while sqlite3_step(msgStmt) == SQLITE_ROW {
                if sqlite3_column_int(msgStmt, 3) != 0 {
                    matched = true
                    break
                }
                if let replySender = colText(msgStmt, 2)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                   !replySender.isEmpty, selfNames.contains(replySender) {
                    matched = true
                    break
                }
                if let mentionsJSON = colText(msgStmt, 0),
                   let data = mentionsJSON.data(using: .utf8),
                   let mentions = try? decoder.decode([MessageMention].self, from: data) {
                    for mention in mentions {
                        if mention.kind == .everyone {
                            matched = true
                            break
                        }
                        if let pid = mention.participantID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                           !pid.isEmpty, selfIDs.contains(pid) {
                            matched = true
                            break
                        }
                        let dname = mention.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if !dname.isEmpty, selfNames.contains(dname) {
                            matched = true
                            break
                        }
                    }
                    if matched { break }
                }
            }
            if matched {
                result.insert(entry.id)
            }
        }
        return result
    }

    // MARK: - Auto Forward Rules

    public func upsertAutoForwardRule(_ rule: AutoForwardRule) throws {
        let sql = """
        INSERT INTO auto_forward_rules (id, from_account_id, from_provider, from_id, to_account_id, to_provider, to_id, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(from_account_id, from_provider, from_id, to_account_id, to_provider, to_id) DO NOTHING;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, rule.id.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, rule.fromAccountID?.uuidString ?? "", -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, rule.fromProvider.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, rule.fromID, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, rule.toAccountID?.uuidString ?? "", -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 6, rule.toProvider.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 7, rule.toID, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 8, rule.createdAt.timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    public func deleteAutoForwardRule(
        fromAccountID: UUID? = nil,
        fromProvider: ProviderID,
        fromID: String,
        toAccountID: UUID? = nil,
        toProvider: ProviderID,
        toID: String
    ) throws {
        let sql = """
        DELETE FROM auto_forward_rules
        WHERE from_account_id = ? AND from_provider = ? AND from_id = ?
          AND to_account_id = ? AND to_provider = ? AND to_id = ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, fromAccountID?.uuidString ?? "", -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, fromProvider.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, fromID, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, toAccountID?.uuidString ?? "", -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, toProvider.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 6, toID, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    public func deleteAutoForwardRule(id: UUID) throws {
        let sql = "DELETE FROM auto_forward_rules WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id.uuidString, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
    }

    public func fetchAutoForwardRules(fromProvider: ProviderID, fromID: String) throws -> [AutoForwardRule] {
        let sql = """
        SELECT id, from_account_id, from_provider, from_id, to_account_id, to_provider, to_id, created_at
        FROM auto_forward_rules
        WHERE from_provider = ? AND from_id = ?
        ORDER BY created_at ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, fromProvider.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, fromID, -1, SQLITE_TRANSIENT)
        return readAutoForwardRules(stmt)
    }

    public func fetchAllAutoForwardRules() throws -> [AutoForwardRule] {
        let sql = """
        SELECT id, from_account_id, from_provider, from_id, to_account_id, to_provider, to_id, created_at
        FROM auto_forward_rules
        ORDER BY created_at ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        return readAutoForwardRules(stmt)
    }

    private func readAutoForwardRules(_ stmt: OpaquePointer?) -> [AutoForwardRule] {
        var rules: [AutoForwardRule] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = colText(stmt, 0),
                  let id = UUID(uuidString: idStr),
                  let fromProviderStr = colText(stmt, 2),
                  let fromID = colText(stmt, 3),
                  let toProviderStr = colText(stmt, 5),
                  let toID = colText(stmt, 6) else {
                continue
            }
            let fromAccountID = colText(stmt, 1).flatMap { $0.isEmpty ? nil : UUID(uuidString: $0) }
            let toAccountID = colText(stmt, 4).flatMap { $0.isEmpty ? nil : UUID(uuidString: $0) }
            let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7))
            rules.append(AutoForwardRule(
                id: id,
                fromAccountID: fromAccountID,
                fromProvider: ProviderID(rawValue: fromProviderStr),
                fromID: fromID,
                toAccountID: toAccountID,
                toProvider: ProviderID(rawValue: toProviderStr),
                toID: toID,
                createdAt: createdAt
            ))
        }
        return rules
    }

    public func fetchForwardLogs(messageID: UUID) throws -> Set<String> {
        let sql = "SELECT forward_logs FROM messages WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, messageID.uuidString, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let json = colText(stmt, 0),
              let data = json.data(using: .utf8),
              let arr = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(arr)
    }

    public func appendForwardLog(messageID: UUID, targetKey: String) throws {
        var logs = try fetchForwardLogs(messageID: messageID)
        guard logs.insert(targetKey).inserted else { return }
        let sorted = logs.sorted()
        let data = try JSONEncoder().encode(sorted)
        let json = String(data: data, encoding: .utf8) ?? "[]"
        let sql = "UPDATE messages SET forward_logs = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteStoreError.prepareFailed(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, json, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, messageID.uuidString, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteStoreError.stepFailed(lastErrorMessage())
        }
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
