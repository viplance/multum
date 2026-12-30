import Foundation
import Observation
import OSLog
import MultumCore
import MultumProviders

private let protocolLogger = Logger(subsystem: "enotix.MultumChat", category: "NativeProtocols")

@MainActor
@Observable
public final class NativeProtocolManager {
    public private(set) var qrCodePayloadByAccount: [UUID: String] = [:]
    public private(set) var needsPasswordHintByAccount: [UUID: String] = [:]
    public private(set) var authStatusByAccount: [UUID: String] = [:]
    public private(set) var connectedIdentifierByAccount: [UUID: String] = [:]
    public private(set) var authErrorByAccount: [UUID: String] = [:]
    public private(set) var isConnectedByAccount: [UUID: Bool] = [:]

    public var onConversationUpdate: (@MainActor (NativeConversationUpdate) -> Void)?
    public var onMessagesReceived: (@MainActor (UUID, ProviderID, [NativeMessagePayload]) -> Void)?
    public var onReactionReceived: (@MainActor (UUID, NativeReactionPayload) -> Void)?
    public var onMessageReactionsReplaced: (@MainActor (UUID, String, String, [NativeReactionPayload]) -> Void)?
    public var onMessageDeleted: (@MainActor (UUID, String, String) -> Void)?
    public var onReceiptReceived: (@MainActor (UUID, NativeReceiptPayload) -> Void)?
    public var onOutboxRead: (@MainActor (UUID, String, Int) -> Void)?
    public var onInboxRead: (@MainActor (UUID, String, Int) -> Void)?
    public var onArchiveStateChanged: (@MainActor (UUID, String, Bool) -> Void)?
    public var onPinStateChanged: (@MainActor (UUID, String, Bool) -> Void)?
    public var onPresenceChanged: (@MainActor (UUID, String, UserPresence) -> Void)?
    public var onAccountIdentifierDetected: (@MainActor (UUID, String) -> Void)?
    public var onSyncStatusChange: (@MainActor (UUID, Bool, String?) -> Void)?
    public var onConnectionStateChange: (@MainActor (UUID, Bool) -> Void)?
    public var onIncomingCall: (@MainActor (UUID, ProviderID, String, String, String, Bool) -> Void)?
    public var onCallReady: (@MainActor (UUID, TelegramCallReadyPayload) -> Void)?
    public var onCallSignalingData: (@MainActor (UUID, String, String) -> Void)?
    public var onCallEnded: (@MainActor (UUID, String, String) -> Void)?

    private var restoredMessageRequests: [String: Date] = [:]
    private var whatsappSessions: [UUID: WhatsAppNativeSession] = [:]
    private var telegramSessions: [UUID: TelegramNativeSession] = [:]
    private var whatsAppSyncTimers: [UUID: Task<Void, Never>] = [:]

    private static let telegramAPIIDKey = "multum.telegram.apiID"
    private static let telegramAPIHashKey = "multum.telegram.apiHash"

    public init() {}

    public var savedTelegramAPIID: Int {
        UserDefaults.standard.integer(forKey: Self.telegramAPIIDKey)
    }

    public var savedTelegramAPIHash: String {
        UserDefaults.standard.string(forKey: Self.telegramAPIHashKey) ?? ""
    }

    public var hasSavedTelegramAPICredentials: Bool {
        savedTelegramAPIID > 0 && !savedTelegramAPIHash.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func saveTelegramAPICredentials(apiID: Int, apiHash: String) {
        UserDefaults.standard.set(apiID, forKey: Self.telegramAPIIDKey)
        UserDefaults.standard.set(apiHash.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.telegramAPIHashKey)
    }

    public func hasSavedSession(for accountID: UUID, providerID: ProviderID) -> Bool {
        switch providerID {
        case .whatsapp:
            return FileManager.default.fileExists(atPath: whatsAppDBPath(for: accountID))
        case .telegram:
            return FileManager.default.fileExists(atPath: telegramSessionPath(for: accountID))
        default:
            return false
        }
    }

    public func startAuthSession(accountID: UUID, providerID: ProviderID) {
        disconnect(accountID: accountID)
        authErrorByAccount.removeValue(forKey: accountID)
        qrCodePayloadByAccount.removeValue(forKey: accountID)
        needsPasswordHintByAccount.removeValue(forKey: accountID)
        connectedIdentifierByAccount.removeValue(forKey: accountID)

        switch providerID {
        case .whatsapp:
            let base = whatsAppDBPath(for: accountID)
            for suffix in ["", "-shm", "-wal"] {
                try? FileManager.default.removeItem(atPath: base + suffix)
            }
            startWhatsAppSession(accountID: accountID, forAuth: true)
        case .telegram:
            try? FileManager.default.removeItem(atPath: telegramSessionPath(for: accountID))
            startTelegramSession(accountID: accountID, forAuth: true)
        default:
            authErrorByAccount[accountID] = "Native protocol session is not available for \(providerID.rawValue)."
        }
    }

    public func connect(account: Account) {
        switch account.providerID {
        case .whatsapp:
            guard hasSavedSession(for: account.id, providerID: .whatsapp) else {
                let errMsg = "WhatsApp native link required. Open Settings -> QR icon for \(account.displayName)."
                authErrorByAccount[account.id] = errMsg
                onSyncStatusChange?(account.id, false, errMsg)
                return
            }
            if let existing = whatsappSessions[account.id], existing.isLoggedIn {
                isConnectedByAccount[account.id] = true
                markWhatsAppSyncActivity(accountID: account.id, idleSeconds: 3.5)
                return
            }
            startWhatsAppSession(accountID: account.id, forAuth: false)

        case .telegram:
            guard hasSavedSession(for: account.id, providerID: .telegram), hasSavedTelegramAPICredentials else {
                let errMsg = "Telegram native link required. Open Settings -> QR icon for \(account.displayName)."
                authErrorByAccount[account.id] = errMsg
                onSyncStatusChange?(account.id, false, errMsg)
                return
            }
            if let existing = telegramSessions[account.id], existing.isConnected {
                isConnectedByAccount[account.id] = true
                syncTelegramDialogs(accountID: account.id, session: existing)
                return
            }
            startTelegramSession(accountID: account.id, forAuth: false)

        default:
            break
        }
    }

    public func submitTelegramPassword(_ password: String, accountID: UUID) {
        guard let session = telegramSessions[accountID] else { return }
        needsPasswordHintByAccount.removeValue(forKey: accountID)
        authStatusByAccount[accountID] = "Verifying 2FA password..."
        session.submitPassword(password)
    }

    public func syncConversations(account: Account) {
        switch account.providerID {
        case .whatsapp:
            connect(account: account)
        case .telegram:
            if let existing = telegramSessions[account.id], existing.isConnected {
                syncTelegramDialogs(accountID: account.id, session: existing)
            } else {
                connect(account: account)
            }
        default:
            break
        }
    }

    /// Reloads native history without logging out or deleting protocol credentials.
    public func refreshHistory(account: Account, conversations: [Conversation], anchors: [UUID: Message]) async throws {
        switch account.providerID {
        case .telegram:
            guard let session = telegramSessions[account.id], session.isConnected else {
                throw ProviderError.networkFailure("Connect the account before refreshing history.")
            }
            try await Task.detached(priority: .userInitiated) {
                try session.syncDialogs(limit: 100)
                for conversation in conversations where !conversation.hasSubchats && !conversation.isArchived {
                    do {
                        try session.fetchHistory(chatRemoteID: conversation.remoteID, offsetMessageID: 0, limit: 100)
                    } catch {
                        let desc = error.localizedDescription
                        if desc.contains("PEER_ID_INVALID")
                            || desc.contains("CHANNEL_INVALID")
                            || desc.contains("CHANNEL_PRIVATE")
                            || desc.contains("CHAT_ID_INVALID")
                            || desc.contains("USER_ID_INVALID")
                            || desc.contains("unknown Telegram peer") {
                            protocolLogger.warning("Skipping Telegram history refresh for \(conversation.remoteID, privacy: .public): \(desc, privacy: .public)")
                            continue
                        }
                        throw error
                    }
                }
            }.value
        case .whatsapp:
            guard let session = whatsappSessions[account.id], session.isLoggedIn else {
                throw ProviderError.networkFailure("Connect the account before refreshing history.")
            }
            markWhatsAppSyncActivity(accountID: account.id, idleSeconds: 5)
            try await Task.detached(priority: .userInitiated) {
                for conversation in conversations {
                    guard let anchor = anchors[conversation.id] else { continue }
                    try session.requestOlderHistory(
                        chatRemoteID: conversation.remoteID, oldestMessageID: anchor.remoteID,
                        oldestSenderID: anchor.senderID, oldestIsFromMe: anchor.isOutgoing,
                        oldestTimestamp: anchor.timestamp, count: 100
                    )
                }
            }.value
        default:
            throw ProviderError.unsupportedCapability("Native history refresh is unavailable.")
        }
    }

    /// Older versions stored location placeholders without their original payload.
    public func restoreIncompleteMessages(account: Account, conversation: Conversation, messages: [Message]) {
        guard let session = whatsappSessions[account.id], session.isLoggedIn else { return }
        for message in messages.suffix(50) where message.attachments.isEmpty && message.body.hasPrefix("📍 ") {
            let key = account.id.uuidString + ":" + conversation.remoteID + ":" + message.remoteID
            if let last = restoredMessageRequests[key], Date().timeIntervalSince(last) < 300 { continue }
            restoredMessageRequests[key] = Date()
            Task.detached(priority: .utility) {
                do {
                    try session.requestMessage(chatRemoteID: conversation.remoteID, senderID: message.senderID, messageRemoteID: message.remoteID)
                    protocolLogger.info("Native message content restoration requested")
                } catch {
                    protocolLogger.warning("Native message content restoration failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    public func refreshReactions(account: Account, conversation: Conversation, messages: [Message]) async {
        guard account.providerID == .telegram,
              let session = telegramSessions[account.id], session.isConnected else { return }
        // Include messages whose reaction was removed or first added on another
        // device; the local snapshot may not have any reactions yet.
        let remoteIDs = messages.map(\.remoteID)
        guard !remoteIDs.isEmpty else { return }
        let remoteID = conversation.remoteID
        await Task.detached(priority: .utility) {
            do {
                try session.refreshReactions(chatRemoteID: remoteID, messageRemoteIDs: remoteIDs)
                protocolLogger.debug("Telegram reactions refreshed for \(remoteIDs.count) visible messages")
            } catch {
                protocolLogger.debug("Telegram reaction refresh failed: \(error.localizedDescription, privacy: .public)")
            }
        }.value
    }

    private var historyRequests: [String: Task<Void, Error>] = [:]

    public func syncMessages(account: Account, conversation: Conversation) {
        Task {
            do { try await refreshMessages(account: account, conversation: conversation) }
            catch { protocolLogger.error("Native history refresh failed: \(error.localizedDescription, privacy: .public)") }
        }
    }

    public func refreshMessages(account: Account, conversation: Conversation) async throws {
        let key = account.id.uuidString + ":" + conversation.remoteID
        if let pending = historyRequests[key] {
            protocolLogger.info("Telegram refreshMessages awaiting pending request for \(conversation.remoteID, privacy: .public)")
            return try await pending.value
        }
        // WhatsApp delivers recent messages through its live receiver. History
        // requests there require an existing message anchor, not a latest-page API.
        guard account.providerID == .telegram else { return }
        guard let session = telegramSessions[account.id], session.isConnected else {
            protocolLogger.warning("Telegram refreshMessages aborted: not connected for \(conversation.remoteID, privacy: .public)")
            throw ProviderError.networkFailure("Telegram is not connected yet. Retry opening the chat after connecting.")
        }
        onSyncStatusChange?(account.id, true, nil)
        let remoteID = conversation.remoteID
        protocolLogger.info("Telegram refreshMessages starting fetchHistory for \(remoteID, privacy: .public)")
        let request = Task.detached(priority: .userInitiated) {
            try session.fetchHistory(chatRemoteID: remoteID, offsetMessageID: 0, limit: 50)
        }
        historyRequests[key] = request
        defer {
            historyRequests.removeValue(forKey: key)
            onSyncStatusChange?(account.id, false, nil)
        }
        try await request.value
        protocolLogger.info("Telegram refreshMessages completed fetchHistory for \(remoteID, privacy: .public)")
    }

    public func syncSubchats(account: Account, parentConversation: Conversation) async {
        guard account.providerID == .telegram,
              let session = telegramSessions[account.id],
              session.isConnected else {
            return
        }
        onSyncStatusChange?(account.id, true, nil)
        let remoteID = parentConversation.remoteID
        do {
            try await Task.detached(priority: .userInitiated) {
                try session.syncForumTopics(chatRemoteID: remoteID, limit: 100)
            }.value
            onSyncStatusChange?(account.id, false, nil)
        } catch {
            protocolLogger.error("Telegram syncForumTopics failed: \(error.localizedDescription, privacy: .public)")
            onSyncStatusChange?(account.id, false, error.localizedDescription)
        }
    }

    public enum OlderHistoryResult { case completed, requested, unavailable }

    /// User-driven history has its own high-priority task, independent of inbox jobs.
    public func loadOlderMessages(account: Account, conversation: Conversation, oldestMessage: Message?) async throws -> OlderHistoryResult {
        switch account.providerID {
        case .telegram:
            guard let session = telegramSessions[account.id], session.isConnected else {
                throw ProviderError.networkFailure("Telegram session is not connected yet.")
            }
            guard let oldestMessage,
                  let offsetID = Int(oldestMessage.remoteID.replacingOccurrences(of: "tg-", with: "")),
                  offsetID > 0 else { return .unavailable }
            let remoteID = conversation.remoteID
            try await Task.detached(priority: .userInitiated) {
                try session.fetchHistory(chatRemoteID: remoteID, offsetMessageID: offsetID, limit: 50)
            }.value
            return .completed
        case .whatsapp:
            guard let session = whatsappSessions[account.id], session.isLoggedIn, let oldestMessage else {
                throw ProviderError.networkFailure("WhatsApp session is not connected yet.")
            }
            let remoteID = conversation.remoteID
            try await Task.detached(priority: .userInitiated) {
                try session.requestOlderHistory(chatRemoteID: remoteID,
                    oldestMessageID: oldestMessage.remoteID, oldestSenderID: oldestMessage.senderID,
                    oldestIsFromMe: oldestMessage.isOutgoing, oldestTimestamp: oldestMessage.timestamp, count: 50)
            }.value
            return .requested
        default:
            return .unavailable
        }
    }

    public func sendMessage(
        account: Account,
        conversation: Conversation,
        body: String,
        replyTo: Message?
    ) async throws -> String? {
        switch account.providerID {
        case .whatsapp:
            guard let session = whatsappSessions[account.id], session.isLoggedIn else {
                throw ProviderError.networkFailure("WhatsApp native session is not connected.")
            }
            let remoteID = conversation.remoteID
            let replyID = replyTo?.remoteID
            return try await Task.detached(priority: .userInitiated) {
                try session.sendTextMessage(chatRemoteID: remoteID, body: body, replyToID: replyID)
            }.value

        case .telegram:
            guard let session = telegramSessions[account.id], session.isConnected else {
                throw ProviderError.networkFailure("Telegram native session is not connected.")
            }
            let remoteID = conversation.remoteID
            let replyInt: Int = {
                guard let raw = replyTo?.remoteID else { return 0 }
                let trimmed = raw.hasPrefix("tg-") ? String(raw.dropFirst(3)) : raw
                return Int(trimmed) ?? 0
            }()
            let sentID = try await Task.detached(priority: .userInitiated) {
                try session.sendTextMessage(chatRemoteID: remoteID, body: body, replyToMessageID: replyInt)
            }.value
            return sentID > 0 ? "tg-\(sentID)" : nil

        default:
            return nil
        }
    }

    public func sendAttachment(
        account: Account,
        conversation: Conversation,
        fileURL: URL,
        filename: String,
        mimeType: String,
        caption: String,
        replyTo: Message?
    ) async throws -> String? {
        switch account.providerID {
        case .whatsapp:
            guard let session = whatsappSessions[account.id], session.isLoggedIn else {
                throw ProviderError.networkFailure("WhatsApp native session is not connected.")
            }
            let remoteID = conversation.remoteID
            let replyID = replyTo?.remoteID
            let filePath = fileURL.path
            return try await Task.detached(priority: .userInitiated) {
                try session.sendMediaMessage(
                    chatRemoteID: remoteID,
                    filePath: filePath,
                    filename: filename,
                    mimeType: mimeType,
                    caption: caption,
                    replyToID: replyID
                )
            }.value

        case .telegram:
            guard let session = telegramSessions[account.id], session.isConnected else {
                throw ProviderError.networkFailure("Telegram native session is not connected.")
            }
            let remoteID = conversation.remoteID
            let filePath = fileURL.path
            let replyInt: Int = {
                guard let raw = replyTo?.remoteID else { return 0 }
                let trimmed = raw.hasPrefix("tg-") ? String(raw.dropFirst(3)) : raw
                return Int(trimmed) ?? 0
            }()
            let sentID = try await Task.detached(priority: .userInitiated) {
                try session.sendMediaMessage(
                    chatRemoteID: remoteID,
                    filePath: filePath,
                    filename: filename,
                    mimeType: mimeType,
                    caption: caption,
                    replyToMessageID: replyInt
                )
            }.value
            return sentID > 0 ? "tg-\(sentID)" : nil

        default:
            return nil
        }
    }

    public func downloadAttachment(
        account: Account,
        messageRemoteID: String,
        attachment: MessageAttachment
    ) async throws -> String {
        guard let payload = attachment.remotePayload, !payload.isEmpty else {
            throw ProviderError.networkFailure("Missing remote media metadata for \(attachment.filename).")
        }
        switch account.providerID {
        case .whatsapp:
            guard let session = whatsappSessions[account.id], session.isLoggedIn else {
                throw ProviderError.networkFailure("WhatsApp session is not connected yet.")
            }
            let filename = attachment.filename
            return try await Task.detached(priority: .userInitiated) {
                try session.downloadMedia(messageRemoteID: messageRemoteID, filename: filename, remotePayload: payload)
            }.value

        case .telegram:
            guard let session = telegramSessions[account.id], session.isConnected else {
                protocolLogger.warning("Telegram downloadAttachment skipped: not connected msg=\(messageRemoteID, privacy: .public)")
                throw ProviderError.networkFailure("Telegram session is not connected yet.")
            }
            let filename = attachment.filename
            protocolLogger.info("Telegram downloadMedia start msg=\(messageRemoteID, privacy: .public) file=\(filename, privacy: .public)")
            do {
                let path = try await Task.detached(priority: .userInitiated) {
                    try session.downloadMedia(messageRemoteID: messageRemoteID, filename: filename, remotePayload: payload)
                }.value
                protocolLogger.info("Telegram downloadMedia ok msg=\(messageRemoteID, privacy: .public) file=\(filename, privacy: .public) path=\(path, privacy: .public)")
                return path
            } catch {
                protocolLogger.error("Telegram downloadMedia failed msg=\(messageRemoteID, privacy: .public) file=\(filename, privacy: .public): \(error.localizedDescription, privacy: .public)")
                throw error
            }

        default:
            throw ProviderError.networkFailure("On-demand media download is not available for \(account.providerID.rawValue).")
        }
    }

    private var telegramStickersCache: [UUID: [TelegramNativeSession.StickerItem]] = [:]
    private var telegramStickerPathCache: [String: String] = [:]

    public func downloadTelegramSticker(
        account: Account,
        sticker: TelegramNativeSession.StickerItem
    ) async throws -> String {
        if let cached = telegramStickerPathCache[sticker.id],
           FileManager.default.fileExists(atPath: cached) {
            return cached
        }
        guard let session = telegramSessions[account.id], session.isConnected else {
            throw ProviderError.networkFailure("Telegram session is not connected yet.")
        }
        let path = try await Task.detached(priority: .utility) {
            try session.downloadSticker(sticker)
        }.value
        telegramStickerPathCache[sticker.id] = path
        return path
    }

    public func listTelegramStickers(account: Account) async throws -> [TelegramNativeSession.StickerItem] {
        if let cached = telegramStickersCache[account.id], !cached.isEmpty {
            return cached
        }
        guard let session = telegramSessions[account.id], session.isConnected else {
            throw ProviderError.networkFailure("Telegram session is not connected yet.")
        }
        let items = try await Task.detached(priority: .userInitiated) {
            try session.listRecentStickers()
        }.value
        telegramStickersCache[account.id] = items
        return items
    }

    public func sendTelegramSticker(
        account: Account,
        conversation: Conversation,
        sticker: TelegramNativeSession.StickerItem
    ) async throws -> Int {
        guard let session = telegramSessions[account.id], session.isConnected else {
            throw ProviderError.networkFailure("Telegram session is not connected yet.")
        }
        let remoteID = conversation.remoteID
        return try await Task.detached(priority: .userInitiated) {
            try session.sendSticker(chatRemoteID: remoteID, sticker: sticker)
        }.value
    }

    public func pressTelegramCallbackButton(
        account: Account,
        conversation: Conversation,
        message: Message,
        dataBase64: String
    ) async throws -> TelegramNativeSession.BotCallbackAnswer {
        guard let session = telegramSessions[account.id], session.isConnected else {
            throw ProviderError.networkFailure("Telegram session is not connected yet.")
        }
        let chatRemoteID = conversation.remoteID
        let messageRemoteID = message.remoteID
        return try await Task.detached(priority: .userInitiated) {
            try session.pressCallbackButton(
                chatRemoteID: chatRemoteID,
                messageRemoteID: messageRemoteID,
                dataBase64: dataBase64
            )
        }.value
    }

    public func requestTelegramWebView(
        account: Account,
        conversation: Conversation,
        url: String = ""
    ) async throws -> TelegramNativeSession.WebViewSession {
        guard let session = telegramSessions[account.id], session.isConnected else {
            throw ProviderError.networkFailure("Telegram session is not connected yet.")
        }
        let chatRemoteID = conversation.remoteID
        return try await Task.detached(priority: .userInitiated) {
            try session.requestWebView(chatRemoteID: chatRemoteID, url: url)
        }.value
    }

    public func getTelegramBotMenuButton(
        account: Account,
        conversation: Conversation
    ) async throws -> TelegramNativeSession.BotMenuButton? {
        guard let session = telegramSessions[account.id], session.isConnected else {
            return nil
        }
        let chatRemoteID = conversation.remoteID
        return try await Task.detached(priority: .utility) {
            try session.getBotMenuButton(chatRemoteID: chatRemoteID)
        }.value
    }

    public func sendReaction(
        account: Account,
        conversation: Conversation,
        message: Message,
        emoji: String
    ) async throws {
        switch account.providerID {
        case .whatsapp:
            guard let session = whatsappSessions[account.id], session.isLoggedIn else {
                throw ProviderError.networkFailure("WhatsApp session is not connected yet.")
            }
            let chatRemoteID = conversation.remoteID
            let targetID = message.remoteID
            let targetSenderID = message.senderID
            let targetIsFromMe = message.isOutgoing
            try await Task.detached(priority: .userInitiated) {
                try session.sendReaction(
                    chatRemoteID: chatRemoteID,
                    targetMessageID: targetID,
                    targetSenderID: targetSenderID,
                    targetIsFromMe: targetIsFromMe,
                    emoji: emoji
                )
            }.value

        case .telegram:
            guard let session = telegramSessions[account.id], session.isConnected else {
                throw ProviderError.networkFailure("Telegram session is not connected yet.")
            }
            let chatRemoteID = conversation.remoteID
            let targetID = message.remoteID
            try await Task.detached(priority: .userInitiated) {
                try session.sendReaction(
                    chatRemoteID: chatRemoteID,
                    messageRemoteID: targetID,
                    emoji: emoji
                )
            }.value

        default:
            throw ProviderError.networkFailure("Sending reactions is not supported yet for \(account.providerID.rawValue).")
        }
    }

    public func editMessage(
        account: Account,
        conversation: Conversation,
        message: Message,
        newBody: String
    ) async throws {
        guard !message.remoteID.isEmpty, !message.remoteID.hasPrefix("local-") else {
            throw ProviderError.networkFailure("Message has not been sent yet.")
        }
        switch account.providerID {
        case .whatsapp:
            guard let session = whatsappSessions[account.id], session.isLoggedIn else {
                throw ProviderError.networkFailure("WhatsApp session is not connected yet.")
            }
            let chatRemoteID = conversation.remoteID
            let targetID = message.remoteID
            try await Task.detached(priority: .userInitiated) {
                try session.editMessage(
                    chatRemoteID: chatRemoteID,
                    targetMessageID: targetID,
                    newBody: newBody
                )
            }.value

        case .telegram:
            guard let session = telegramSessions[account.id], session.isConnected else {
                throw ProviderError.networkFailure("Telegram session is not connected yet.")
            }
            let chatRemoteID = conversation.remoteID
            let targetID = message.remoteID
            try await Task.detached(priority: .userInitiated) {
                try session.editMessage(
                    chatRemoteID: chatRemoteID,
                    messageRemoteID: targetID,
                    newBody: newBody
                )
            }.value

        default:
            throw ProviderError.unsupportedCapability("Message editing is not supported by \(account.providerID.rawValue).")
        }
    }

    public func deleteMessage(
        account: Account,
        conversation: Conversation,
        message: Message
    ) async throws {
        try await deleteMessages(account: account, conversation: conversation, messages: [message])
    }

    public func deleteMessages(
        account: Account,
        conversation: Conversation,
        messages: [Message]
    ) async throws {
        let serverMessages = messages.filter {
            !$0.remoteID.isEmpty && !$0.remoteID.hasPrefix("local-")
        }
        guard !serverMessages.isEmpty else { return }

        switch account.providerID {
        case .whatsapp:
            guard let session = whatsappSessions[account.id], session.isLoggedIn else {
                throw ProviderError.networkFailure("WhatsApp session is not connected yet.")
            }
            let chatRemoteID = conversation.remoteID
            let targets = serverMessages.map { (id: $0.remoteID, senderID: $0.senderID, isFromMe: $0.isOutgoing) }
            try await Task.detached(priority: .userInitiated) {
                for target in targets {
                    try session.revokeMessage(
                        chatRemoteID: chatRemoteID,
                        targetMessageID: target.id,
                        targetSenderID: target.senderID,
                        targetIsFromMe: target.isFromMe
                    )
                }
            }.value

        case .telegram:
            guard let session = telegramSessions[account.id], session.isConnected else {
                throw ProviderError.networkFailure("Telegram session is not connected yet.")
            }
            let chatRemoteID = conversation.remoteID
            let remoteIDs = serverMessages.map(\.remoteID)
            try await Task.detached(priority: .userInitiated) {
                try session.deleteMessages(chatRemoteID: chatRemoteID, messageRemoteIDs: remoteIDs, revoke: true)
            }.value

        default:
            break
        }
    }

    public func pinMessage(
        account: Account,
        conversation: Conversation,
        message: Message,
        pinned: Bool
    ) async throws {
        guard !message.remoteID.isEmpty, !message.remoteID.hasPrefix("local-") else { return }

        switch account.providerID {
        case .whatsapp:
            guard let session = whatsappSessions[account.id], session.isLoggedIn else {
                throw ProviderError.networkFailure("WhatsApp session is not connected yet.")
            }
            let chatRemoteID = conversation.remoteID
            let targetID = message.remoteID
            let targetSenderID = message.senderID
            let targetIsFromMe = message.isOutgoing
            try await Task.detached(priority: .userInitiated) {
                try session.pinMessage(
                    chatRemoteID: chatRemoteID,
                    targetMessageID: targetID,
                    targetSenderID: targetSenderID,
                    targetIsFromMe: targetIsFromMe,
                    pinned: pinned
                )
            }.value

        case .telegram:
            guard let session = telegramSessions[account.id], session.isConnected else {
                throw ProviderError.networkFailure("Telegram session is not connected yet.")
            }
            let chatRemoteID = conversation.remoteID
            let targetID = message.remoteID
            try await Task.detached(priority: .userInitiated) {
                try session.pinMessage(chatRemoteID: chatRemoteID, messageRemoteID: targetID, pinned: pinned)
            }.value

        default:
            break
        }
    }

    public func telegramParticipants(
        account: Account,
        chatRemoteID: String
    ) async throws -> [ContactInformation] {
        guard let session = telegramSessions[account.id], session.isConnected else {
            throw ProviderError.networkFailure("Telegram session is not connected yet.")
        }
        return try await Task.detached(priority: .userInitiated) {
            try session.getChatParticipants(chatRemoteID: chatRemoteID)
        }.value
    }

    public func whatsappParticipants(
        account: Account,
        chatRemoteID: String
    ) async throws -> [ContactInformation] {
        guard let session = whatsappSessions[account.id], session.isLoggedIn else {
            throw ProviderError.networkFailure("WhatsApp session is not connected yet.")
        }
        return try await Task.detached(priority: .userInitiated) {
            try session.getGroupParticipants(chatRemoteID: chatRemoteID)
        }.value
    }

    public func markConversationRead(
        account: Account,
        conversation: Conversation,
        messages: [Message]
    ) {
        switch account.providerID {
        case .whatsapp:
            guard let session = whatsappSessions[account.id], session.isLoggedIn else { return }
            let incoming = messages.filter { !$0.isOutgoing }
            let ids = Array(incoming.suffix(20).map(\.remoteID))
            guard !ids.isEmpty else { return }
            let chatRemoteID = conversation.remoteID
            let senderID = conversation.isGroup ? (incoming.last?.senderID ?? "") : ""
            Task.detached(priority: .utility) {
                try? session.markRead(chatRemoteID: chatRemoteID, messageIDs: ids, senderID: senderID)
            }

        case .telegram:
            guard let session = telegramSessions[account.id], session.isConnected else { return }
            let maxID = messages.compactMap { msg -> Int? in
                let raw = msg.remoteID.hasPrefix("tg-") ? String(msg.remoteID.dropFirst(3)) : msg.remoteID
                return Int(raw)
            }.max() ?? 0
            let chatRemoteID = conversation.remoteID
            Task.detached(priority: .utility) {
                try? session.markRead(chatRemoteID: chatRemoteID, maxMessageID: maxID)
            }

        default:
            break
        }
    }

    public func setConversationArchived(
        account: Account,
        conversation: Conversation,
        archived: Bool
    ) async throws {
        switch account.providerID {
        case .whatsapp:
            guard let session = whatsappSessions[account.id], session.isLoggedIn else {
                throw ProviderError.networkFailure("WhatsApp session is not connected yet.")
            }
            let chatRemoteID = conversation.remoteID
            try await Task.detached(priority: .userInitiated) {
                try session.setArchived(chatRemoteID: chatRemoteID, archived: archived)
            }.value

        case .telegram:
            guard let session = telegramSessions[account.id], session.isConnected else {
                throw ProviderError.networkFailure("Telegram session is not connected yet.")
            }
            let chatRemoteID = conversation.remoteID
            try await Task.detached(priority: .userInitiated) {
                try session.setArchived(chatRemoteID: chatRemoteID, archived: archived)
            }.value

        default:
            break
        }
    }

    public func setConversationPinned(
        account: Account,
        conversation: Conversation,
        pinned: Bool
    ) async throws {
        switch account.providerID {
        case .whatsapp:
            guard let session = whatsappSessions[account.id], session.isLoggedIn else {
                throw ProviderError.networkFailure("WhatsApp session is not connected yet.")
            }
            let chatRemoteID = conversation.remoteID
            try await Task.detached(priority: .userInitiated) {
                try session.setPinned(chatRemoteID: chatRemoteID, pinned: pinned)
            }.value

        case .telegram:
            guard let session = telegramSessions[account.id], session.isConnected else {
                throw ProviderError.networkFailure("Telegram session is not connected yet.")
            }
            let chatRemoteID = conversation.remoteID
            try await Task.detached(priority: .userInitiated) {
                try session.setPinned(chatRemoteID: chatRemoteID, pinned: pinned)
            }.value

        default:
            break
        }
    }

    public func startCall(
        account: Account,
        conversation: Conversation,
        mediaKind: CallMediaKind
    ) async throws -> String? {
        switch account.providerID {
        case .telegram:
            guard let session = telegramSessions[account.id], session.isConnected else {
                throw ProviderError.networkFailure("Telegram native session is not connected.")
            }
            let chatRemoteID = conversation.remoteID
            let isVideo = (mediaKind == .video)
            return try await Task.detached(priority: .userInitiated) {
                try session.startCall(chatRemoteID: chatRemoteID, isVideo: isVideo)
            }.value
        default:
            return nil
        }
    }

    public func acceptCall(session: CallSession) async {
        guard session.providerID == .telegram,
              let callID = session.remoteCallID, !callID.isEmpty,
              let tgSession = telegramSessions[session.accountID], tgSession.isConnected else { return }
        await Task.detached(priority: .userInitiated) {
            try? tgSession.acceptCall(callID: callID)
        }.value
    }

    public func sendCallSignalingData(accountID: UUID, callID: String, dataBase64: String) {
        guard let tgSession = telegramSessions[accountID], tgSession.isConnected else { return }
        Task.detached(priority: .userInitiated) {
            try? tgSession.sendSignalingData(callID: callID, dataBase64: dataBase64)
        }
    }

    public func endOrDeclineCall(session: CallSession) async {
        guard let callID = session.remoteCallID, !callID.isEmpty else { return }
        switch session.providerID {
        case .telegram:
            guard let tgSession = telegramSessions[session.accountID], tgSession.isConnected else { return }
            await Task.detached(priority: .userInitiated) {
                try? tgSession.discardCall(callID: callID)
            }.value
        case .whatsapp:
            guard let waSession = whatsappSessions[session.accountID], waSession.isLoggedIn,
                  let peerID = session.peerRemoteID, !peerID.isEmpty else { return }
            await Task.detached(priority: .userInitiated) {
                try? waSession.rejectCall(chatRemoteID: peerID, callID: callID)
            }.value
        default:
            break
        }
    }

    public func disconnect(accountID: UUID) {
        whatsAppSyncTimers.removeValue(forKey: accountID)?.cancel()
        onSyncStatusChange?(accountID, false, nil)
        whatsappSessions.removeValue(forKey: accountID)?.stop()
        telegramSessions.removeValue(forKey: accountID)?.stop()
        isConnectedByAccount.removeValue(forKey: accountID)
        qrCodePayloadByAccount.removeValue(forKey: accountID)
        needsPasswordHintByAccount.removeValue(forKey: accountID)
    }

    public func logout(accountID: UUID) {
        whatsAppSyncTimers.removeValue(forKey: accountID)?.cancel()
        onSyncStatusChange?(accountID, false, nil)
        if let wa = whatsappSessions.removeValue(forKey: accountID) {
            Task.detached { try? wa.logout() }
        }
        if let tg = telegramSessions.removeValue(forKey: accountID) {
            Task.detached { try? tg.logout() }
        }
        try? FileManager.default.removeItem(atPath: whatsAppDBPath(for: accountID))
        try? FileManager.default.removeItem(atPath: telegramSessionPath(for: accountID))
        isConnectedByAccount.removeValue(forKey: accountID)
        qrCodePayloadByAccount.removeValue(forKey: accountID)
        needsPasswordHintByAccount.removeValue(forKey: accountID)
        connectedIdentifierByAccount.removeValue(forKey: accountID)
    }

    // MARK: - Private Session Builders

    private func markWhatsAppSyncActivity(accountID: UUID, idleSeconds: Double) {
        onSyncStatusChange?(accountID, true, nil)
        whatsAppSyncTimers[accountID]?.cancel()
        whatsAppSyncTimers[accountID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(idleSeconds))
            guard !Task.isCancelled, let self else { return }
            self.whatsAppSyncTimers.removeValue(forKey: accountID)
            self.onSyncStatusChange?(accountID, false, nil)
        }
    }

    private func startWhatsAppSession(accountID: UUID, forAuth: Bool) {
        whatsappSessions.removeValue(forKey: accountID)?.stop()
        authStatusByAccount[accountID] = forAuth ? "Connecting to WhatsApp servers..." : "Reconnecting WhatsApp..."
        if !forAuth {
            markWhatsAppSyncActivity(accountID: accountID, idleSeconds: 12.0)
        }

        let callbacks = WhatsAppNativeCallbacks(
            onQRCode: { [weak self] id, qr in
                Task { @MainActor in
                    guard let self else { return }
                    self.qrCodePayloadByAccount[id] = qr
                    self.authStatusByAccount[id] = "Scan QR code with WhatsApp on your phone"
                }
            },
            onConnected: { [weak self] id, phone, pushName in
                Task { @MainActor in
                    guard let self else { return }
                    self.isConnectedByAccount[id] = true
                    self.qrCodePayloadByAccount.removeValue(forKey: id)
                    self.authErrorByAccount.removeValue(forKey: id)
                    let resolved = !phone.isEmpty ? phone : pushName
                    if !resolved.isEmpty {
                        self.connectedIdentifierByAccount[id] = resolved
                        self.onAccountIdentifierDetected?(id, resolved)
                    } else {
                        self.connectedIdentifierByAccount[id] = "WhatsApp"
                    }
                    self.authStatusByAccount[id] = "Connected"
                    self.onConnectionStateChange?(id, true)
                    if !forAuth || self.whatsAppSyncTimers[id] != nil {
                        self.markWhatsAppSyncActivity(accountID: id, idleSeconds: 4.0)
                    }
                    protocolLogger.info("WhatsApp connected for \(id.uuidString, privacy: .public)")
                }
            },
            onDisconnected: { [weak self] id, reason in
                Task { @MainActor in
                    guard let self else { return }
                    self.isConnectedByAccount[id] = false
                    self.authStatusByAccount[id] = reason
                    self.whatsAppSyncTimers.removeValue(forKey: id)?.cancel()
                    self.onConnectionStateChange?(id, false)
                    self.onSyncStatusChange?(id, false, nil)
                    protocolLogger.warning("WhatsApp disconnected (\(id.uuidString, privacy: .public)): \(reason, privacy: .public)")
                }
            },
            onConversation: { [weak self] conv in
                Task { @MainActor in
                    guard let self else { return }
                    if self.whatsAppSyncTimers[conv.accountID] != nil {
                        self.markWhatsAppSyncActivity(accountID: conv.accountID, idleSeconds: 2.5)
                    }
                    self.onConversationUpdate?(conv)
                }
            },
            onMessages: { [weak self] id, payloads in
                Task { @MainActor in
                    guard let self else { return }
                    if self.whatsAppSyncTimers[id] != nil {
                        self.markWhatsAppSyncActivity(accountID: id, idleSeconds: 2.5)
                    }
                    self.onMessagesReceived?(id, .whatsapp, payloads)
                }
            },
            onReaction: { [weak self] id, reaction in
                Task { @MainActor in
                    self?.onReactionReceived?(id, reaction)
                }
            },
            onMessageDeleted: { [weak self] id, chatRemoteID, messageRemoteID in
                Task { @MainActor in
                    self?.onMessageDeleted?(id, chatRemoteID, messageRemoteID)
                }
            },
            onReceipt: { [weak self] id, receipt in
                Task { @MainActor in
                    self?.onReceiptReceived?(id, receipt)
                }
            },
            onArchiveState: { [weak self] id, chatRemoteID, archived in
                Task { @MainActor in
                    self?.onArchiveStateChanged?(id, chatRemoteID, archived)
                }
            },
            onPinState: { [weak self] id, chatRemoteID, pinned in
                Task { @MainActor in
                    self?.onPinStateChanged?(id, chatRemoteID, pinned)
                }
            },
            onPresence: { [weak self] id, chatRemoteID, presence in
                Task { @MainActor in
                    self?.onPresenceChanged?(id, chatRemoteID, presence)
                }
            },
            onIncomingCall: { [weak self] id, chatRemoteID, peerName, callID, isVideo in
                Task { @MainActor in
                    self?.onIncomingCall?(id, .whatsapp, chatRemoteID, peerName, callID, isVideo)
                }
            },
            onCallEnded: { [weak self] id, callID in
                Task { @MainActor in
                    self?.onCallEnded?(id, callID, "ended")
                }
            }
        )

        do {
            let session = try WhatsAppNativeSession(
                accountID: accountID,
                dbPath: whatsAppDBPath(for: accountID),
                mediaDirectoryPath: attachmentsDirPath(),
                callbacks: callbacks
            )
            whatsappSessions[accountID] = session
            try session.start()
        } catch {
            whatsAppSyncTimers.removeValue(forKey: accountID)?.cancel()
            authErrorByAccount[accountID] = error.localizedDescription
            authStatusByAccount[accountID] = "Failed to start WhatsApp"
            onSyncStatusChange?(accountID, false, error.localizedDescription)
            protocolLogger.error("WhatsApp start failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func startTelegramSession(accountID: UUID, forAuth: Bool) {
        guard hasSavedTelegramAPICredentials else {
            let errMsg = "Telegram API ID and API Hash are required."
            authErrorByAccount[accountID] = errMsg
            onSyncStatusChange?(accountID, false, errMsg)
            return
        }
        telegramSessions.removeValue(forKey: accountID)?.stop()
        authStatusByAccount[accountID] = forAuth ? "Connecting to Telegram MTProto..." : "Reconnecting Telegram..."
        if !forAuth {
            onSyncStatusChange?(accountID, true, nil)
        }

        let callbacks = TelegramNativeCallbacks(
            onQRCode: { [weak self] id, loginURL in
                Task { @MainActor in
                    guard let self else { return }
                    self.qrCodePayloadByAccount[id] = loginURL
                    self.needsPasswordHintByAccount.removeValue(forKey: id)
                    self.authStatusByAccount[id] = "Scan QR code in Telegram -> Settings -> Devices"
                }
            },
            onNeedPassword: { [weak self] id, hint in
                Task { @MainActor in
                    guard let self else { return }
                    self.qrCodePayloadByAccount.removeValue(forKey: id)
                    self.needsPasswordHintByAccount[id] = hint
                    self.authStatusByAccount[id] = "Two-Step Verification password required"
                }
            },
            onConnected: { [weak self] id, identifier, displayName in
                Task { @MainActor in
                    guard let self else { return }
                    self.isConnectedByAccount[id] = true
                    self.qrCodePayloadByAccount.removeValue(forKey: id)
                    self.needsPasswordHintByAccount.removeValue(forKey: id)
                    self.authErrorByAccount.removeValue(forKey: id)
                    let resolved = !identifier.isEmpty ? identifier : displayName
                    self.connectedIdentifierByAccount[id] = resolved.isEmpty ? "Telegram" : resolved
                    if !resolved.isEmpty {
                        self.onAccountIdentifierDetected?(id, resolved)
                    }
                    self.authStatusByAccount[id] = "Connected"
                    self.onConnectionStateChange?(id, true)
                    if !forAuth, let activeSession = self.telegramSessions[id] {
                        self.syncTelegramDialogs(accountID: id, session: activeSession)
                    }
                    protocolLogger.info("Telegram MTProto connected for \(id.uuidString, privacy: .public)")
                }
            },
            onDisconnected: { [weak self] id, reason in
                Task { @MainActor in
                    guard let self else { return }
                    self.isConnectedByAccount[id] = false
                    self.authErrorByAccount[id] = reason
                    self.authStatusByAccount[id] = "Disconnected: \(reason)"
                    self.onConnectionStateChange?(id, false)
                    self.onSyncStatusChange?(id, false, reason)
                    protocolLogger.warning("Telegram disconnected (\(id.uuidString, privacy: .public)): \(reason, privacy: .public)")
                }
            },
            onConversation: { [weak self] conv in
                Task { @MainActor in
                    self?.onConversationUpdate?(conv)
                }
            },
            onMessages: { [weak self] id, payloads in
                Task { @MainActor in
                    self?.onMessagesReceived?(id, .telegram, payloads)
                }
            },
            onOutboxRead: { [weak self] id, chatRemoteID, maxMessageID in
                Task { @MainActor in
                    self?.onOutboxRead?(id, chatRemoteID, maxMessageID)
                }
            },
            onInboxRead: { [weak self] id, chatRemoteID, unreadCount in
                Task { @MainActor in
                    self?.onInboxRead?(id, chatRemoteID, unreadCount)
                }
            },
            onMessageReactions: { [weak self] id, chatRemoteID, messageRemoteID, reactions in
                Task { @MainActor in
                    self?.onMessageReactionsReplaced?(id, chatRemoteID, messageRemoteID, reactions)
                }
            },
            onArchiveState: { [weak self] id, chatRemoteID, archived in
                Task { @MainActor in
                    self?.onArchiveStateChanged?(id, chatRemoteID, archived)
                }
            },
            onPresence: { [weak self] id, chatRemoteID, presence in
                Task { @MainActor in
                    self?.onPresenceChanged?(id, chatRemoteID, presence)
                }
            },
            onIncomingCall: { [weak self] id, chatRemoteID, peerName, callID, isVideo in
                Task { @MainActor in
                    self?.onIncomingCall?(id, .telegram, chatRemoteID, peerName, callID, isVideo)
                }
            },
            onCallReady: { [weak self] id, payload in
                Task { @MainActor in
                    self?.onCallReady?(id, payload)
                }
            },
            onCallSignalingData: { [weak self] id, callID, dataBase64 in
                Task { @MainActor in
                    self?.onCallSignalingData?(id, callID, dataBase64)
                }
            },
            onCallEnded: { [weak self] id, callID, reason in
                Task { @MainActor in
                    self?.onCallEnded?(id, callID, reason)
                }
            }
        )

        do {
            let session = try TelegramNativeSession(
                accountID: accountID,
                apiID: savedTelegramAPIID,
                apiHash: savedTelegramAPIHash,
                sessionPath: telegramSessionPath(for: accountID),
                mediaDirectoryPath: attachmentsDirPath(),
                callbacks: callbacks
            )
            telegramSessions[accountID] = session
            try session.start()
        } catch {
            authErrorByAccount[accountID] = error.localizedDescription
            authStatusByAccount[accountID] = "Failed to start Telegram"
            onSyncStatusChange?(accountID, false, error.localizedDescription)
            protocolLogger.error("Telegram start failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func syncTelegramDialogs(accountID: UUID, session: TelegramNativeSession) {
        onSyncStatusChange?(accountID, true, nil)
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try session.syncDialogs(limit: 60)
                await MainActor.run {
                    self?.onSyncStatusChange?(accountID, false, nil)
                }
            } catch {
                protocolLogger.error("Telegram syncDialogs failed: \(error.localizedDescription, privacy: .public)")
                await MainActor.run {
                    self?.onSyncStatusChange?(accountID, false, error.localizedDescription)
                }
            }
        }
    }

    private func appSupportBase() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }

    private func whatsAppDBPath(for accountID: UUID) -> String {
        appSupportBase()
            .appendingPathComponent("MultumChat/WhatsMeow/\(accountID.uuidString).db")
            .path
    }

    private func telegramSessionPath(for accountID: UUID) -> String {
        appSupportBase()
            .appendingPathComponent("MultumChat/Telegram/\(accountID.uuidString).session.json")
            .path
    }

    private func attachmentsDirPath() -> String {
        appSupportBase()
            .appendingPathComponent("MultumChat/Attachments", isDirectory: true)
            .path
    }
}
