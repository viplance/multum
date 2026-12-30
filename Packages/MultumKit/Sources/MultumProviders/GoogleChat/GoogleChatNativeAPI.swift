import Foundation
import CryptoKit
import OSLog
import UniformTypeIdentifiers
import MultumCore

/// Minimal protobuf wire encoder. RPC responses use Google's named pblite envelope.
enum GoogleChatWire {
    static func varint(_ value: UInt64) -> Data {
        var value = value, result = Data()
        repeat { var byte = UInt8(value & 127); value >>= 7; if value > 0 { byte |= 128 }; result.append(byte) } while value > 0
        return result
    }
    static func number(_ field: Int, _ value: UInt64) -> Data { varint(UInt64(field * 8)) + varint(value) }
    static func bytes(_ field: Int, _ value: Data) -> Data { varint(UInt64(field * 8 + 2)) + varint(UInt64(value.count)) + value }
    static func string(_ field: Int, _ value: String) -> Data { bytes(field, Data(value.utf8)) }
    static var header: Data { number(2, 3) + number(3, 2440378181258) + bytes(5, number(1, 1) + number(5, 3) + number(7, 2)) }
    static func group(_ remoteID: String) throws -> Data {
        let parts = remoteID.replacingOccurrences(of: "gchat:", with: "").split(separator: "/")
        guard parts.count == 2, ["dm", "space", "spaces"].contains(String(parts[0])) else { throw ProviderError.protocolError("Invalid Google Chat group identifier.") }
        return bytes(parts[0] == "dm" ? 3 : 1, string(1, String(parts[1])))
    }
    static func response(_ data: Data, tag: String) throws -> [Any] {
        var text = String(decoding: data, as: UTF8.self)
        if text.hasPrefix(")]}'") { text = String(text.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let root = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any],
              let envelope = root.first as? [Any], envelope.first as? String == tag else {
            throw ProviderError.protocolError("Google Chat returned an unexpected RPC response.")
        }
        return Array(envelope.dropFirst())
    }
    static func array(_ array: [Any], _ field: Int) -> [Any] { field > 0 && field <= array.count ? array[field-1] as? [Any] ?? [] : [] }
    static func string(_ array: [Any], _ field: Int) -> String { field > 0 && field <= array.count ? array[field-1] as? String ?? "" : "" }
    static func integer(_ array: [Any], _ field: Int) -> Int64 {
        guard field > 0, field <= array.count else { return 0 }
        if let value = array[field-1] as? NSNumber { return value.int64Value }
        return Int64(array[field-1] as? String ?? "") ?? 0
    }
}

public actor GoogleChatNativeAPI {
    public static let shared = GoogleChatNativeAPI()
    private struct Session: Sendable {
        let fingerprint: String
        var cookies: [String: String]
        let xsrf: String
        let apiKey: String
        let created: Date
        var selfID: String = ""
    }
    private struct CachedMemberCount: Sendable {
        let value: Int?
        let checkedAt: Date
    }
    private var memberCountCache: [UUID: [String: CachedMemberCount]] = [:]
    private let transport: URLSession
    private var sessions: [UUID: Session] = [:]
    private var pendingBootstrap: [String: Task<Session, Error>] = [:]
    private let logger = Logger(subsystem: "enotix.MultumChat", category: "GoogleChatAPI")

    public init(transport: URLSession? = nil) {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        self.transport = transport ?? URLSession(configuration: config)
    }

    private func request(_ url: URL, cookies: [String: String]) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 25
        request.setValue(cookies.filter { !$0.key.hasPrefix("_") || $0.key.hasPrefix("__Secure-") || $0.key.hasPrefix("__Host-") }.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        request.setValue("https://chat.google.com", forHTTPHeaderField: "Origin")
        request.setValue("https://chat.google.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func session(account: Account, cookies: [String: String], force: Bool = false) async throws -> Session {
        let fingerprint = SHA256.hash(data: Data(cookies.filter { !$0.key.hasPrefix("_") || $0.key.hasPrefix("__Secure-") || $0.key.hasPrefix("__Host-") }.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
        if !force, let saved = sessions[account.id], saved.fingerprint == fingerprint, Date().timeIntervalSince(saved.created) < 900 { return saved }
        let key = account.id.uuidString + "." + fingerprint
        if let pending = pendingBootstrap[key] { return try await pending.value }
        let task = Task { try await self.bootstrap(account: account, cookies: cookies, fingerprint: fingerprint) }
        pendingBootstrap[key] = task
        defer { pendingBootstrap[key] = nil }
        return try await task.value
    }

    private func bootstrap(account: Account, cookies: [String: String], fingerprint: String) async throws -> Session {
        let url = URL(string: "https://chat.google.com/u/0/mole/world?origin=https%3A%2F%2Fmail.google.com&shell=9&hl=en&wfi=gtn-roster-iframe-id")!
        let (data, response) = try await transport.data(for: request(url, cookies: cookies))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let text = String(decoding: data, as: UTF8.self)
        func match(_ pattern: String) -> String? {
            guard let expression = try? NSRegularExpression(pattern: pattern),
                  let result = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(result.range(at: 1), in: text) else { return nil }
            return String(text[range])
        }
        guard status == 200, let xsrfRaw = match("\"SMqcke\"\\s*:\\s*\"([^\"]+)\""),
              let key = match("(AIza[0-9A-Za-z_-]{35})"), !text.contains("AccountsSignInUi") else {
            throw ProviderError.authenticationFailed("Google Chat could not renew its API session. Open Google sign-in in Accounts.")
        }
        let xsrf = (try? JSONSerialization.jsonObject(with: Data("[\"\(xsrfRaw)\"]".utf8)) as? [String])?.first ?? xsrfRaw
        var updated = cookies
        if let http = response as? HTTPURLResponse {
            let headers = http.allHeaderFields.reduce(into: [String: String]()) { $0[String(describing: $1.key)] = String(describing: $1.value) }
            for cookie in HTTPCookie.cookies(withResponseHeaderFields: headers, for: url) { updated[cookie.name] = cookie.value }
        }
        let state = Session(fingerprint: fingerprint, cookies: updated, xsrf: xsrf, apiKey: key, created: Date())
        sessions[account.id] = state
        logger.info("Google Chat API session initialized")
        return state
    }

    private func rpc(_ endpoint: String, body: Data, account: Account, cookies: [String: String], readOnly: Bool = true) async throws -> [Any] {
        for attempt in 0...1 {
            let state = try await session(account: account, cookies: cookies, force: attempt == 1)
            var url = URLComponents(string: "https://chat.google.com/u/0/api/\(endpoint)")!
            url.queryItems = [URLQueryItem(name: "alt", value: "proto"), URLQueryItem(name: "rt", value: "b"), URLQueryItem(name: "key", value: state.apiKey)]
            var request = request(url.url!, cookies: state.cookies)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/x-protobuf", forHTTPHeaderField: "Content-Type")
            request.setValue("base64", forHTTPHeaderField: "X-Goog-Encode-Response-If-Executable")
            request.setValue(state.xsrf, forHTTPHeaderField: "x-framework-xsrf-token")
            let (data, response) = try await transport.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let http = response as? HTTPURLResponse, (200..<300).contains(status) {
                let headers = http.allHeaderFields.reduce(into: [String: String]()) { $0[String(describing: $1.key)] = String(describing: $1.value) }
                let rotated = HTTPCookie.cookies(withResponseHeaderFields: headers, for: url.url!)
                for cookie in rotated { sessions[account.id]?.cookies[cookie.name] = cookie.value }
                if !rotated.isEmpty, KeychainStore.shared.load(for: account.id).cookies["_google_api_verified"] == "1" {
                    do {
                        try KeychainStore.shared.update(for: account.id) { current in
                            guard current.cookies == cookies else { throw CancellationError() }
                            for cookie in rotated { current.cookies[cookie.name] = cookie.value }
                        }
                    } catch is CancellationError {} catch {
                        logger.error("Could not persist rotated Google Chat cookies")
                    }
                }
            }
            logger.info("Google Chat RPC \(endpoint, privacy: .public) HTTP \(status, privacy: .public)")
            if [401,403].contains(status), attempt == 0, readOnly { continue }
            guard (200..<300).contains(status) else {
                if status == 401 { throw ProviderError.authenticationFailed("Google Chat rejected the renewed session. Open Google sign-in in Accounts.") }
                if status == 403 { throw ProviderError.authenticationFailed("Google Chat denied this request after session renewal. Check account permissions (HTTP 403).") }
                throw ProviderError.networkFailure("Google Chat RPC failed (HTTP \(status)).")
            }
            return try GoogleChatProtoResponse.decode(data, endpoint: endpoint)
        }
        throw ProviderError.authenticationFailed("Google Chat session renewal failed.")
    }

    private func identity(account: Account, cookies: [String: String]) async throws -> String {
        _ = try await session(account: account, cookies: cookies)
        if let id = sessions[account.id]?.selfID, !id.isEmpty { return id }
        let root = try await rpc("get_self_user_status", body: GoogleChatWire.bytes(100, GoogleChatWire.header), account: account, cookies: cookies)
        let id = GoogleChatWire.string(GoogleChatWire.array(GoogleChatWire.array(root,1),1),1)
        guard !id.isEmpty else { throw ProviderError.protocolError("Google Chat returned no signed-in user identity.") }
        sessions[account.id]?.selfID = id
        return id
    }

    public func openDirectConversation(account: Account, participant: Message, cookies: [String: String]) async throws -> Conversation {
        let userID = participant.senderID.replacingOccurrences(of: "users/", with: "")
        guard !userID.isEmpty, userID.allSatisfy(\.isNumber) else {
            throw ProviderError.protocolError("Google Chat participant has no user identity.")
        }
        let body = GoogleChatWire.bytes(100, GoogleChatWire.header)
            + GoogleChatWire.bytes(1, GoogleChatWire.string(1, userID))
            + GoogleChatWire.string(4, UUID().uuidString)
        let root = try await rpc("create_dm", body: body, account: account, cookies: cookies, readOnly: false)
        guard let id = Self.groupID(GoogleChatWire.array(GoogleChatWire.array(root,1),1)) else {
            throw ProviderError.protocolError("Google Chat did not return the personal chat identifier.")
        }
        return try directConversation(account: account, participant: participant, remoteID: id)
    }

    public func conversations(account: Account, cookies: [String: String]) async throws -> [Conversation] {
        let ownID = try await identity(account: account, cookies: cookies)
        let section = GoogleChatWire.number(1,50) + GoogleChatWire.number(5,50)
        let body = GoogleChatWire.bytes(1,GoogleChatWire.header) + GoogleChatWire.bytes(2, section) + GoogleChatWire.number(5,1) + GoogleChatWire.number(7,1)
        let root = try await rpc("paginated_world", body: body, account: account, cookies: cookies)
        let items = Self.worldItems(root)
        guard !items.isEmpty else { throw ProviderError.protocolError("Google Chat returned no usable chat list. API migration has not been validated.") }
        let allIDs = Set(items.flatMap { item in
            Self.memberIDs(item).filter { $0 != ownID }
        })
        let names = allIDs.isEmpty ? [:] : try await memberNames(Array(allIDs), account: account, cookies: cookies)
        let dmIDs = Array(Set(items.compactMap { item -> String? in
            guard let remote = Self.groupID(GoogleChatWire.array(item, 1)), !remote.contains(":space/") else { return nil }
            return Self.memberIDs(item).first { $0 != ownID }
        }))
        let presences = dmIDs.isEmpty ? [:] : await userPresences(dmIDs, account: account, cookies: cookies)
        var result: [Conversation] = []
        for item in items {
            guard let remote = Self.groupID(GoogleChatWire.array(item,1)) else { continue }
            let ids = Self.memberIDs(item).filter { $0 != ownID }
            let isGroup = remote.contains(":space/") || ids.count > 1
            var title = GoogleChatWire.string(item,5)
            if title.isEmpty { title = GoogleChatWire.string(GoogleChatWire.array(item,20),3) }
            if title.isEmpty, !ids.isEmpty { title = ids.compactMap { names[$0] }.joined(separator: ", ") }
            if title.isEmpty { throw ProviderError.protocolError("Google Chat name lookup failed (member IDs: \(ids.count), profiles: \(names.count)).") }
            let latest = GoogleChatWire.array(item,13)
            let preview = GoogleChatWire.string(latest,10)
            let timestamp = GoogleChatWire.integer(latest,3)
            let sort = GoogleChatWire.integer(item,3)
            let presence: UserPresence = (!isGroup ? ids.first.flatMap { presences[$0] } : nil) ?? .unknown
            let unreadCount = Self.unreadCount(readState: GoogleChatWire.array(item, 4), latest: latest, ownID: ownID)
            result.append(Conversation(accountID: account.id, providerID: .googleChat, remoteID: remote, title: title, subtitle: "Google Chat", isGroup: isGroup,
                unreadCount: unreadCount, lastMessageAt: Date(timeIntervalSince1970: Double(timestamp > 0 ? timestamp : sort)/1_000_000), lastMessagePreview: preview, presence: presence, participantCount: Self.completeParticipantCount(item)))
        }
        let groups = result.indices.filter { result[$0].isGroup && result[$0].participantCount == nil }
        // Limit simultaneous roster requests; cached counts avoid reloading them on every sync.
        for start in stride(from: 0, to: groups.count, by: 4) {
            await withTaskGroup(of: (Int, Int?).self) { tasks in
                for index in groups[start..<min(start + 4, groups.count)] {
                    let remoteID = result[index].remoteID
                    tasks.addTask { (index, await self.groupParticipantCount(remoteID: remoteID, account: account, cookies: cookies)) }
                }
                for await (index, count) in tasks { result[index].participantCount = count }
            }
        }
        return result.sorted { $0.lastMessageAt > $1.lastMessageAt }
    }

    // Derive unread count from readState field 4 when present; fall back to
    // comparing last_read_time (field 2) against the latest message from another user.
    static func unreadCount(readState: [Any], latest: [Any], ownID: String) -> Int {
        let reported = Int(max(0, GoogleChatWire.integer(readState, 4)))
        if reported > 0 { return reported }
        let lastReadTime = GoogleChatWire.integer(readState, 2)
        let latestTimestamp = GoogleChatWire.integer(latest, 3)
        guard lastReadTime > 0, latestTimestamp > lastReadTime else { return 0 }
        let latestSenderID = GoogleChatWire.string(GoogleChatWire.array(GoogleChatWire.array(latest, 2), 1), 1)
        if !latestSenderID.isEmpty, latestSenderID == ownID { return 0 }
        return 1
    }

    // Wire layout: https://github.com/mautrix/googlechat/blob/master/maugclib/googlechat.proto
    // Only a complete roster is a count; names in the world response may be a small preview.
    static func completeParticipantCount(_ item: [Any]) -> Int? {
        let roster = GoogleChatWire.array(item, 6)
        guard GoogleChatWire.integer(roster, 3) == 1 else { return nil }
        let direct = GoogleChatWire.array(roster, 1).compactMap { $0 as? [Any] }.map { GoogleChatWire.string($0, 1) }
        let joined = GoogleChatWire.array(roster, 2).compactMap { $0 as? [Any] }
            .filter { GoogleChatWire.integer($0, 2) == 2 }
            .map { GoogleChatWire.string(GoogleChatWire.array($0, 1), 1) }
        let count = Set((direct + joined).filter { !$0.isEmpty }).count
        return count > 0 ? count : nil
    }

    static func joinedMemberIDs(_ root: [Any]) -> Set<String> {
        let memberships = GoogleChatWire.array(root, 1).compactMap { $0 as? [Any] }
        if !memberships.isEmpty {
            return Set(memberships.filter { GoogleChatWire.integer($0, 3) == 2 }.map {
                GoogleChatWire.string(GoogleChatWire.array(GoogleChatWire.array(GoogleChatWire.array($0, 1), 1), 1), 1)
            }.filter { !$0.isEmpty })
        }
        let ids = GoogleChatWire.array(root, 5).compactMap { $0 as? [Any] }
            .map { GoogleChatWire.string(GoogleChatWire.array($0, 1), 1) }
        let members = GoogleChatWire.array(root, 2).compactMap { $0 as? [Any] }
            .map { GoogleChatWire.string(GoogleChatWire.array(GoogleChatWire.array($0, 1), 1), 1) }
        return Set((ids + members).filter { !$0.isEmpty })
    }

    func groupParticipantCount(remoteID: String, account: Account, cookies: [String: String]) async -> Int? {
        let cached = memberCountCache[account.id]?[remoteID]
        if let cached, Date().timeIntervalSince(cached.checkedAt) < 300 { return cached.value }
        do {
            var pageToken = ""
            var seenTokens: Set<String> = []
            var members: Set<String> = []
            repeat {
                var body = GoogleChatWire.bytes(100, GoogleChatWire.header)
                    + GoogleChatWire.bytes(5, try GoogleChatWire.group(remoteID)) + GoogleChatWire.number(3, 500)
                if !pageToken.isEmpty { body += GoogleChatWire.string(4, pageToken) }
                let root = try await rpc("list_members", body: body, account: account, cookies: cookies)
                members.formUnion(Self.joinedMemberIDs(root))
                pageToken = GoogleChatWire.string(root, 3)
                if !pageToken.isEmpty && (!seenTokens.insert(pageToken).inserted || seenTokens.count > 100) {
                    throw ProviderError.protocolError("Google Chat roster pagination did not complete.")
                }
            } while !pageToken.isEmpty
            let value = members.isEmpty ? nil : members.count
            memberCountCache[account.id, default: [:]][remoteID] = CachedMemberCount(value: value, checkedAt: Date())
            return value
        } catch {
            memberCountCache[account.id, default: [:]][remoteID] = CachedMemberCount(value: cached?.value, checkedAt: Date())
            return cached?.value
        }
    }

    private func memberNames(_ ids: [String], account: Account, cookies: [String: String]) async throws -> [String: String] {
        var body = GoogleChatWire.bytes(100,GoogleChatWire.header)
        for id in ids { body += GoogleChatWire.bytes(1,GoogleChatWire.bytes(1,GoogleChatWire.string(1,id))) }
        let root = try await rpc("get_members", body: body, account: account, cookies: cookies)
        var names: [String: String] = [:]
        for member in GoogleChatWire.array(root,1).compactMap({ $0 as? [Any] }) {
            let user = GoogleChatWire.array(member,1)
            let id = GoogleChatWire.string(GoogleChatWire.array(user,1),1)
            let name = GoogleChatWire.string(user,2)
            if !id.isEmpty, !name.isEmpty { names[id] = name }
        }
        return names
    }

    private func userPresences(_ ids: [String], account: Account, cookies: [String: String]) async -> [String: UserPresence] {
        var body = GoogleChatWire.bytes(100, GoogleChatWire.header)
        for id in ids {
            body += GoogleChatWire.bytes(1, GoogleChatWire.string(1, id))
        }
        body += GoogleChatWire.number(2, 1) + GoogleChatWire.number(3, 1)
        do {
            let root = try await rpc("get_user_presence", body: body, account: account, cookies: cookies)
            return Self.parseUserPresences(root)
        } catch {
            logger.info("Google Chat presence lookup skipped: \(error.localizedDescription, privacy: .public)")
            return [:]
        }
    }

    static func parseUserPresences(_ root: [Any]) -> [String: UserPresence] {
        var result: [String: UserPresence] = [:]
        for entry in GoogleChatWire.array(root, 1).compactMap({ $0 as? [Any] }) {
            let id = GoogleChatWire.string(GoogleChatWire.array(entry, 1), 1)
            guard !id.isEmpty else { continue }
            let presenceCode = GoogleChatWire.integer(entry, 2)
            let dndCode = GoogleChatWire.integer(entry, 3)
            let mapped: UserPresence
            if dndCode == 2 {
                mapped = .busy
            } else if presenceCode == 1 {
                mapped = .online
            } else if presenceCode == 2 {
                mapped = .away
            } else {
                mapped = .offline
            }
            result[id] = mapped
        }
        return result
    }

    static func memberIDs(_ item: [Any]) -> [String] {
        let members = GoogleChatWire.array(GoogleChatWire.array(item,6),1).compactMap { $0 as? [Any] }.map { GoogleChatWire.string($0,1) }
        let memberships = GoogleChatWire.array(GoogleChatWire.array(item,6),2).compactMap { $0 as? [Any] }.map { GoogleChatWire.string(GoogleChatWire.array($0,1),1) }
        let names = GoogleChatWire.array(GoogleChatWire.array(item,20),1).compactMap { $0 as? [Any] }.map { GoogleChatWire.string($0,1) }
        return Array(Set((members+memberships+names).filter { !$0.isEmpty })).sorted()
    }

    static func groupID(_ fields: [Any]) -> String? {
        let dm = GoogleChatWire.string(GoogleChatWire.array(fields,3),1)
        if !dm.isEmpty { return "gchat:dm/\(dm)" }
        let space = GoogleChatWire.string(GoogleChatWire.array(fields,1),1)
        if !space.isEmpty, space.rangeOfCharacter(from: .letters) != nil { return "gchat:space/\(space)" }
        return nil
    }
    static func worldItems(_ root: [Any]) -> [[Any]] {
        var seen: Set<String> = [], result: [[Any]] = []
        func visit(_ value: Any, _ depth: Int) {
            guard depth < 12, let fields = value as? [Any] else { return }
            if fields.count >= 4, let id = groupID(GoogleChatWire.array(fields,1)), GoogleChatWire.integer(fields,3) > 1_000_000_000_000 {
                if seen.insert(id).inserted { result.append(fields) }; return
            }
            for child in fields { visit(child, depth+1) }
        }
        visit(root,0)
        return result
    }

    public func messages(account: Account, conversation: Conversation, cookies: [String: String], threadID: String? = nil) async throws -> [Message] {
        let ownID = try await identity(account: account, cookies: cookies)
        if let threadID {
            let topic = GoogleChatWire.bytes(3, try GoogleChatWire.group(conversation.remoteID)) + GoogleChatWire.string(2, threadID)
            let body = GoogleChatWire.bytes(100, GoogleChatWire.header) + GoogleChatWire.bytes(1, GoogleChatWire.bytes(4, topic)) + GoogleChatWire.number(2, 100)
            let root = try await rpc("list_messages", body: body, account: account, cookies: cookies)
            var topicFields = [Any](repeating: NSNull(), count: 7)
            topicFields[0] = [NSNull(), threadID]
            topicFields[6] = GoogleChatWire.array(root, 1)
            return Self.parseMessages([[topicFields]], account: account, conversation: conversation, selfID: ownID)
        }
        let body = GoogleChatWire.bytes(100,GoogleChatWire.header) + GoogleChatWire.bytes(8,try GoogleChatWire.group(conversation.remoteID)) + GoogleChatWire.number(2,30) + GoogleChatWire.number(3,30) + GoogleChatWire.number(6,30) + GoogleChatWire.number(7,30) + GoogleChatWire.number(5,1) + GoogleChatWire.number(5,3)
        let root = try await rpc("list_topics", body: body, account: account, cookies: cookies)
        let initial = Self.parseMessages(root, account: account, conversation: conversation, selfID: ownID)
        var merged = Dictionary(initial.map { ($0.remoteID, $0) }, uniquingKeysWith: { first, _ in first })
        // list_topics is a preview: it can return the head and newest reply,
        // omitting intermediate messages even when read replies were requested.
        let threads = Array(Set(GoogleChatWire.array(root, 1).compactMap { value -> String? in
            guard let topic = value as? [Any], GoogleChatWire.array(topic, 7).count > 1 else { return nil }
            let id = GoogleChatWire.string(GoogleChatWire.array(topic, 1), 2)
            return id.isEmpty ? nil : id
        }))
        for start in stride(from: 0, to: threads.count, by: 4) {
            await withTaskGroup(of: [Message].self) { tasks in
                for thread in threads[start..<min(start + 4, threads.count)] {
                    tasks.addTask {
                        do {
                            return try await self.messages(account: account, conversation: conversation, cookies: cookies, threadID: thread)
                        } catch {
                            self.logger.warning("Google Chat thread history unavailable: \(error.localizedDescription, privacy: .public)")
                            return []
                        }
                    }
                }
                for await messages in tasks {
                    for message in messages { merged[message.remoteID] = message }
                }
            }
        }
        var result = Self.applyingReadReceipts(root, to: Array(merged.values), selfID: ownID)
            .sorted { $0.timestamp < $1.timestamp }
        let missingSenderIDs = Array(Set(
            result.compactMap { msg -> String? in
                guard !msg.isOutgoing, msg.senderName.isEmpty, !msg.senderID.isEmpty else { return nil }
                return msg.senderID
            }
        ))
        if !missingSenderIDs.isEmpty,
           let names = try? await memberNames(missingSenderIDs, account: account, cookies: cookies),
           !names.isEmpty {
            result = result.map { msg in
                guard !msg.isOutgoing, msg.senderName.isEmpty, let resolved = names[msg.senderID], !resolved.isEmpty else {
                    return msg
                }
                return Message(
                    id: msg.id,
                    conversationID: msg.conversationID,
                    accountID: msg.accountID,
                    providerID: msg.providerID,
                    remoteID: msg.remoteID,
                    senderID: msg.senderID,
                    senderName: resolved,
                    body: msg.body,
                    subject: msg.subject,
                    timestamp: msg.timestamp,
                    isOutgoing: msg.isOutgoing,
                    deliveryStatus: msg.deliveryStatus,
                    replyToMessageID: msg.replyToMessageID,
                    replyToSenderName: msg.replyToSenderName,
                    replyToPreview: msg.replyToPreview,
                    inReplyToHeader: msg.inReplyToHeader,
                    referencesHeader: msg.referencesHeader,
                    threadID: msg.threadID,
                    attachments: msg.attachments,
                    reactions: msg.reactions,
                    isPinned: msg.isPinned,
                    isEdited: msg.isEdited,
                    mentions: msg.mentions
                )
            }
        }
        logger.info("Google Chat history decoded messages=\(result.count, privacy: .public)")
        return result
    }

    /// A cookie alone is not a successful connection: prove that history is readable.
    public func validateSignIn(account: Account, cookies: [String: String]) async throws -> [String: String] {
        let conversations = try await conversations(account: account, cookies: cookies)
        var checked = false
        for conversation in conversations.prefix(5) {
            if !(try await messages(account: account, conversation: conversation, cookies: cookies)).isEmpty { checked = true; break }
        }
        guard checked else { throw ProviderError.authenticationFailed("Google Chat API sign-in could not be verified against message history. The account has not been connected.") }
        var validated = sessions[account.id]?.cookies ?? cookies
        validated["_google_api_verified"] = "1"
        validated["_google_api_self_id"] = sessions[account.id]?.selfID
        logger.info("Google Chat API sign-in verified using message history")
        return validated
    }

    public func send(account: Account, conversation: Conversation, text: String, replyTo: Message?, cookies: [String: String], annotation: Data? = nil, topicAndMessageID: String? = nil) async throws -> Message {
        let selfID = try await identity(account: account, cookies: cookies)
        let group = try GoogleChatWire.group(conversation.remoteID)
        let localID = "multum-" + UUID().uuidString
        let annotations = annotation.map { GoogleChatWire.bytes(3, $0) } ?? Data()
        let root: [Any]
        var createdTopic: [Any]?
        if let thread = replyTo?.threadID, !thread.isEmpty {
            let topic = GoogleChatWire.bytes(3,group) + GoogleChatWire.string(2,thread)
            let body = GoogleChatWire.bytes(100,GoogleChatWire.header) + GoogleChatWire.bytes(1,GoogleChatWire.bytes(4,topic)) + GoogleChatWire.string(2,text) + GoogleChatWire.string(4,localID) + annotations
                + (topicAndMessageID.map { GoogleChatWire.string(6, $0) } ?? Data())
            let created = try await rpc("create_message", body: body, account: account, cookies: cookies, readOnly: false)
            var topicFields = [Any](repeating: NSNull(),count:7)
            topicFields[0] = [NSNull(), thread]
            topicFields[6] = [GoogleChatWire.array(created,1)]
            root = [[topicFields]]
        } else {
            let body = GoogleChatWire.bytes(100,GoogleChatWire.header) + GoogleChatWire.bytes(5,group) + GoogleChatWire.string(2,text) + GoogleChatWire.string(4,localID) + GoogleChatWire.number(8,1) + GoogleChatWire.bytes(9,GoogleChatWire.number(1,1)) + annotations
                + (topicAndMessageID.map { GoogleChatWire.string(7, $0) } ?? Data())
            let created = try await rpc("create_topic", body: body, account: account, cookies: cookies, readOnly: false)
            createdTopic = GoogleChatWire.array(created,1)
            root = [[GoogleChatWire.array(created,1)]]
        }
        if let sent = Self.parseMessages(root, account: account, conversation: conversation, selfID: selfID, allowEmptyBody: annotation != nil).first {
            return sent
        }
        if let topic = createdTopic {
            let id = GoogleChatWire.string(GoogleChatWire.array(topic,1),2)
            let time = GoogleChatWire.integer(topic,15)
            if !id.isEmpty, time > 0 {
                return Message(conversationID: conversation.id, accountID: account.id, providerID: .googleChat, remoteID: "gchat-\(id)", senderID: selfID, senderName: "You", body: text, timestamp: Date(timeIntervalSince1970: Double(time)/1_000_000), isOutgoing: true, threadID: id)
            }
        }
        throw ProviderError.protocolError("Google Chat did not return a confirmed sent message. Check the chat before retrying.")
    }

    public func sendAttachment(account: Account, conversation: Conversation, fileURL: URL, caption: String, replyTo: Message?, cookies: [String: String]) async throws -> Message {
        let state = try await session(account: account, cookies: cookies)
        _ = try GoogleChatWire.group(conversation.remoteID)
        let groupID = conversation.remoteID.split(separator: "/").last.map(String.init) ?? ""
        let resource = try fileURL.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
        let size = resource.fileSize ?? 0
        guard size > 0, size <= 200_000_000 else { throw ProviderError.protocolError("Google Chat attachment must be between 1 byte and 200 MB.") }
        let mime = resource.contentType?.preferredMIMEType ?? "application/octet-stream"
        guard !fileURL.lastPathComponent.contains(where: \.isNewline) else { throw ProviderError.protocolError("Invalid Google Chat attachment filename.") }
        let generatedID = withUnsafeBytes(of: UUID().uuid) { Data($0.prefix(8)) }.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let topic = replyTo?.threadID ?? generatedID
        var components = URLComponents(string: "https://chat.google.com/uploads")!
        components.queryItems = [URLQueryItem(name: "group_id", value: groupID), URLQueryItem(name: "topic_id", value: topic), URLQueryItem(name: "message_id", value: generatedID), URLQueryItem(name: "otr", value: "false"), URLQueryItem(name: "key", value: state.apiKey)]
        var start = request(components.url!, cookies: state.cookies)
        start.httpMethod = "POST"
        start.setValue("resumable", forHTTPHeaderField: "x-goog-upload-protocol")
        start.setValue("start", forHTTPHeaderField: "x-goog-upload-command")
        start.setValue(String(size), forHTTPHeaderField: "x-goog-upload-content-length")
        start.setValue(mime, forHTTPHeaderField: "x-goog-upload-content-type")
        start.setValue(fileURL.lastPathComponent, forHTTPHeaderField: "x-goog-upload-file-name")
        start.setValue(state.xsrf, forHTTPHeaderField: "x-framework-xsrf-token")
        let sapisid = state.cookies["SAPISID"] ?? state.cookies["__Secure-3PAPISID"] ?? state.cookies["__Secure-1PAPISID"]
        if let sapisid { start.setValue(GoogleChatDynamiteClient.sapisidHashHeader(sapisid: sapisid), forHTTPHeaderField: "Authorization") }
        let (_, response) = try await transport.data(for: start, delegate: GoogleChatUploadRedirectGuard())
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let raw = http.value(forHTTPHeaderField: "x-goog-upload-url"), let url = URL(string: raw),
              url.scheme == "https", url.host == "chat.google.com", url.user == nil, url.password == nil else {
            throw ProviderError.networkFailure("Google Chat could not start the attachment upload (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)).")
        }
        var upload = request(url, cookies: state.cookies)
        upload.httpMethod = "PUT"
        upload.timeoutInterval = 120
        upload.setValue("resumable", forHTTPHeaderField: "x-goog-upload-protocol")
        upload.setValue("upload, finalize", forHTTPHeaderField: "x-goog-upload-command")
        upload.setValue("0", forHTTPHeaderField: "x-goog-upload-offset")
        upload.setValue(mime, forHTTPHeaderField: "Content-Type")
        if let sapisid { upload.setValue(GoogleChatDynamiteClient.sapisidHashHeader(sapisid: sapisid), forHTTPHeaderField: "Authorization") }
        upload.setValue("base64", forHTTPHeaderField: "X-Goog-Encode-Response-If-Executable")
        let (data, finalized) = try await transport.upload(for: upload, fromFile: fileURL, delegate: GoogleChatUploadRedirectGuard())
        guard let finalHTTP = finalized as? HTTPURLResponse, (200..<300).contains(finalHTTP.statusCode) else {
            throw ProviderError.networkFailure("Google Chat attachment upload failed (HTTP \((finalized as? HTTPURLResponse)?.statusCode ?? 0)).")
        }
        let fields = try GoogleChatProtoResponse.decode(data, endpoint: "upload_metadata")
        guard !GoogleChatWire.string(fields, 1).isEmpty || !GoogleChatWire.string(fields, 9).isEmpty else {
            throw ProviderError.protocolError("Google Chat did not return an uploaded attachment reference.")
        }
        var metadata = String(data: data, encoding: .utf8).flatMap { Data(base64Encoded: $0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? data
        let annotationID = UUID().uuidString
        if GoogleChatWire.string(fields, 6).isEmpty { metadata += GoogleChatWire.string(6, annotationID) }
        let annotation = GoogleChatWire.number(1, 13) + GoogleChatWire.number(20, 1) + GoogleChatWire.string(9, annotationID) + GoogleChatWire.bytes(10, metadata)
        return try await send(account: account, conversation: conversation, text: caption, replyTo: replyTo, cookies: cookies, annotation: annotation, topicAndMessageID: generatedID)
    }

    public func markRead(account: Account, conversation: Conversation, messages: [Message], cookies: [String: String]) async throws {
        guard let latest = messages.map(\.timestamp).max() else { return }
        let body = GoogleChatWire.bytes(100,GoogleChatWire.header) + GoogleChatWire.bytes(1,try GoogleChatWire.group(conversation.remoteID)) + GoogleChatWire.number(2,UInt64(max(0,latest.timeIntervalSince1970 * 1_000_000)))
        _ = try await rpc("mark_group_readstate", body: body, account: account, cookies: cookies, readOnly: false)
    }

    public func editMessage(
        account: Account,
        conversation: Conversation,
        message: Message,
        newBody: String,
        cookies: [String: String]
    ) async throws {
        let rawMsgID = message.remoteID.hasPrefix("gchat-")
            ? String(message.remoteID.dropFirst(6))
            : message.remoteID
        guard !rawMsgID.isEmpty else {
            throw ProviderError.protocolError("Invalid Google Chat message identifier for edit.")
        }
        let group = try GoogleChatWire.group(conversation.remoteID)
        var topic = GoogleChatWire.bytes(3, group)
        if let thread = message.threadID, !thread.isEmpty {
            topic += GoogleChatWire.string(2, thread)
        }
        let messageID = GoogleChatWire.bytes(1, GoogleChatWire.bytes(4, topic)) + GoogleChatWire.string(2, rawMsgID)
        let body = GoogleChatWire.bytes(100, GoogleChatWire.header)
            + GoogleChatWire.bytes(1, messageID)
            + GoogleChatWire.string(2, newBody)
        _ = try await rpc("edit_message", body: body, account: account, cookies: cookies, readOnly: false)
    }

    public func updateReaction(
        account: Account,
        conversation: Conversation,
        message: Message,
        emoji: String,
        cookies: [String: String]
    ) async throws {
        let trimmedEmoji = emoji.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRemoval = trimmedEmoji.isEmpty
        let targetEmoji = isRemoval
            ? (message.reactions.first(where: \.isFromMe)?.emoji.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            : trimmedEmoji
        guard !targetEmoji.isEmpty else { return }

        let rawMsgID = message.remoteID.hasPrefix("gchat-")
            ? String(message.remoteID.dropFirst(6))
            : message.remoteID
        guard !rawMsgID.isEmpty else {
            throw ProviderError.protocolError("Invalid Google Chat message identifier for reaction.")
        }

        let group = try GoogleChatWire.group(conversation.remoteID)
        var topic = GoogleChatWire.bytes(3, group)
        if let thread = message.threadID, !thread.isEmpty {
            topic += GoogleChatWire.string(2, thread)
        }
        let messageID = GoogleChatWire.bytes(1, GoogleChatWire.bytes(4, topic)) + GoogleChatWire.string(2, rawMsgID)
        let emojiPayload = GoogleChatWire.string(1, targetEmoji)
        let option: UInt64 = isRemoval ? 2 : 1
        let body = GoogleChatWire.bytes(100, GoogleChatWire.header)
            + GoogleChatWire.bytes(1, messageID)
            + GoogleChatWire.bytes(2, emojiPayload)
            + GoogleChatWire.number(3, option)
        _ = try await rpc("update_reaction", body: body, account: account, cookies: cookies, readOnly: false)
    }

    private static func messageThreadID(_ fields: [Any], topic: [Any]) -> String? {
        let containerID = GoogleChatWire.string(GoogleChatWire.array(topic, 1), 2)
        if !containerID.isEmpty { return containerID }
        let parent = GoogleChatWire.array(GoogleChatWire.array(fields, 1), 1)
        let messageTopicID = GoogleChatWire.string(GoogleChatWire.array(parent, 4), 2)
        return messageTopicID.isEmpty ? nil : messageTopicID
    }

    static func parseMessages(_ root: [Any], account: Account, conversation: Conversation, selfID: String, allowEmptyBody: Bool = false) -> [Message] {
        var messages: [Message] = [], seen: Set<String> = []
        for topic in GoogleChatWire.array(root,1).compactMap({ $0 as? [Any] }) {
            let topicMessages = GoogleChatWire.array(topic,7).compactMap { $0 as? [Any] }
            var topicRootID: String?
            var topicRootSender: String?
            var topicRootPreview: String?
            for fields in topicMessages {
                let id = GoogleChatWire.string(GoogleChatWire.array(fields,1),2)
                let rawBody = GoogleChatWire.string(fields,10)
                let annotations = GoogleChatWire.array(fields,11).compactMap { $0 as? [Any] }
                let body = Self.enrichBodyWithAnnotations(rawBody, annotations: annotations)
                let sender = GoogleChatWire.array(fields,2)
                let senderID = GoogleChatWire.string(GoogleChatWire.array(sender,1),1)
                let time = GoogleChatWire.integer(fields,3)
                guard !id.isEmpty, (!body.isEmpty || allowEmptyBody), time > 0, seen.insert(id).inserted else { continue }
                let rawSenderName = GoogleChatWire.string(sender, 2).trimmingCharacters(in: .whitespacesAndNewlines)
                let fallbackSender = GoogleChatWire.string(sender, 3).trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedSenderName = senderID == selfID ? "You" : (!rawSenderName.isEmpty ? rawSenderName : fallbackSender)
                let mentions = Self.extractMentions(from: body, annotations: annotations)
                let reactions = Self.extractReactions(from: fields, selfID: selfID)
                let replyToID: String?
                let replyToSender: String?
                let replyToPreview: String?
                if let rootID = topicRootID, rootID != id {
                    replyToID = "gchat-\(rootID)"
                    replyToSender = topicRootSender
                    replyToPreview = topicRootPreview
                } else {
                    replyToID = nil
                    replyToSender = nil
                    replyToPreview = nil
                    topicRootID = id
                    topicRootSender = resolvedSenderName.isEmpty ? nil : resolvedSenderName
                    topicRootPreview = body.isEmpty ? nil : String(body.prefix(120))
                }
                messages.append(
                    Message(
                        conversationID: conversation.id,
                        accountID: account.id,
                        providerID: .googleChat,
                        remoteID: "gchat-\(id)",
                        senderID: senderID,
                        senderName: resolvedSenderName,
                        body: body,
                        timestamp: Date(timeIntervalSince1970: Double(time)/1_000_000),
                        isOutgoing: senderID == selfID,
                        replyToMessageID: replyToID,
                        replyToSenderName: replyToSender,
                        replyToPreview: replyToPreview,
                        threadID: Self.messageThreadID(fields, topic: topic),
                        reactions: reactions,
                        mentions: mentions
                    )
                )
            }
        }
        return applyingReadReceipts(root, to: messages, selfID: selfID).sorted { $0.timestamp < $1.timestamp }
    }

    private static func extractReactions(from fields: [Any], selfID: String) -> [MessageReaction] {
        let summaries = GoogleChatWire.array(fields, 21).compactMap { $0 as? [Any] }
        guard !summaries.isEmpty else { return [] }
        var result: [MessageReaction] = []
        for summary in summaries {
            let emojiMsg = GoogleChatWire.array(summary, 1)
            let emoji = GoogleChatWire.string(emojiMsg, 1).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !emoji.isEmpty else { continue }
            let count = max(1, Int(GoogleChatWire.integer(summary, 2)))
            let isMine = GoogleChatWire.integer(summary, 3) != 0
            let micros = GoogleChatWire.integer(summary, 4)
            let ts = micros > 0 ? Date(timeIntervalSince1970: Double(micros) / 1_000_000) : Date()
            for index in 0..<count {
                let fromMe = isMine && index == 0
                result.append(MessageReaction(
                    emoji: emoji,
                    senderID: fromMe ? selfID : "gchat-rx-\(emoji)-\(index)",
                    senderName: fromMe ? "You" : "",
                    isFromMe: fromMe,
                    timestamp: ts
                ))
            }
        }
        return result
    }

    private static func extractMentions(from body: String, annotations: [[Any]]) -> [MessageMention] {
        var result: [MessageMention] = []
        let nsBody = body as NSString
        // Extract structured mention annotations when present (field 5 = user mention metadata).
        for ann in annotations {
            let start = Int(GoogleChatWire.integer(ann, 2))
            let length = Int(GoogleChatWire.integer(ann, 3))
            let userMention = GoogleChatWire.array(ann, 5)
            let userID = GoogleChatWire.string(GoogleChatWire.array(userMention, 1), 1)
            guard !userID.isEmpty, start >= 0, length > 0, start + length <= nsBody.length else { continue }
            let display = nsBody.substring(with: NSRange(location: start, length: length))
            result.append(MessageMention(
                kind: .person,
                participantID: userID,
                displayName: display.hasPrefix("@") ? String(display.dropFirst()) : display,
                offset: start,
                length: length
            ))
        }
        if !result.isEmpty { return result }
        // Fallback: match plain "@First Last" tokens so contacts remain clickable.
        let pattern = "@([A-Z][a-zA-Z0-9._-]+(?:\\s+[A-Z][a-zA-Z0-9._-]+)?)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        for match in regex.matches(in: body, range: NSRange(location: 0, length: nsBody.length)) {
            let fullRange = match.range
            let nameRange = match.range(at: 1)
            guard nameRange.location != NSNotFound else { continue }
            let name = nsBody.substring(with: nameRange)
            result.append(MessageMention(
                kind: .person,
                participantID: name,
                displayName: name,
                offset: fullRange.location,
                length: fullRange.length
            ))
        }
        return result
    }

    private static func applyingReadReceipts(_ root: [Any], to input: [Message], selfID: String) -> [Message] {
        var messages = input
        // Read receipts are part of the same typed list_topics response (field 6).
        let receipt = GoogleChatWire.array(root, 6)
        let enabledFlag = receipt.first
        let explicitlyDisabled = (enabledFlag as? Bool == false)
            || ((enabledFlag as? NSNumber).map { $0.intValue == 0 } ?? false)
        let receiptEntries = GoogleChatWire.array(receipt, 2).compactMap { $0 as? [Any] }
        let readTime = receiptEntries.filter { entry in
            let userFieldID = GoogleChatWire.string(GoogleChatWire.array(GoogleChatWire.array(entry, 3), 1), 1)
            let directUserID = GoogleChatWire.string(GoogleChatWire.array(entry, 1), 1)
            let readerID = !userFieldID.isEmpty ? userFieldID : directUserID
            return readerID != selfID
        }.map { GoogleChatWire.integer($0, 2) }.max() ?? 0
        if !explicitlyDisabled, readTime > 0 {
            let readCutoff = Double(readTime) / 1_000_000
            for index in messages.indices where messages[index].isOutgoing && messages[index].timestamp.timeIntervalSince1970 <= readCutoff {
                messages[index] = messages[index].updatingDeliveryStatus(.read)
            }
        }
        return messages
    }

    static func enrichBodyWithAnnotations(_ body: String, annotations: [[Any]]) -> String {
        guard !annotations.isEmpty else { return body }

        struct LinkSpan {
            let startIndex: Int
            let length: Int
            let label: String
            let url: String
        }

        var spanLinks: [LinkSpan] = []
        var trailingLinks: [(label: String, url: String)] = []

        for ann in annotations {
            let startIndex = Int(GoogleChatWire.integer(ann, 2))
            let length = Int(GoogleChatWire.integer(ann, 3))

            var resolvedLabel = ""
            var resolvedURL = ""

            let drive = GoogleChatWire.array(ann, 4)
            let driveID = GoogleChatWire.string(drive, 1)
            if !driveID.isEmpty {
                resolvedURL = "https://drive.google.com/open?id=\(driveID)"
                let driveTitle = GoogleChatWire.string(drive, 2)
                resolvedLabel = driveTitle.isEmpty ? "Google Drive Document" : driveTitle
            } else {
                let urlMeta = GoogleChatWire.array(ann, 7)
                let rawURL = GoogleChatWire.string(GoogleChatWire.array(urlMeta, 7), 1)
                if !rawURL.isEmpty {
                    resolvedURL = rawURL
                    let urlTitle = GoogleChatWire.string(urlMeta, 1)
                    resolvedLabel = urlTitle.isEmpty ? rawURL : urlTitle
                } else {
                    let upload = GoogleChatWire.array(ann, 10)
                    let clonedDriveID = GoogleChatWire.string(upload, 9)
                    if !clonedDriveID.isEmpty {
                        resolvedURL = "https://drive.google.com/open?id=\(clonedDriveID)"
                        let name = GoogleChatWire.string(upload, 3)
                        resolvedLabel = name.isEmpty ? "Document" : name
                    }
                }
            }

            guard !resolvedURL.isEmpty else { continue }
            if length > 0 {
                spanLinks.append(LinkSpan(startIndex: startIndex, length: length, label: resolvedLabel, url: resolvedURL))
            } else {
                trailingLinks.append((resolvedLabel, resolvedURL))
            }
        }

        let mutable = NSMutableString(string: body)
        for span in spanLinks.sorted(by: { $0.startIndex > $1.startIndex }) {
            let range = NSRange(location: span.startIndex, length: span.length)
            guard range.location >= 0, range.location + range.length <= mutable.length else {
                trailingLinks.append((span.label, span.url))
                continue
            }
            let anchor = mutable.substring(with: range)
            let trimmedAnchor = anchor.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedAnchor.isEmpty {
                trailingLinks.append((span.label, span.url))
                continue
            }
            if !trimmedAnchor.contains("://") && !trimmedAnchor.hasPrefix("[") {
                mutable.replaceCharacters(in: range, with: "[\(anchor)](\(span.url))")
            }
        }

        var result = mutable as String
        for item in trailingLinks where !result.contains(item.url) {
            if !result.isEmpty { result += "\n" }
            result += "[\(item.label)](\(item.url))"
        }
        return result
    }
}

private final class GoogleChatUploadRedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
