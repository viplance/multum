import Foundation
import CryptoKit
import OSLog
import MultumCore

/// Pure-Swift 6 client for Google Chat's internal Dynamite protocol (`chat.google.com/u/0/api/...`)
/// authenticated via `SAPISIDHASH` and Google web session cookies for both Personal Gmail and Workspace.
public enum GoogleChatDynamiteClient: Sendable {
    private static let logger = Logger(subsystem: "enotix.MultumChat", category: "GoogleChatDynamite")
    private static let baseOrigin = "https://chat.google.com"
    private static let apiBase = "https://chat.google.com/api"
    private static let browserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    private static let formAllowedChars = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    public static func hasDynamiteCookies(_ cookies: [String: String]) -> Bool {
        primarySAPISID(from: cookies) != nil
    }

    public static func sapisidHashHeader(
        sapisid: String,
        origin: String = "https://chat.google.com",
        timestamp: Int = Int(Date().timeIntervalSince1970)
    ) -> String {
        let digest = sha1Hex("\(timestamp) \(sapisid) \(origin)")
        return "SAPISIDHASH \(timestamp)_\(digest)"
    }

    public static func stripXSSI(_ data: Data) -> Data {
        guard let raw = String(data: data, encoding: .utf8) else { return data }
        let trimmedPrefix = raw.hasPrefix(")]}'") ? String(raw.dropFirst(4)) : raw
        let cleaned = trimmedPrefix.drop(while: { $0 == "\r" || $0 == "\n" })
        return Data(cleaned.utf8)
    }

    public static func upgradeAvatarURL(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        var upgraded = raw.replacingOccurrences(
            of: "=(s|w)\\d+(-h\\d+)?[^\"'&\\s]*",
            with: "=s160-c",
            options: [.regularExpression, .caseInsensitive]
        )
        upgraded = upgraded.replacingOccurrences(
            of: "([?&]sz=)\\d+",
            with: "$1160",
            options: [.regularExpression, .caseInsensitive]
        )
        return upgraded
    }

    // MARK: - Network Operations

    public static func fetchConversations(account: Account, cookies: [String: String]) async throws -> [Conversation] {
        guard hasDynamiteCookies(cookies) else { return [] }
        let payload: [Any] = []
        let data = try await postJSPB(endpoint: "get_world", payload: payload, cookies: cookies)
        return parseWorldConversations(from: data, account: account)
    }

    public static func fetchMessages(
        account: Account,
        conversation: Conversation,
        cookies: [String: String]
    ) async throws -> [Message] {
        guard hasDynamiteCookies(cookies) else { return [] }
        let payload: [Any] = [
            NSNull(),
            30,
            10,
            10,
            [1, 3],
            NSNull(),
            NSNull(),
            groupIDPayload(for: conversation.remoteID)
        ]
        let data = try await postJSPB(endpoint: "list_topics", payload: payload, cookies: cookies)
        return parseTopicMessages(from: data, account: account, conversation: conversation)
    }

    public static func refreshReadReceipts(account: Account, conversation: Conversation, messages: [Message], cookies: [String: String]) async throws -> [Message] {
        guard hasDynamiteCookies(cookies) else { return [] }
        let payload: [Any] = [NSNull(), 1, 1, 1, [1, 3], NSNull(), NSNull(), groupIDPayload(for: conversation.remoteID)]
        let data = try await postJSPB(endpoint: "list_topics", payload: payload, cookies: cookies)
        let selfID = try? await GoogleChatSelfIdentity.shared.userID(accountID: account.id, session: sha1Hex(primarySAPISID(from: cookies) ?? "")) {
            let response = try await postJSPB(endpoint: "get_self_user_status", payload: [], cookies: cookies)
            guard let root = try JSONSerialization.jsonObject(with: stripXSSI(response)) as? [Any],
                  let status = root.first as? [Any], let user = status.first as? [Any],
                  let id = user.first as? String, !id.isEmpty else { throw URLError(.cannotParseResponse) }
            return id
        }
        return applyingReadReceipts(from: data, to: messages, account: account, conversation: conversation, selfUserID: selfID)
    }

    internal static func applyingReadReceipts(from data: Data, to messages: [Message], account: Account,
                                             conversation: Conversation, selfUserID: String? = nil) -> [Message] {
        guard let root = try? JSONSerialization.jsonObject(with: stripXSSI(data)) as? [Any],
              root.count > 5, let receiptSet = root[5] as? [Any], receiptSet.count > 1,
              receiptSet[0] as? Bool == true, let receipts = receiptSet[1] as? [[Any]] else { return messages }
        let identity = account.accountIdentifier.lowercased()
        var selfIDs = Set(messages.filter(\.isOutgoing).map(\.senderID).filter { !$0.isEmpty && $0 != "You" })
        if let selfUserID { selfIDs.insert(selfUserID) }
        var readThrough: Date?
        for receipt in receipts {
            guard receipt.count > 2, let date = extractTimestampAtom(receipt[1]),
                  let user = receipt[2] as? [Any], !user.isEmpty else { continue }
            let id = (user[0] as? [Any])?.first as? String ?? (user[0] as? String ?? "")
            let name = user.count > 1 ? (user[1] as? String ?? "") : ""
            let email = user.count > 3 ? (user[3] as? String ?? "") : ""
            if id.isEmpty || selfIDs.contains(id) || (!identity.isEmpty && email.lowercased() == identity) { continue }
            // Without our user ID, require an explicit peer identity; never treat
            // an unknown account's own read watermark as the recipient's receipt.
            let knownPeer = (!email.isEmpty && identity.contains("@") && email.lowercased() != identity)
                || (!conversation.isGroup && !name.isEmpty && name == conversation.title)
                || messages.contains { !$0.isOutgoing && $0.senderID == id }
            guard selfUserID != nil || knownPeer else { continue }
            if readThrough == nil || date > readThrough! { readThrough = date }
        }
        guard let readThrough else { return messages }
        return messages.map { message in
            guard message.isOutgoing, message.deliveryStatus == .sent || message.deliveryStatus == .delivered,
                  message.timestamp <= readThrough else { return message }
            return message.updatingDeliveryStatus(.read)
        }
    }

    public static func sendMessage(
        account: Account,
        conversation: Conversation,
        body: String,
        replyTo: Message?,
        cookies: [String: String]
    ) async throws -> Message {
        guard hasDynamiteCookies(cookies) else {
            throw NSError(
                domain: "GoogleChatDynamiteClient",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "Missing Google session cookies (SAPISID). Sign in via Settings -> globe icon."]
            )
        }

        let localID = "multum-\(UUID().uuidString)"
        let payload: [Any] = [
            [groupIDPayload(for: conversation.remoteID)],
            body,
            NSNull(),
            NSNull(),
            localID
        ]
        let data = try await postJSPB(endpoint: "create_message", payload: payload, cookies: cookies)

        let createdMessages = parseTopicMessages(from: data, account: account, conversation: conversation)
        if let first = createdMessages.first {
            return Message(
                id: first.id,
                conversationID: conversation.id,
                accountID: account.id,
                providerID: .googleChat,
                remoteID: first.remoteID,
                senderID: account.accountIdentifier,
                senderName: "You",
                body: body,
                timestamp: first.timestamp,
                isOutgoing: true,
                deliveryStatus: .sent,
                replyToMessageID: replyTo?.remoteID
            )
        }

        return Message(
            conversationID: conversation.id,
            accountID: account.id,
            providerID: .googleChat,
            remoteID: "gchat-\(localID)",
            senderID: account.accountIdentifier,
            senderName: "You",
            body: body,
            timestamp: Date(),
            isOutgoing: true,
            deliveryStatus: .sent,
            replyToMessageID: replyTo?.remoteID
        )
    }

    // MARK: - JSPB Parsers (Internal for Tests)

    internal static func parseWorldConversations(from data: Data, account: Account) -> [Conversation] {
        let cleaned = stripXSSI(data)
        guard let root = try? JSONSerialization.jsonObject(with: cleaned) as? [Any] else {
            let sample = String((String(data: cleaned, encoding: .utf8) ?? "").prefix(240))
            logger.info("get_world returned non-array JSON (\(data.count, privacy: .public) bytes): \(sample, privacy: .public)")
            return []
        }

        func collectConversations(from candidates: [[Any]]) -> [Conversation] {
            var seenRemoteIDs: Set<String> = []
            var conversations: [Conversation] = []
            for item in candidates {
                guard let conv = parseWorldItem(item, account: account) else { continue }
                if seenRemoteIDs.insert(conv.remoteID).inserted {
                    conversations.append(conv)
                }
            }
            return conversations
        }

        var conversations: [Conversation] = []
        if let firstList = root.first as? [[Any]] {
            conversations = collectConversations(from: firstList)
        }
        if conversations.isEmpty {
            var itemCandidates: [[Any]] = []
            collectWorldItemCandidates(in: root, depth: 0, into: &itemCandidates)
            conversations = collectConversations(from: itemCandidates)
        }

        logger.info("get_world (\(data.count, privacy: .public) bytes) parsed \(conversations.count, privacy: .public) conversations")
        if conversations.isEmpty {
            let sample = String((String(data: cleaned, encoding: .utf8) ?? "").prefix(240))
            logger.info("get_world yielded 0 conversations; prefix: \(sample, privacy: .public)")
        }
        return conversations.sorted { $0.lastMessageAt > $1.lastMessageAt }
    }

    internal static func parseTopicMessages(
        from data: Data,
        account: Account,
        conversation: Conversation
    ) -> [Message] {
        let cleaned = stripXSSI(data)
        guard let root = try? JSONSerialization.jsonObject(with: cleaned) as? [Any] else {
            return []
        }

        var rawEntries: [(remoteID: String, senderName: String, senderID: String, body: String, timestamp: Date)] = []
        collectMessageNodes(in: root, depth: 0, into: &rawEntries)

        var seenIDs: Set<String> = []
        var result: [Message] = []
        for entry in rawEntries {
            guard !entry.body.isEmpty, seenIDs.insert(entry.remoteID).inserted else { continue }
            let isOutgoing = isSelfSender(
                senderName: entry.senderName,
                senderID: entry.senderID,
                account: account
            )
            result.append(Message(
                conversationID: conversation.id,
                accountID: account.id,
                providerID: .googleChat,
                remoteID: entry.remoteID,
                senderID: entry.senderID.isEmpty ? entry.senderName : entry.senderID,
                senderName: isOutgoing ? "You" : (entry.senderName.isEmpty ? conversation.title : entry.senderName),
                body: entry.body,
                timestamp: entry.timestamp,
                isOutgoing: isOutgoing,
                deliveryStatus: isOutgoing ? .sent : .read
            ))
        }

        return applyingReadReceipts(from: data, to: result.sorted { $0.timestamp < $1.timestamp },
                                    account: account, conversation: conversation)
    }

    // MARK: - Private Parsing Helpers

    private static func collectWorldItemCandidates(in value: Any, depth: Int, into out: inout [[Any]]) {
        guard depth < 8, let arr = value as? [Any] else { return }
        if arr.count >= 2, let first = arr.first, extractGroupID(from: first) != nil {
            out.append(arr)
            return
        }
        if extractGroupID(from: arr) != nil, arr.count >= 2 {
            out.append(arr)
            return
        }
        for child in arr {
            collectWorldItemCandidates(in: child, depth: depth + 1, into: &out)
        }
    }

    private static func parseWorldItem(_ item: [Any], account: Account) -> Conversation? {
        guard let group = extractGroupID(from: item.first ?? item) ?? extractGroupID(from: item) else {
            return nil
        }

        let remoteID = group.remoteID.hasPrefix("gchat:") ? group.remoteID : "gchat:\(group.remoteID)"
        let timestamp = extractBestTimestamp(from: item, depth: 0) ?? Date()
        let avatarURL = upgradeAvatarURL(extractAvatarURL(from: item, depth: 0))

        // Extract human-readable strings inside item for title and preview
        var strings: [String] = []
        collectReadableStrings(in: item, depth: 0, into: &strings)
        let filtered = strings.filter { s in
            !s.hasPrefix("http")
                && !s.hasPrefix("space/")
                && !s.hasPrefix("dm/")
                && !s.hasPrefix("spaces/")
                && !s.hasPrefix("users/")
                && parseNumericEpoch(s) == nil
                && s != group.token
        }

        let accountName = account.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let accountIDStr = account.accountIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleCandidate = filtered.first { str in
            str.caseInsensitiveCompare(accountName) != .orderedSame
                && str.caseInsensitiveCompare(accountIDStr) != .orderedSame
        } ?? filtered.first

        let title = (titleCandidate?.isEmpty == false)
            ? titleCandidate!
            : (group.isGroup ? "Google Chat Space" : "Direct Message")

        let preview = filtered.first(where: { $0 != title && !$0.contains("@") })
            ?? filtered.last(where: { $0 != title })
            ?? ""

        var unreadCount = 0
        for child in item.dropFirst() {
            if let num = child as? Int, num > 0, num < 10_000 {
                unreadCount = num
                break
            }
        }

        return Conversation(
            accountID: account.id,
            providerID: .googleChat,
            remoteID: remoteID,
            title: title,
            subtitle: group.isGroup ? "Group · \(account.displayName)" : account.displayName,
            isGroup: group.isGroup,
            participantNames: [title],
            unreadCount: unreadCount,
            lastMessageAt: timestamp,
            lastMessagePreview: preview,
            avatarURL: avatarURL
        )
    }

    private static func collectMessageNodes(
        in value: Any,
        depth: Int,
        into out: inout [(remoteID: String, senderName: String, senderID: String, body: String, timestamp: Date)]
    ) {
        guard depth < 8, let arr = value as? [Any] else { return }

        if let parsed = parseSingleMessageTuple(arr) {
            out.append(parsed)
            return
        }

        for child in arr {
            collectMessageNodes(in: child, depth: depth + 1, into: &out)
        }
    }

    private static func parseSingleMessageTuple(
        _ arr: [Any]
    ) -> (remoteID: String, senderName: String, senderID: String, body: String, timestamp: Date)? {
        guard arr.count >= 4,
              let timestamp = findDirectTimestamp(in: arr),
              let msgID = extractMessageID(from: arr) else {
            return nil
        }

        var senderName = ""
        var senderID = ""
        for element in arr {
            if let userArr = element as? [Any], userArr.count >= 2,
               let extracted = extractUserInfo(from: userArr) {
                senderName = extracted.name
                senderID = extracted.id
                break
            }
        }

        // Message body is typically a top-level string element or inside nested text segments
        var candidateBodies: [String] = []
        for element in arr {
            if let str = element as? String {
                let t = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty, t != msgID, t != senderName, t != senderID,
                   !t.hasPrefix("http"), !t.hasPrefix("space/"), !t.hasPrefix("dm/"),
                   parseNumericEpoch(t) == nil {
                    candidateBodies.append(t)
                }
            }
        }

        guard let body = candidateBodies.max(by: { $0.count < $1.count }), !body.isEmpty else {
            return nil
        }

        return (
            remoteID: "gchat-\(msgID)",
            senderName: senderName,
            senderID: senderID,
            body: body,
            timestamp: timestamp
        )
    }

    private static func extractGroupID(from value: Any) -> (remoteID: String, token: String, isGroup: Bool)? {
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("space/") {
                return (trimmed, String(trimmed.dropFirst(6)), true)
            }
            if trimmed.hasPrefix("dm/") {
                return (trimmed, String(trimmed.dropFirst(3)), false)
            }
            return nil
        }
        guard let arr = value as? [Any] else { return nil }
        if arr.count >= 3,
           arr[0] is NSNull,
           let dmArr = arr[2] as? [Any],
           let token = dmArr.first as? String,
           !token.isEmpty,
           !token.hasPrefix("http") {
            return ("dm/\(token)", token, false)
        }
        if arr.count >= 2,
           arr[0] is NSNull,
           let grpArr = arr[1] as? [Any],
           let token = grpArr.first as? String,
           !token.isEmpty,
           !token.contains(" "),
           !token.hasPrefix("http"),
           token.count >= 4 {
            return ("space/\(token)", token, true)
        }
        if let firstArr = arr.first as? [Any],
           arr.count <= 4,
           firstArr.count <= 2,
           let token = firstArr.first as? String,
           !token.isEmpty,
           !token.contains(" "),
           !token.hasPrefix("http"),
           token.count >= 4 {
            return ("space/\(token)", token, true)
        }
        return nil
    }

    private static func groupIDPayload(for remoteID: String) -> [Any] {
        let stripped = remoteID.hasPrefix("gchat:") ? String(remoteID.dropFirst(6)) : remoteID
        if stripped.hasPrefix("dm/") {
            let dmToken = String(stripped.dropFirst(3))
            return [NSNull(), NSNull(), [dmToken]]
        }
        let spaceToken = stripped.hasPrefix("space/")
            ? String(stripped.dropFirst(6))
            : (stripped.hasPrefix("spaces/") ? String(stripped.dropFirst(7)) : stripped)
        return [[spaceToken]]
    }

    private static func extractMessageID(from arr: [Any]) -> String? {
        for el in arr.prefix(3) {
            if let str = el as? String, !str.isEmpty, str.count <= 96, !str.contains(" "), parseNumericEpoch(str) == nil {
                return str
            }
            if let sub = el as? [Any], let first = sub.first as? String, !first.isEmpty, first.count <= 96, !first.contains(" ") {
                return first
            }
        }
        return nil
    }

    private static func extractUserInfo(from userArr: [Any]) -> (id: String, name: String)? {
        var userID = ""
        if let idArr = userArr.first as? [Any], let idStr = idArr.first as? String {
            userID = idStr
        } else if let idStr = userArr.first as? String, parseNumericEpoch(idStr) == nil {
            userID = idStr
        }
        let strings = userArr.compactMap { $0 as? String }.filter {
            !$0.isEmpty && !$0.hasPrefix("http") && parseNumericEpoch($0) == nil && $0 != userID
        }
        guard let name = strings.first(where: { !$0.contains("@") }) ?? strings.first else {
            return nil
        }
        return (id: userID, name: name)
    }

    private static func findDirectTimestamp(in arr: [Any]) -> Date? {
        for el in arr {
            if let date = extractTimestampAtom(el) {
                return date
            }
        }
        return nil
    }

    private static func extractBestTimestamp(from value: Any, depth: Int) -> Date? {
        guard depth < 6 else { return nil }
        if let date = extractTimestampAtom(value) {
            return date
        }
        guard let arr = value as? [Any] else { return nil }
        var best: Date?
        for child in arr {
            if let candidate = extractBestTimestamp(from: child, depth: depth + 1) {
                if let current = best {
                    if candidate > current { best = candidate }
                } else {
                    best = candidate
                }
            }
        }
        return best
    }

    private static func extractTimestampAtom(_ value: Any) -> Date? {
        if let num = value as? NSNumber {
            return dateFromEpochNumber(num.doubleValue)
        }
        if let str = value as? String {
            return parseNumericEpoch(str)
        }
        return nil
    }

    private static func parseNumericEpoch(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 10, trimmed.count <= 16, trimmed.allSatisfy(\.isNumber),
              let val = Double(trimmed) else {
            return nil
        }
        return dateFromEpochNumber(val)
    }

    private static func dateFromEpochNumber(_ value: Double) -> Date? {
        let seconds: Double
        if value >= 1_000_000_000_000_000 {
            seconds = value / 1_000_000.0
        } else if value >= 1_000_000_000_000 {
            seconds = value / 1_000.0
        } else if value >= 1_000_000_000 {
            seconds = value
        } else {
            return nil
        }
        // Reject implausible far-future numbers (must fall cleanly between 2015 and 2040)
        guard seconds >= 1_420_070_400, seconds <= 2_208_988_800 else {
            return nil
        }
        return Date(timeIntervalSince1970: seconds)
    }

    private static func extractAvatarURL(from value: Any, depth: Int) -> String? {
        guard depth < 6 else { return nil }
        if let str = value as? String,
           str.hasPrefix("http"),
           (str.contains("googleusercontent.com") || str.contains("gstatic.com")) {
            return str
        }
        if let arr = value as? [Any] {
            for child in arr {
                if let found = extractAvatarURL(from: child, depth: depth + 1) {
                    return found
                }
            }
        }
        return nil
    }

    private static func collectReadableStrings(in value: Any, depth: Int, into out: inout [String]) {
        guard depth < 5 else { return }
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                out.append(trimmed)
            }
        } else if let arr = value as? [Any] {
            for child in arr {
                collectReadableStrings(in: child, depth: depth + 1, into: &out)
            }
        }
    }

    private static func isSelfSender(senderName: String, senderID: String, account: Account) -> Bool {
        let id = account.accountIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = account.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !id.isEmpty, senderName.caseInsensitiveCompare(id) == .orderedSame || senderID.caseInsensitiveCompare(id) == .orderedSame {
            return true
        }
        if !label.isEmpty, senderName.caseInsensitiveCompare(label) == .orderedSame {
            return true
        }
        return false
    }

    // MARK: - HTTP & Crypto

    private static func primarySAPISID(from cookies: [String: String]) -> String? {
        for key in ["SAPISID", "__Secure-3PAPISID", "__Secure-1PAPISID"] {
            if let val = cookies[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                return val
            }
        }
        return nil
    }

    private static func authorizationHeaderValue(cookies: [String: String], timestamp: Int) -> String {
        var parts: [String] = []
        if let primary = primarySAPISID(from: cookies) {
            parts.append(sapisidHashHeader(sapisid: primary, origin: baseOrigin, timestamp: timestamp))
        }
        if let p1 = cookies["__Secure-1PAPISID"]?.trimmingCharacters(in: .whitespacesAndNewlines), !p1.isEmpty {
            parts.append("SAPISID1PHASH \(timestamp)_\(sha1Hex("\(timestamp) \(p1) \(baseOrigin)"))")
        }
        if let p3 = cookies["__Secure-3PAPISID"]?.trimmingCharacters(in: .whitespacesAndNewlines), !p3.isEmpty {
            parts.append("SAPISID3PHASH \(timestamp)_\(sha1Hex("\(timestamp) \(p3) \(baseOrigin)"))")
        }
        return parts.joined(separator: " ")
    }

    private static func sha1Hex(_ input: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func postJSPB(endpoint: String, payload: [Any], cookies: [String: String]) async throws -> Data {
        guard let url = URL(string: "\(apiBase)/\(endpoint)") else {
            throw URLError(.badURL)
        }
        let jsonData = try JSONSerialization.data(withJSONObject: payload)
        let jsonString = String(data: jsonData, encoding: .utf8) ?? "[]"
        let encodedPayload = jsonString.addingPercentEncoding(withAllowedCharacters: formAllowedChars) ?? jsonString
        let bodyData = Data("f.req=\(encodedPayload)".utf8)

        let timestamp = Int(Date().timeIntervalSince1970)
        let authHeader = authorizationHeaderValue(cookies: cookies, timestamp: timestamp)
        let cookieHeader = cookies
            .filter { !$0.value.isEmpty }
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.httpBody = bodyData
        req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json+protobuf, application/json", forHTTPHeaderField: "Accept")
        req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        req.setValue(baseOrigin, forHTTPHeaderField: "Origin")
        req.setValue("\(baseOrigin)/", forHTTPHeaderField: "Referer")
        req.setValue(baseOrigin, forHTTPHeaderField: "X-Origin")
        req.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
        req.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        if status >= 400 {
            let rawSnippet = (String(data: stripXSSI(data), encoding: .utf8) ?? "")
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let snippet = String(rawSnippet.prefix(300))
            logger.error("\(endpoint, privacy: .public) failed with HTTP \(status, privacy: .public): \(snippet, privacy: .public)")
            throw NSError(
                domain: "GoogleChatDynamiteClient",
                code: status,
                userInfo: [
                    NSLocalizedDescriptionKey: (status == 401 || status == 403)
                        ? "Google Chat session expired. Re-sign via Settings -> globe icon."
                        : "Google Chat sync error (HTTP \(status))."
                ]
            )
        }
        return data
    }
}

private actor GoogleChatSelfIdentity {
    static let shared = GoogleChatSelfIdentity()
    private var ids: [String: String] = [:]
    func userID(accountID: UUID, session: String, load: @Sendable () async throws -> String) async throws -> String {
        let key = accountID.uuidString + "|" + session
        if let id = ids[key] { return id }
        let id = try await load()
        ids[key] = id
        return id
    }
}
