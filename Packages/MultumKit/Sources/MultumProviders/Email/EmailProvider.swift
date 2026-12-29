import Foundation
import CryptoKit
import UniformTypeIdentifiers
import MultumCore

/// Direct local email: IMAP/SMTP or official OAuth mail APIs.
///
/// Groups conversations by normalized sender address (`EmailThreadingEngine.canonicalSenderKey`)
/// and preserves RFC 5322 `Message-ID`, `In-Reply-To`, and `References` headers so emails
/// within each sender's conversation are linked into reply trees.
public struct EmailProvider: MessengerProvider, AccountHistoryRefreshPreparing, AuthoritativeUnreadCountProviding {
    public let descriptor = ProviderDescriptor(
        id: .email,
        displayName: "Email",
        shortName: "EM",
        brandColorHex: "#3B82F6",
        sfSymbolName: "envelope.fill",
        authStrategy: .imapSMTP,
        authFields: [
            AuthFieldDescriptor(key: "email", label: "Email Address", placeholder: "you@example.com", isSecret: false, isRequired: true, isPrimaryIdentifier: true),
            AuthFieldDescriptor(key: "imapHost", label: "IMAP Host", placeholder: "imap.gmail.com", isSecret: false, isRequired: true),
            AuthFieldDescriptor(key: "imapPort", label: "IMAP TLS Port", placeholder: "993", isSecret: false, isRequired: false, defaultValue: "993"),
            AuthFieldDescriptor(key: "smtpHost", label: "SMTP Host", placeholder: "smtp.gmail.com", isSecret: false, isRequired: true),
            AuthFieldDescriptor(key: "smtpPort", label: "SMTP TLS Port", placeholder: "465", isSecret: false, isRequired: false, defaultValue: "465"),
            AuthFieldDescriptor(key: "password", label: "App Password", placeholder: "••••••••••••", isSecret: true, isRequired: true)
        ],
        capabilities: [.directMessages, .emailThreading, .attachments],
        unofficialProtocolNote: nil,
        webLoginURL: nil,
        accountLabelPlaceholder: "Account Label (e.g. Work Email)",
        identifierFieldLabel: "Email Address (e.g. you@example.com)",
        attachmentLimits: ProviderAttachmentLimits(
            maxFileSizeBytes: 25_000_000,
            maxImageSizeBytes: 25_000_000,
            maxFilesPerBatch: 10,
            maxBatchTotalBytes: 25_000_000
        )
    )

    private let oauth: EmailOAuthAPI
    public init(keychain: KeychainStore? = nil) {
        oauth = EmailOAuthAPI(google: OAuthSession(configuration: .google, keychain: keychain),
                              microsoft: OAuthSession(configuration: .microsoftMail, keychain: keychain))
    }

    public func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        if let service = EmailOAuthAPI.service(account) {
            let session = service == "google" ? oauth.google : oauth.microsoft
            let current = try await session.credentials(account: account, supplied: credentials)
            let identity = try await EmailOAuthAPI.identity(service: service, token: current.secrets["accessToken"] ?? "")
            guard identity.lowercased() == account.accountIdentifier.lowercased() else {
                throw ProviderError.authenticationFailed("The authorized mailbox does not match this account. Sign in again.")
            }
            return AuthResult(isAuthenticated: true, accountIdentifier: identity, updatedSecrets: current.secrets)
        }
        let email = account.config["email"] ?? account.accountIdentifier
        let imapHost = account.config["imapHost"] ?? ""
        let imapPort = UInt16(account.config["imapPort"] ?? "993") ?? 993
        let password = credentials.secrets["password"] ?? ""

        guard !email.isEmpty, !imapHost.isEmpty, !password.isEmpty else {
            throw ProviderError.missingCredentials("Email, IMAP host, and app password are required.")
        }

        let client = IMAPClient(host: imapHost, port: imapPort)
        try await client.verifyCredentials(username: email, password: password)
        return AuthResult(isAuthenticated: true, accountIdentifier: email, updatedSecrets: credentials.secrets)
    }

    public func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        let envelopes = try await fetchEnvelopes(account: account, credentials: credentials)
        let grouped = Dictionary(grouping: envelopes, by: \.senderAddress)

        return grouped.map { senderAddress, items in
            let latest = items.max(by: { $0.date < $1.date })
            let displayName = items.first?.senderName ?? senderAddress
            let distinctSubjects = Set(items.map { EmailThreadingEngine.normalizedSubject($0.subject) }).count
            return Conversation(
                accountID: account.id,
                providerID: .email,
                remoteID: "sender:\(senderAddress)",
                title: displayName,
                subtitle: "\(senderAddress) · \(distinctSubjects) thread\(distinctSubjects == 1 ? "" : "s")",
                senderAddress: senderAddress,
                isGroup: false,
                participantNames: [displayName, account.accountIdentifier],
                unreadCount: items.filter(\.isUnread).count,
                lastMessageAt: latest?.date ?? Date(),
                lastMessagePreview: latest?.bodyText.prefix(100).description ?? "",
                avatarURL: Self.gravatarURL(for: senderAddress)
            )
        }
    }

    public func prepareForHistoryRefresh(account: Account) async {
        await EmailInboxCache.shared.invalidate(accountID: account.id)
    }

    public func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] {
        let envelopes = try await fetchEnvelopes(account: account, credentials: credentials)
        let targetSender = EmailThreadingEngine.canonicalSenderKey(from: conversation.senderAddress ?? conversation.remoteID.replacingOccurrences(of: "sender:", with: ""))
        return envelopes
            .filter { $0.senderAddress == targetSender }
            .map { env in
                Message(
                    conversationID: conversation.id,
                    accountID: account.id,
                    providerID: .email,
                    remoteID: "imap-\(env.uid)",
                    senderID: env.senderAddress,
                    senderName: env.senderName,
                    senderAddress: env.senderAddress,
                    body: env.bodyText,
                    subject: env.subject,
                    timestamp: env.date,
                    isOutgoing: false,
                    emailMessageID: env.messageID,
                    inReplyToHeader: env.inReplyTo,
                    referencesHeader: env.references
                )
            }
    }

    public func sendMessage(
        account: Account,
        conversation: Conversation,
        body: String,
        replyTo: Message?,
        subject: String?,
        credentials: AccountCredentials
    ) async throws -> Message {
        let email = account.config["email"] ?? account.accountIdentifier
        let smtpHost = account.config["smtpHost"] ?? ""
        let smtpPort = UInt16(account.config["smtpPort"] ?? "465") ?? 465
        let password = credentials.secrets["password"] ?? ""

        let generatedMsgID = "<\(UUID().uuidString.lowercased())@multum.local>"
        let effectiveSubject: String
        if let subject, !subject.isEmpty {
            effectiveSubject = subject
        } else if let replySubject = replyTo?.subject, !replySubject.isEmpty {
            effectiveSubject = replySubject.lowercased().hasPrefix("re:") ? replySubject : "Re: \(replySubject)"
        } else {
            effectiveSubject = "Message from \(account.displayName)"
        }

        let recipient = conversation.senderAddress ?? conversation.remoteID.replacingOccurrences(of: "sender:", with: "")
        let refs = (replyTo?.referencesHeader ?? []) + (replyTo?.emailMessageID.map { [$0] } ?? [])

        if EmailOAuthAPI.service(account) != nil, !account.isDemo {
            try await oauth.send(account: account, credentials: credentials, to: recipient, subject: effectiveSubject,
                                 body: body, messageID: generatedMsgID, inReplyTo: replyTo?.emailMessageID, references: refs)
        } else if !smtpHost.isEmpty && !password.isEmpty && !account.isDemo {
            let smtp = SMTPClient(host: smtpHost, port: smtpPort)
            try await smtp.sendEmail(
                username: email,
                password: password,
                from: email,
                to: recipient,
                subject: effectiveSubject,
                body: body,
                messageID: generatedMsgID,
                inReplyTo: replyTo?.emailMessageID,
                references: refs
            )
        }

        return Message(
            conversationID: conversation.id,
            accountID: account.id,
            providerID: .email,
            remoteID: "sent-\(UUID().uuidString)",
            senderID: email,
            senderName: "You",
            senderAddress: recipient,
            body: body,
            subject: effectiveSubject,
            timestamp: Date(),
            isOutgoing: true,
            replyToMessageID: replyTo?.remoteID,
            emailMessageID: generatedMsgID,
            inReplyToHeader: replyTo?.emailMessageID,
            referencesHeader: refs
        )
    }

    public func sendAttachment(
        account: Account,
        conversation: Conversation,
        fileURL: URL,
        caption: String,
        replyTo: Message?,
        subject: String?,
        credentials: AccountCredentials
    ) async throws -> Message {
        let email = account.config["email"] ?? account.accountIdentifier
        let smtpHost = account.config["smtpHost"] ?? ""
        let smtpPort = UInt16(account.config["smtpPort"] ?? "465") ?? 465
        let password = credentials.secrets["password"] ?? ""

        let data = (try? Data(contentsOf: fileURL)) ?? Data()
        let filename = fileURL.lastPathComponent.isEmpty ? "Attachment" : fileURL.lastPathComponent
        let mimeType = UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let effectiveSubject: String
        if let subject, !subject.isEmpty {
            effectiveSubject = subject
        } else if let replySubject = replyTo?.subject, !replySubject.isEmpty {
            effectiveSubject = replySubject.lowercased().hasPrefix("re:") ? replySubject : "Re: \(replySubject)"
        } else {
            effectiveSubject = "Attachment: \(filename)"
        }

        let generatedMsgID = "<\(UUID().uuidString.lowercased())@multum.local>"
        let recipient = conversation.senderAddress ?? conversation.remoteID.replacingOccurrences(of: "sender:", with: "")
        let refs = (replyTo?.referencesHeader ?? []) + (replyTo?.emailMessageID.map { [$0] } ?? [])

        if EmailOAuthAPI.service(account) != nil, !account.isDemo {
            try await oauth.send(account: account, credentials: credentials, to: recipient, subject: effectiveSubject,
                                 body: caption, messageID: generatedMsgID, inReplyTo: replyTo?.emailMessageID, references: refs,
                                 attachments: [(filename: filename, mimeType: mimeType, data: data)])
        } else if !smtpHost.isEmpty && !password.isEmpty && !account.isDemo {
            let smtp = SMTPClient(host: smtpHost, port: smtpPort)
            try await smtp.sendEmail(
                username: email,
                password: password,
                from: email,
                to: recipient,
                subject: effectiveSubject,
                body: caption,
                messageID: generatedMsgID,
                inReplyTo: replyTo?.emailMessageID,
                references: refs,
                attachments: [(filename: filename, mimeType: mimeType, data: data)]
            )
        }

        let attachment = MessageAttachment(
            filename: filename,
            mimeType: mimeType,
            byteSize: Int64(data.count),
            localPath: fileURL.path
        )
        return Message(
            conversationID: conversation.id,
            accountID: account.id,
            providerID: .email,
            remoteID: "sent-\(UUID().uuidString)",
            senderID: email,
            senderName: "You",
            senderAddress: recipient,
            body: caption,
            subject: effectiveSubject,
            timestamp: Date(),
            isOutgoing: true,
            replyToMessageID: replyTo?.remoteID,
            emailMessageID: generatedMsgID,
            inReplyToHeader: replyTo?.emailMessageID,
            referencesHeader: refs,
            attachments: [attachment]
        )
    }

    public func initiateCall(account: Account, conversation: Conversation, mediaKind: CallMediaKind, credentials: AccountCredentials) async throws -> CallSession {
        throw ProviderError.unsupportedCapability("Email accounts do not support live calls.")
    }

    public func markConversationRead(
        account: Account,
        conversation: Conversation,
        messages: [Message],
        credentials: AccountCredentials
    ) async throws {
        guard !account.isDemo else { return }
        if EmailOAuthAPI.service(account) != nil {
            try await oauth.markRead(account: account, credentials: credentials, messages: messages)
            await EmailInboxCache.shared.markSeen(accountID: account.id, uids: Set(messages.map { $0.remoteID.replacingOccurrences(of: "imap-", with: "", options: .anchored) }))
            return
        }
        let email = account.config["email"] ?? account.accountIdentifier
        let imapHost = account.config["imapHost"] ?? ""
        let imapPort = UInt16(account.config["imapPort"] ?? "993") ?? 993
        let password = credentials.secrets["password"] ?? ""
        guard !imapHost.isEmpty, !password.isEmpty else {
            throw ProviderError.missingCredentials("IMAP host and app password are required to update read status.")
        }

        let uids = messages.compactMap { msg -> String? in
            guard msg.remoteID.hasPrefix("imap-") else { return nil }
            let uid = String(msg.remoteID.dropFirst(5))
            return uid.allSatisfy(\.isNumber) ? uid : nil
        }
        guard !uids.isEmpty else { return }
        let imap = IMAPClient(host: imapHost, port: imapPort)
        try await imap.markMessagesSeen(username: email, password: password, uids: uids)
        await EmailInboxCache.shared.markSeen(accountID: account.id, uids: Set(uids))
    }

    public func deleteMessages(
        account: Account,
        conversation: Conversation,
        messages: [Message],
        credentials: AccountCredentials
    ) async throws {
        guard !account.isDemo else { return }
        if EmailOAuthAPI.service(account) != nil {
            try await oauth.deleteMessages(account: account, credentials: credentials, messages: messages)
            await EmailInboxCache.shared.invalidate(accountID: account.id)
            return
        }
        let email = account.config["email"] ?? account.accountIdentifier
        let imapHost = account.config["imapHost"] ?? ""
        let imapPort = UInt16(account.config["imapPort"] ?? "993") ?? 993
        let password = credentials.secrets["password"] ?? ""
        guard !imapHost.isEmpty, !password.isEmpty else {
            throw ProviderError.missingCredentials("IMAP host and app password are required to delete messages.")
        }
        let uids = messages.compactMap { msg -> String? in
            guard msg.remoteID.hasPrefix("imap-") else { return nil }
            let uid = String(msg.remoteID.dropFirst(5))
            return uid.allSatisfy(\.isNumber) ? uid : nil
        }
        guard !uids.isEmpty else { return }
        let imap = IMAPClient(host: imapHost, port: imapPort)
        try await imap.deleteMessages(username: email, password: password, uids: uids)
        await EmailInboxCache.shared.invalidate(accountID: account.id)
    }

    public func disconnect(account: Account) async {}

    private static func gravatarURL(for email: String) -> String? {
        let normalized = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized.contains("@") else { return nil }
        let digest = Insecure.MD5.hash(data: Data(normalized.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "https://www.gravatar.com/avatar/\(hex)?d=404&s=80"
    }

    private func fetchEnvelopes(account: Account, credentials: AccountCredentials) async throws -> [ParsedEmailEnvelope] {
        if let service = EmailOAuthAPI.service(account) {
            if service == "google" {
                return try await EmailInboxCache.shared.fetchGoogleOAuth(
                    accountID: account.id,
                    checkChanges: { startHistoryID in
                        try await oauth.googleHasHistoryChanges(account: account, credentials: credentials, startHistoryID: startHistoryID)
                    },
                    fetchHistoryID: {
                        try await oauth.googleProfileHistoryID(account: account, credentials: credentials)
                    },
                    load: {
                        try await oauth.inbox(account: account, credentials: credentials)
                    }
                )
            }
            return try await EmailInboxCache.shared.fetchOAuth(accountID: account.id) {
                try await oauth.inbox(account: account, credentials: credentials)
            }
        }
        let email = account.config["email"] ?? account.accountIdentifier
        let imapHost = account.config["imapHost"] ?? ""
        let imapPort = UInt16(account.config["imapPort"] ?? "993") ?? 993
        let password = credentials.secrets["password"] ?? ""
        guard !imapHost.isEmpty, !password.isEmpty else { return [] }
        return try await EmailInboxCache.shared.fetchRecentInbox(
            accountID: account.id,
            host: imapHost,
            port: imapPort,
            username: email,
            password: password
        )
    }
}

actor EmailInboxCache {
    static let shared = EmailInboxCache()

    private struct Entry {
        let fetchedAt: Date
        let envelopes: [ParsedEmailEnvelope]
    }

    private var entries: [UUID: Entry] = [:]
    private var historyIDs: [UUID: String] = [:]
    private var inFlight: [UUID: (id: UUID, generation: Int, task: Task<[ParsedEmailEnvelope], Error>)] = [:]
    private var readGeneration: [UUID: Int] = [:]
    private var recentlyRead: [UUID: Set<String>] = [:]

    func markSeen(accountID: UUID, uids: Set<String>) {
        readGeneration[accountID, default: 0] += 1
        recentlyRead[accountID, default: []].formUnion(uids)
        if let entry = entries[accountID] {
            let envelopes = entry.envelopes.map { envelope in
                var updated = envelope
                if uids.contains(updated.uid) { updated.isUnread = false }
                return updated
            }
            entries[accountID] = Entry(fetchedAt: entry.fetchedAt, envelopes: envelopes)
        }
    }

    private func reconcile(_ envelopes: [ParsedEmailEnvelope], accountID: UUID, generation: Int) -> [ParsedEmailEnvelope] {
        guard generation != readGeneration[accountID, default: 0] else { return envelopes }
        return envelopes.map { envelope in
            var updated = envelope
            if recentlyRead[accountID, default: []].contains(updated.uid) { updated.isUnread = false }
            return updated
        }
    }
    func invalidate(accountID: UUID) {
        entries.removeValue(forKey: accountID)
        historyIDs.removeValue(forKey: accountID)
    }
    private let ttl: TimeInterval = 12

    func fetchGoogleOAuth(
        accountID: UUID,
        checkChanges: @escaping @Sendable (String) async throws -> (hasChanges: Bool, latestHistoryID: String?),
        fetchHistoryID: @escaping @Sendable () async throws -> String?,
        load: @escaping @Sendable () async throws -> [ParsedEmailEnvelope]
    ) async throws -> [ParsedEmailEnvelope] {
        if let cached = entries[accountID] {
            if Date().timeIntervalSince(cached.fetchedAt) < ttl {
                return cached.envelopes
            }
            if let startID = historyIDs[accountID],
               let status = try? await checkChanges(startID) {
                if let latest = status.latestHistoryID {
                    historyIDs[accountID] = latest
                } else {
                    historyIDs.removeValue(forKey: accountID)
                }
                if !status.hasChanges {
                    entries[accountID] = Entry(fetchedAt: Date(), envelopes: cached.envelopes)
                    return cached.envelopes
                }
            }
        }
        let envelopes = try await fetchOAuth(accountID: accountID, load: load)
        if let newID = try? await fetchHistoryID() {
            historyIDs[accountID] = newID
        }
        return envelopes
    }
    func fetchOAuth(accountID: UUID, load: @escaping @Sendable () async throws -> [ParsedEmailEnvelope]) async throws -> [ParsedEmailEnvelope] {
        if let cached = entries[accountID], Date().timeIntervalSince(cached.fetchedAt) < ttl { return cached.envelopes }
        let flight: (id: UUID, generation: Int, task: Task<[ParsedEmailEnvelope], Error>)
        if let existing = inFlight[accountID] {
            flight = existing
        } else {
            flight = (UUID(), readGeneration[accountID, default: 0], Task { try await load() })
            inFlight[accountID] = flight
        }
        defer { if inFlight[accountID]?.id == flight.id { inFlight.removeValue(forKey: accountID) } }
        let envelopes = reconcile(try await flight.task.value, accountID: accountID, generation: flight.generation)
        entries[accountID] = Entry(fetchedAt: Date(), envelopes: envelopes)
        return envelopes
    }

    func fetchRecentInbox(
        accountID: UUID,
        host: String,
        port: UInt16,
        username: String,
        password: String
    ) async throws -> [ParsedEmailEnvelope] {
        try await fetchOAuth(accountID: accountID) {
            let client = IMAPClient(host: host, port: port)
            return try await client.fetchRecentInbox(username: username, password: password)
        }
    }
}
