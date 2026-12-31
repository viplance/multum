import Foundation
import CryptoKit
import UniformTypeIdentifiers
import MultumCore
import OSLog

/// Direct Swift client for Microsoft Teams' internal `chatsvc` REST/JSON protocol
/// (`https://teams.cloud.microsoft/api/chatsvc/<region>/v1` or `*.ng.msg.teams.microsoft.com/v1`),
/// using the `skypetoken` extracted during authenticated sign-in.
public enum TeamsChatServiceClient: Sendable {
    private static let logger = Logger(subsystem: "enotix.MultumChat", category: "TeamsChatService")
    public static let defaultBaseURL = "https://teams.cloud.microsoft/api/chatsvc/amer/v1"

    public static func openDirectConversation(account: Account, participant: Message, credentials: AccountCredentials) async throws -> Conversation {
        guard let token = skypeToken(from: credentials), let own = selfMRI(from: credentials),
              participant.senderID.hasPrefix("8:"), participant.senderID != own else {
            throw ProviderError.protocolError("Teams personal chat requires two user identities.")
        }
        let payload: [String: Any] = [
            "members": [["id": own, "role": "Admin"], ["id": participant.senderID, "role": "Admin"]],
            "properties": ["threadType": "chat", "fixedRoster": true, "uniquerosterthread": true]
        ]
        let (data, response) = try await performRequestResponse(
            url: URL(string: baseURL(from: credentials) + "/threads")!, method: "POST", token: token, jsonBody: payload
        )
        let remoteID = try createdThreadID(data: data, location: response?.value(forHTTPHeaderField: "Location"))
        return try directConversation(account: account, participant: participant, remoteID: remoteID)
    }

    static func createdThreadID(data: Data, location: String?) throws -> String {
        if let location, let range = location.range(of: "/threads/") {
            let tail = String(location[range.upperBound...]).components(separatedBy: "?")[0]
            if let id = tail.removingPercentEncoding, !id.isEmpty, !id.contains("/") { return id }
        }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let id = json["id"] as? String, !id.isEmpty { return id }
        throw ProviderError.protocolError("Teams did not return the personal chat identifier.")
    }

    public static func hasNativeToken(_ credentials: AccountCredentials) -> Bool {
        skypeToken(from: credentials) != nil
    }

    public static func skypeToken(from credentials: AccountCredentials) -> String? {
        let raw = credentials.cookies["_teams_skypetoken"]
            ?? credentials.secrets["skypeToken"]
            ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func baseURL(from credentials: AccountCredentials) -> String {
        let raw = (credentials.cookies["_teams_chatsvc_url"]
            ?? credentials.secrets["chatsvcURL"]
            ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if raw.hasPrefix("https://") {
            return raw
        }
        return defaultBaseURL
    }

    public static func selfMRI(from credentials: AccountCredentials) -> String? {
        let raw = (credentials.cookies["_teams_user_mri"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.isEmpty {
            return raw
        }
        if let token = skypeToken(from: credentials) {
            return extractMRIFromJWT(token)
        }
        return nil
    }

    public static func mtToken(from credentials: AccountCredentials) -> String? {
        let raw = (credentials.cookies["_teams_mt_token"]
            ?? credentials.secrets["accessToken"]
            ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? nil : raw
    }

    public static func mtBaseURL(from credentials: AccountCredentials) -> String? {
        let raw = (credentials.cookies["_teams_mt_url"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return raw.hasPrefix("https://") ? raw : nil
    }

    public static func graphToken(from credentials: AccountCredentials) -> String? {
        let raw = (credentials.cookies["_teams_graph_token"]
            ?? credentials.secrets["accessToken"]
            ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? nil : raw
    }

    public static func presenceToken(from credentials: AccountCredentials) -> String? {
        let raw = (credentials.cookies["_teams_presence_token"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? nil : raw
    }

    private static func regionFromBaseURL(_ baseURL: String) -> String? {
        let lower = baseURL.lowercased()
        if let range = lower.range(of: "/api/chatsvc/") {
            let tail = lower[range.upperBound...]
            if let region = tail.split(separator: "/").first, !region.isEmpty {
                return String(region)
            }
        }
        if let host = URL(string: lower)?.host {
            let parts = host.split(separator: ".")
            if parts.count >= 4, parts[1] == "ng", parts[2] == "msg" {
                return String(parts[0])
            }
        }
        return nil
    }

    private struct CachedGroupCount: Sendable { let count: Int?; let checkedAt: Date }
    private actor GroupCountCache {
        var entries: [String: CachedGroupCount] = [:]
        func get(_ key: String) -> CachedGroupCount? { entries[key] }
        func set(_ key: String, count: Int?) { entries[key] = CachedGroupCount(count: count, checkedAt: Date()) }
    }
    private static let groupCountCache = GroupCountCache()

    static func participantCount(from item: [String: Any]) -> Int? {
        let properties = item["threadProperties"] as? [String: Any]
        for raw in [item["memberCount"], properties?["memberCount"]] {
            let count = raw as? Int ?? Int(raw as? String ?? "")
            if let count, count > 0 { return count }
        }
        guard item["members@odata.nextLink"] == nil, item["nextLink"] == nil,
              let members = item["members"] as? [[String: Any]], !members.isEmpty else { return nil }
        let ids = members.compactMap { ($0["mri"] ?? $0["id"] ?? $0["userId"]) as? String }.filter { !$0.isEmpty }
        return ids.count == members.count ? Set(ids).count : nil
    }

    private static func fetchGroupParticipantCount(account: Account, remoteID: String, base: String, token: String) async -> Int? {
        let key = account.id.uuidString + ":" + remoteID
        let cached = await groupCountCache.get(key)
        if let cached, Date().timeIntervalSince(cached.checkedAt) < 300 { return cached.count }
        // The conversation list may omit members; the detail endpoint includes the roster.
        guard let escaped = remoteID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(base)/users/ME/conversations/\(escaped)?view=msnp24Equivalent") else { return nil }
        do {
            let data = try await performRequest(url: url, method: "GET", token: token)
            guard let item = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            let count = participantCount(from: item)
            await groupCountCache.set(key, count: count)
            return count
        } catch {
            await groupCountCache.set(key, count: cached?.count)
            return cached?.count
        }
    }

    // MARK: - Network Operations

    static func fetchInbox(account: Account, credentials: AccountCredentials) async throws -> TeamsInboxSnapshot {
        guard let token = skypeToken(from: credentials),
              let url = URL(string: "\(baseURL(from: credentials))/users/ME/conversations?view=msnp24Equivalent&pageSize=50&startTime=0&targetType=Passport%7CSkype%7CLync%7CThread%7CPSTN") else {
            throw ProviderError.missingCredentials("Microsoft Teams session is missing.")
        }
        let data = try await performRequest(url: url, method: "GET", token: token)
        return try parseInbox(data, accountID: account.id, selfMRI: selfMRI(from: credentials))
    }

    static func parseInbox(_ data: Data, accountID: UUID, selfMRI: String?) throws -> TeamsInboxSnapshot {
        let metadata = parseConversationsWithMetadata(data, accountID: accountID, selfMRI: selfMRI)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        var lastMessages: [String: Data] = [:]
        var activities: [String: Data] = [:]
        for item in (json?["conversations"] as? [[String: Any]]) ?? [] {
            if let remoteID = item["id"] as? String {
                activities[remoteID] = try JSONSerialization.data(withJSONObject: [
                    "properties": item["properties"] ?? [:],
                    "version": item["version"] ?? NSNull(),
                    "lastMessage": item["lastMessage"] ?? [:]
                ], options: .sortedKeys)
            }
            if let remoteID = item["id"] as? String, let message = item["lastMessage"] as? [String: Any] {
                lastMessages[remoteID] = try JSONSerialization.data(withJSONObject: ["messages": [message]])
            }
        }
        return TeamsInboxSnapshot(conversations: metadata.map(\.conversation), lastMessages: lastMessages,
            peerMRIs: Dictionary(metadata.compactMap { entry in
                guard !entry.conversation.isGroup, let peer = entry.peerMRI else { return nil }
                return (entry.conversation.remoteID, peer)
            }, uniquingKeysWith: { first, _ in first }), activities: activities)
    }

    public static func syncConversations(
        account: Account,
        credentials: AccountCredentials
    ) async throws -> [Conversation] {
        guard let token = skypeToken(from: credentials) else { return [] }
        let base = baseURL(from: credentials)
        guard let url = URL(
            string: "\(base)/users/ME/conversations?view=msnp24Equivalent&pageSize=50&startTime=0&targetType=Passport%7CSkype%7CLync%7CThread%7CPSTN"
        ) else {
            return []
        }

        let data = try await performRequest(url: url, method: "GET", token: token)
        var parsed = parseConversationsJSONWithMetadata(data, accountID: account.id, selfMRI: selfMRI(from: credentials))
        let bearer = mtToken(from: credentials)
        let graph = graphToken(from: credentials)
        let mtURL = mtBaseURL(from: credentials)
        let region = regionFromBaseURL(base)
        let cookies = cookieHeader(from: credentials)
        var loadedCount = 0
        let groups = parsed.indices.filter { parsed[$0].conversation.isGroup && parsed[$0].conversation.participantCount == nil }
        for start in stride(from: 0, to: groups.count, by: 4) {
            await withTaskGroup(of: (Int, Int?).self) { tasks in
                for index in groups[start..<min(start + 4, groups.count)] {
                    let remoteID = parsed[index].conversation.remoteID
                    tasks.addTask { (index, await fetchGroupParticipantCount(account: account, remoteID: remoteID, base: base, token: token)) }
                }
                for await (index, count) in tasks { parsed[index].conversation.participantCount = count }
            }
        }

        await withTaskGroup(of: (Int, String?).self) { group in
            for idx in parsed.indices {
                let entry = parsed[idx]
                group.addTask {
                    let cached = await fetchAndCacheAvatar(
                        accountID: account.id,
                        conversationID: entry.conversation.remoteID,
                        selfMRI: selfMRI(from: credentials),
                        title: entry.conversation.title,
                        pictureURL: entry.pictureURL,
                        peerMRI: entry.peerMRI,
                        isGroup: entry.conversation.isGroup,
                        skypeToken: token,
                        mtToken: bearer,
                        graphToken: graph,
                        mtBaseURL: mtURL,
                        region: region,
                        cookieHeader: cookies
                    )
                    return (idx, cached)
                }
            }
            for await (idx, cachedURL) in group {
                if let cachedURL {
                    parsed[idx].conversation.avatarURL = cachedURL
                    loadedCount += 1
                }
            }
        }
        let presencesToken = presenceToken(from: credentials)
        let peerMRIs = Array(Set(parsed.compactMap { entry -> String? in
            guard !entry.conversation.isGroup, let mri = entry.peerMRI, !mri.isEmpty else { return nil }
            return mri
        }))
        var presenceCount = 0
        if !peerMRIs.isEmpty {
            let presences = await fetchPresences(
                mris: peerMRIs,
                skypeToken: token,
                mtToken: bearer,
                graphToken: graph,
                presenceToken: presencesToken,
                cookieHeader: cookies
            )
            presenceCount = presences.count
            let lowerPresences = Dictionary(
                presences.map { ($0.key.lowercased(), $0.value) },
                uniquingKeysWith: { first, _ in first }
            )
            for idx in parsed.indices {
                if !parsed[idx].conversation.isGroup,
                   let mri = parsed[idx].peerMRI,
                   let presence = lowerPresences[mri.lowercased()] {
                    parsed[idx].conversation.presence = presence
                }
            }
        }

        logger.info("Teams syncConversations: \(parsed.count) chats, \(loadedCount) avatars cached, \(presenceCount)/\(peerMRIs.count) presences (mtToken=\(bearer != nil), graph=\(graph != nil), presence=\(presencesToken != nil), mtURL=\(mtURL != nil), region=\(region ?? "none", privacy: .public))")

        return parsed.map(\.conversation)
    }

    public static func fetchPresences(
        mris: [String],
        skypeToken: String,
        mtToken: String?,
        graphToken: String?,
        presenceToken: String? = nil,
        cookieHeader: String? = nil
    ) async -> [String: UserPresence] {
        guard !mris.isEmpty else { return [:] }
        let body = mris.map { ["mri": $0] }
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return [:] }

        let endpoints = [
            "https://presence.teams.microsoft.com/v1/presence/getpresence/",
            "https://teams.cloud.microsoft/api/presence/v1/presence/getpresence/",
            "https://presence.teams.live.com/v1/presence/getpresence/"
        ]
        var authAttempts: [(label: String, cloudMicrosoftOnly: Bool, headers: [(String, String)])] = []
        if let presenceToken, !presenceToken.isEmpty {
            authAttempts.append(("presenceBearer", false, [("Authorization", "Bearer \(presenceToken)")]))
        }
        if let mtToken, !mtToken.isEmpty {
            authAttempts.append(("mtBearer", false, [("Authorization", "Bearer \(mtToken)")]))
        }
        if let cookieHeader, !cookieHeader.isEmpty {
            authAttempts.append(("cookie", true, [("Cookie", cookieHeader), ("Referer", "https://teams.cloud.microsoft/")]))
        }
        if let graphToken, !graphToken.isEmpty {
            authAttempts.append(("graphBearer", false, [("Authorization", "Bearer \(graphToken)")]))
        }
        if !skypeToken.isEmpty {
            authAttempts.append(("skypeToken", false, [("x-skypetoken", skypeToken)]))
        }

        var lastFailures: [String] = []
        for endpoint in endpoints {
            guard let url = URL(string: endpoint) else { continue }
            let isCloudMicrosoft = url.host?.lowercased().hasSuffix("teams.cloud.microsoft") == true
            for attempt in authAttempts {
                if attempt.cloudMicrosoftOnly && !isCloudMicrosoft { continue }
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 10
                req.httpBody = bodyData
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.setValue("application/json", forHTTPHeaderField: "Accept")
                for (headerName, headerValue) in attempt.headers {
                    req.setValue(headerValue, forHTTPHeaderField: headerName)
                }
                // Presence redirects to an account's regional server with HTTP 301.
                // URLSession otherwise changes POST to GET and drops the bearer token.
                let redirectDelegate = TeamsPresenceRedirectDelegate(request: req)
                guard let (data, resp) = try? await URLSession.shared.data(for: req, delegate: redirectDelegate),
                      let http = resp as? HTTPURLResponse else {
                    lastFailures.append("\(url.host ?? "?")/\(attempt.label)=neterr")
                    continue
                }
                guard (200..<300).contains(http.statusCode) else {
                    lastFailures.append("\(url.host ?? "?")/\(attempt.label)=\(http.statusCode)")
                    continue
                }
                let parsed = parsePresenceJSON(data)
                if !parsed.isEmpty {
                    return parsed
                }
                lastFailures.append("\(url.host ?? "?")/\(attempt.label)=200-empty")
            }
        }

        if let graphToken, !graphToken.isEmpty {
            let graphPresences = await fetchGraphPresences(mris: mris, graphToken: graphToken)
            if !graphPresences.isEmpty {
                return graphPresences
            }
            lastFailures.append("graph/getPresencesByUserId=empty")
        }

        if !lastFailures.isEmpty {
            logger.info("Teams fetchPresences failed (\(lastFailures.joined(separator: ", "), privacy: .public))")
        }
        return [:]
    }

    public static func fetchGraphPresences(mris: [String], graphToken: String) async -> [String: UserPresence] {
        var mriByUUID: [String: String] = [:]
        var uuids: [String] = []
        for mri in mris {
            let rawID = extractMRI(from: mri)
                .replacingOccurrences(of: "8:orgid:", with: "")
                .replacingOccurrences(of: "8:live:", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawID.isEmpty, UUID(uuidString: rawID) != nil else { continue }
            let key = rawID.lowercased()
            if mriByUUID[key] == nil {
                mriByUUID[key] = mri
                uuids.append(rawID)
            }
        }
        guard !uuids.isEmpty,
              let url = URL(string: "https://graph.microsoft.com/v1.0/communications/getPresencesByUserId") else {
            return [:]
        }
        var combined: [String: UserPresence] = [:]
        for start in stride(from: 0, to: uuids.count, by: 650) {
            let chunk = Array(uuids[start..<min(start + 650, uuids.count)])
            guard let bodyData = try? JSONSerialization.data(withJSONObject: ["ids": chunk]) else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 10
            req.httpBody = bodyData
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("Bearer \(graphToken)", forHTTPHeaderField: "Authorization")
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                continue
            }
            for (mri, presence) in parseGraphPresenceJSON(data, mriByUUID: mriByUUID) {
                combined[mri] = presence
            }
        }
        return combined
    }

    public static func parseGraphPresenceJSON(_ data: Data, mriByUUID: [String: String]) -> [String: UserPresence] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["value"] as? [[String: Any]] else {
            return [:]
        }
        var result: [String: UserPresence] = [:]
        for item in items {
            guard let id = (item["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.isEmpty,
                  let mri = mriByUUID[id.lowercased()],
                  let availability = item["availability"] as? String,
                  let mapped = mapTeamsAvailability(availability) else { continue }
            result[mri] = mapped
        }
        return result
    }

    public static func parsePresenceJSON(_ data: Data) -> [String: UserPresence] {
        let rawObj = try? JSONSerialization.jsonObject(with: data)
        let items: [[String: Any]]
        if let arr = rawObj as? [[String: Any]] {
            items = arr
        } else if let dict = rawObj as? [String: Any],
                  let arr = (dict["presences"] as? [[String: Any]]) ?? (dict["value"] as? [[String: Any]]) {
            items = arr
        } else {
            return [:]
        }
        var result: [String: UserPresence] = [:]
        for item in items {
            guard let mri = item["mri"] as? String, !mri.isEmpty else { continue }
            let presenceObj = item["presence"] as? [String: Any]
            let availability = (presenceObj?["availability"] as? String)
                ?? (item["availability"] as? String)
                ?? ""
            if let mapped = mapTeamsAvailability(availability) {
                result[mri] = mapped
            }
        }
        return result
    }

    private static func mapTeamsAvailability(_ raw: String) -> UserPresence? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "available", "availableidle":
            return .online
        case "away", "berightback":
            return .away
        case "busy", "busyidle", "donotdisturb", "inacall", "inameeting", "presenting", "focusing", "urgentinterruptionsonly":
            return .busy
        case "offline", "presenceunknown":
            return .offline
        default:
            return nil
        }
    }

    public static func syncMessages(
        account: Account,
        conversation: Conversation,
        credentials: AccountCredentials
    ) async throws -> [Message] {
        guard let token = skypeToken(from: credentials) else { return [] }
        let base = baseURL(from: credentials)
        let convID = normalizeConversationID(conversation.remoteID)
        let encodedID = encodePathSegment(convID)
        guard !encodedID.isEmpty,
              let url = URL(
                  string: "\(base)/users/ME/conversations/\(encodedID)/messages?view=msnp24Equivalent%7CsupportsMessageProperties&pageSize=50"
              ) else {
            return []
        }

        let data = try await performRequest(url: url, method: "GET", token: token)
        return parseMessagesJSON(data, conversation: conversation, account: account, selfMRI: selfMRI(from: credentials))
    }

    public static func sendMessage(
        account: Account,
        conversation: Conversation,
        body: String,
        replyTo: Message?,
        credentials: AccountCredentials
    ) async throws -> Message {
        guard let token = skypeToken(from: credentials) else {
            throw ProviderError.missingCredentials("Microsoft Teams session token is missing.")
        }
        let base = baseURL(from: credentials)
        let baseConvID = normalizeConversationID(conversation.remoteID)
        let isChannelReply = replyTo != nil
            && !(replyTo?.remoteID.isEmpty ?? true)
            && baseConvID.lowercased().contains("@thread.tacv2")
            && !baseConvID.lowercased().contains(";messageid=")
        let convID: String
        if isChannelReply, let replyTo {
            var threadRoot = replyTo.threadID?.trimmingCharacters(in: .whitespacesAndNewlines)
            if threadRoot?.isEmpty != false {
                let recent = (try? await syncMessages(account: account, conversation: conversation, credentials: credentials)) ?? []
                threadRoot = recent.first(where: { $0.remoteID == replyTo.remoteID })?.threadID
            }
            let effectiveRoot = (threadRoot?.isEmpty == false) ? threadRoot! : replyTo.remoteID
            convID = "\(baseConvID);messageid=\(effectiveRoot)"
        } else {
            convID = baseConvID
        }
        let encodedID = encodePathSegment(convID)
        guard !encodedID.isEmpty,
              let url = URL(string: "\(base)/users/ME/conversations/\(encodedID)/messages") else {
            throw ProviderError.protocolError("Invalid Teams conversation identifier: \(conversation.remoteID)")
        }

        let clientID = "\(Int64(Date().timeIntervalSince1970 * 1000))"
        let escapedBody = escapeHTML(body).replacingOccurrences(of: "\n", with: "<br/>")
        let htmlContent: String
        if let replyTo, !replyTo.remoteID.isEmpty {
            let quotePreview = replyTo.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Message"
                : replyTo.body
            htmlContent = """
            <blockquote itemtype="http://schema.skype.com/Reply" itemid="\(escapeHTML(replyTo.remoteID))">\
            <strong itemprop="mri" itemid="\(escapeHTML(replyTo.senderID))">\(escapeHTML(replyTo.senderName))</strong>\
            <p itemprop="preview">\(escapeHTML(quotePreview))</p>\
            </blockquote><p>\(escapedBody)</p>
            """
        } else {
            htmlContent = escapedBody
        }

        var payload: [String: Any] = [
            "content": htmlContent,
            "messagetype": "RichText/Html",
            "contenttype": "text",
            "clientmessageid": clientID,
            "imdisplayname": account.displayName.isEmpty ? "You" : account.displayName
        ]
        if !isChannelReply, let replyTo, !replyTo.remoteID.isEmpty {
            payload["properties"] = ["quoteMessageId": replyTo.remoteID]
        }

        let data = try await performRequest(url: url, method: "POST", token: token, jsonBody: payload)
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let arrivalMillis = (json["OriginalArrivalTime"] as? Double)
            ?? (json["arrivalTime"] as? Double)
        let remoteID = try sentMessageID(json, arrivalMillis: arrivalMillis)
        let timestamp = arrivalMillis.map { Date(timeIntervalSince1970: $0 / 1000.0) } ?? Date()

        return Message(
            conversationID: conversation.id,
            accountID: account.id,
            providerID: .teams,
            remoteID: remoteID,
            senderID: selfMRI(from: credentials) ?? account.accountIdentifier,
            senderName: "You",
            body: body,
            timestamp: timestamp,
            isOutgoing: true,
            deliveryStatus: .sent,
            replyToMessageID: replyTo?.remoteID,
            replyToSenderName: replyTo?.senderName,
            replyToPreview: replyTo?.body
        )
    }

    public struct TeamsStickerItem: Identifiable, Hashable, Sendable {
        public let id: String
        public let label: String
        public let emoji: String
        public let imageURL: String?

        public init(id: String, label: String, emoji: String, imageURL: String? = nil) {
            self.id = id
            self.label = label
            self.emoji = emoji
            self.imageURL = imageURL
        }
    }

    public static let builtInStickers: [TeamsStickerItem] = [
        TeamsStickerItem(id: "like", label: "Like", emoji: "👍", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/like/default/100_f.png"),
        TeamsStickerItem(id: "heart", label: "Heart", emoji: "❤️", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/heart/default/100_f.png"),
        TeamsStickerItem(id: "clap", label: "Clap", emoji: "👏", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/clap/default/100_f.png"),
        TeamsStickerItem(id: "party", label: "Party", emoji: "🎉", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/party/default/100_f.png"),
        TeamsStickerItem(id: "fire", label: "Fire", emoji: "🔥", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/fire/default/100_f.png"),
        TeamsStickerItem(id: "laugh", label: "Laugh", emoji: "😂", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/laugh/default/100_f.png"),
        TeamsStickerItem(id: "smile", label: "Smile", emoji: "🙂", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/smile/default/100_f.png"),
        TeamsStickerItem(id: "wink", label: "Wink", emoji: "😉", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/wink/default/100_f.png"),
        TeamsStickerItem(id: "cool", label: "Cool", emoji: "😎", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/cool/default/100_f.png"),
        TeamsStickerItem(id: "star", label: "Star", emoji: "⭐", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/star/default/100_f.png"),
        TeamsStickerItem(id: "think", label: "Think", emoji: "🤔", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/think/default/100_f.png"),
        TeamsStickerItem(id: "salute", label: "Salute", emoji: "🫡", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/salute/default/100_f.png"),
        TeamsStickerItem(id: "muscle", label: "Muscle", emoji: "💪", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/muscle/default/100_f.png"),
        TeamsStickerItem(id: "coffee", label: "Coffee", emoji: "☕", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/coffee/default/100_f.png"),
        TeamsStickerItem(id: "hi", label: "Hi", emoji: "👋", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/hi/default/100_f.png"),
        TeamsStickerItem(id: "hug", label: "Hug", emoji: "🤗", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/hug/default/100_f.png"),
        TeamsStickerItem(id: "dance", label: "Dance", emoji: "💃", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/dance/default/100_f.png"),
        TeamsStickerItem(id: "unicorn", label: "Unicorn", emoji: "🦄", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/unicorn/default/100_f.png"),
        TeamsStickerItem(id: "cat", label: "Cat", emoji: "🐱", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/cat/default/100_f.png"),
        TeamsStickerItem(id: "dog", label: "Dog", emoji: "🐶", imageURL: "https://statics.teams.cdn.office.net/evergreen-assets/personal-expressions/v2/assets/emoticons/dog/default/100_f.png")
    ]

    public static func sendSticker(
        account: Account,
        conversation: Conversation,
        sticker: TeamsStickerItem,
        credentials: AccountCredentials
    ) async throws -> Message {
        guard let token = skypeToken(from: credentials) else {
            throw ProviderError.missingCredentials("Microsoft Teams session token is missing.")
        }
        let base = baseURL(from: credentials)
        let convID = normalizeConversationID(conversation.remoteID)
        let encodedID = encodePathSegment(convID)
        guard !encodedID.isEmpty,
              let url = URL(string: "\(base)/users/ME/conversations/\(encodedID)/messages") else {
            throw ProviderError.protocolError("Invalid Teams conversation identifier: \(conversation.remoteID)")
        }

        let clientID = "\(Int64(Date().timeIntervalSince1970 * 1000))"
        let htmlContent: String
        let attachments: [MessageAttachment]
        let fallbackBody: String
        if let imageURL = sticker.imageURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !imageURL.isEmpty {
            htmlContent = "<p><img src=\"\(escapeHTML(imageURL))\" alt=\"\(escapeHTML(sticker.label))\" itemtype=\"http://schema.skype.com/Sticker\" /></p>"
            attachments = [MessageAttachment(filename: "sticker.png", mimeType: "image/png", remotePayload: imageURL)]
            fallbackBody = "🖼️ Sticker"
        } else {
            htmlContent = "<p>\(escapeHTML(sticker.emoji))</p>"
            attachments = []
            fallbackBody = sticker.emoji
        }

        let payload: [String: Any] = [
            "content": htmlContent,
            "messagetype": "RichText/Html",
            "contenttype": "text",
            "clientmessageid": clientID,
            "imdisplayname": account.displayName.isEmpty ? "You" : account.displayName
        ]

        let data = try await performRequest(url: url, method: "POST", token: token, jsonBody: payload)
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let arrivalMillis = (json["OriginalArrivalTime"] as? Double)
            ?? (json["arrivalTime"] as? Double)
        let remoteID = try sentMessageID(json, arrivalMillis: arrivalMillis)
        let timestamp = arrivalMillis.map { Date(timeIntervalSince1970: $0 / 1000.0) } ?? Date()

        return Message(
            conversationID: conversation.id,
            accountID: account.id,
            providerID: .teams,
            remoteID: remoteID,
            senderID: selfMRI(from: credentials) ?? account.accountIdentifier,
            senderName: "You",
            body: fallbackBody,
            timestamp: timestamp,
            isOutgoing: true,
            deliveryStatus: .sent,
            attachments: attachments
        )
    }

    static func sentMessageID(_ json: [String: Any], arrivalMillis: Double?) throws -> String {
        if let id = json["id"] as? String, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return id }
        if let id = json["id"] as? NSNumber { return id.stringValue }
        if let arrivalMillis { return String(Int64(arrivalMillis)) }
        throw ProviderError.protocolError("Teams did not return a message identifier. Refresh the chat before retrying.")
    }

    public static func toggleReaction(
        emoji: String,
        on message: Message,
        in conversation: Conversation,
        credentials: AccountCredentials
    ) async throws {
        guard let token = skypeToken(from: credentials) else {
            throw ProviderError.missingCredentials("Microsoft Teams session token is missing.")
        }
        let base = baseURL(from: credentials)
        let convID = encodePathSegment(normalizeConversationID(conversation.remoteID))
        let msgID = encodePathSegment(message.remoteID)
        guard !convID.isEmpty, !msgID.isEmpty,
              let url = URL(string: "\(base)/users/ME/conversations/\(convID)/messages/\(msgID)/properties?name=emotions") else {
            throw ProviderError.protocolError("Invalid Teams message or conversation identifier.")
        }

        if emoji.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let previousKeys = message.reactions.filter(\.isFromMe).map { emotionKey(for: $0.emoji) }
            let keyToRemove = previousKeys.first ?? "like"
            let payload: [String: Any] = ["emotions": ["key": keyToRemove]]
            _ = try await performRequest(url: url, method: "DELETE", token: token, jsonBody: payload)
        } else {
            let key = emotionKey(for: emoji)
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let payload: [String: Any] = ["emotions": ["key": key, "value": nowMs]]
            _ = try await performRequest(url: url, method: "PUT", token: token, jsonBody: payload)
        }
    }

    public static func deleteMessage(
        _ message: Message,
        in conversation: Conversation,
        credentials: AccountCredentials
    ) async throws {
        guard let token = skypeToken(from: credentials) else { return }
        let base = baseURL(from: credentials)
        let convID = encodePathSegment(normalizeConversationID(conversation.remoteID))
        let msgID = encodePathSegment(message.remoteID)
        guard !convID.isEmpty, !msgID.isEmpty,
              let url = URL(string: "\(base)/users/ME/conversations/\(convID)/messages/\(msgID)") else {
            return
        }
        _ = try await performRequest(url: url, method: "DELETE", token: token)
    }

    public static func editMessage(
        _ message: Message,
        in conversation: Conversation,
        newBody: String,
        credentials: AccountCredentials
    ) async throws {
        guard let token = skypeToken(from: credentials) else {
            throw ProviderError.missingCredentials("Microsoft Teams session token is missing.")
        }
        let base = baseURL(from: credentials)
        let convID = encodePathSegment(normalizeConversationID(conversation.remoteID))
        let msgID = encodePathSegment(message.remoteID)
        guard !convID.isEmpty, !msgID.isEmpty,
              let url = URL(string: "\(base)/users/ME/conversations/\(convID)/messages/\(msgID)") else {
            throw ProviderError.protocolError("Invalid Teams message identifier.")
        }
        let payload: [String: Any] = [
            "content": newBody,
            "messagetype": "Text",
            "contenttype": "text"
        ]
        _ = try await performRequest(url: url, method: "PUT", token: token, jsonBody: payload)
    }

    public static func markConversationRead(
        account: Account,
        conversation: Conversation,
        messages: [Message],
        credentials: AccountCredentials
    ) async throws {
        guard let token = skypeToken(from: credentials) else { return }
        let base = baseURL(from: credentials)
        let convID = encodePathSegment(normalizeConversationID(conversation.remoteID))
        guard !convID.isEmpty,
              let url = URL(string: "\(base)/users/ME/conversations/\(convID)/properties?name=consumptionhorizon") else {
            return
        }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let lastID = messages.last?.remoteID.trimmingCharacters(in: .whitespacesAndNewlines)
        let horizonID = (lastID?.isEmpty == false) ? lastID! : String(nowMs)
        let payload: [String: Any] = ["consumptionhorizon": "\(horizonID);\(nowMs);\(horizonID)"]
        _ = try await performRequest(url: url, method: "PUT", token: token, jsonBody: payload)
    }

    public static func pinMessage(
        _ message: Message,
        pinned: Bool,
        in conversation: Conversation,
        credentials: AccountCredentials
    ) async throws {
        guard let token = skypeToken(from: credentials) else { return }
        let base = baseURL(from: credentials)
        let convID = encodePathSegment(normalizeConversationID(conversation.remoteID))
        let msgID = encodePathSegment(message.remoteID)
        guard !convID.isEmpty, !msgID.isEmpty,
              let url = URL(string: "\(base)/users/ME/conversations/\(convID)/messages/\(msgID)/properties?name=isPinned") else {
            return
        }
        let payload: [String: Any] = ["isPinned": pinned]
        _ = try await performRequest(url: url, method: pinned ? "PUT" : "DELETE", token: token, jsonBody: payload)
    }

    public static func downloadAttachment(
        remoteURL: String,
        filename: String,
        credentials: AccountCredentials
    ) async throws -> String {
        guard let token = skypeToken(from: credentials) else {
            throw ProviderError.missingCredentials("Microsoft Teams session token is missing.")
        }
        guard let url = URL(string: remoteURL) else {
            throw ProviderError.protocolError("Invalid Teams attachment URL.")
        }
        let cacheRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = cacheRoot.appendingPathComponent("MultumChat/attachments", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let rawSafe = filename.replacingOccurrences(of: "/", with: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        let safeName = rawSafe.isEmpty ? "attachment" : rawSafe
        let hash = String(sha256Hex(remoteURL).prefix(12))
        let targetURL = dir.appendingPathComponent("teams-\(hash)-\(safeName)")
        if FileManager.default.fileExists(atPath: targetURL.path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: targetURL.path),
           let size = attrs[.size] as? Int64, size > 0 {
            return targetURL.path
        }

        let bearer = mtToken(from: credentials)
        let graph = graphToken(from: credentials)
        let cookies = cookieHeader(from: credentials)
        let data = try await downloadAuthenticatedData(
            url: url,
            skypeToken: token,
            mtToken: bearer,
            graphToken: graph,
            cookieHeader: cookies
        )
        try data.write(to: targetURL, options: .atomic)
        return targetURL.path
    }

    // MARK: - Parsers (Testable & Pure)

    private struct ParsedConversationMeta {
        var conversation: Conversation
        let pictureURL: String?
        let peerMRI: String?
    }

    public static func parseConversationsJSON(_ data: Data, accountID: UUID, selfMRI: String? = nil) -> [Conversation] {
        parseConversationsWithMetadata(data, accountID: accountID, selfMRI: selfMRI).map(\.conversation)
    }

    private static func parseConversationsJSONWithMetadata(
        _ data: Data,
        accountID: UUID,
        selfMRI: String?
    ) -> [ParsedConversationMeta] {
        parseConversationsWithMetadata(data, accountID: accountID, selfMRI: selfMRI)
    }

    private static func parseConversationsWithMetadata(
        _ data: Data,
        accountID: UUID,
        selfMRI: String?
    ) -> [ParsedConversationMeta] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawConversations = json["conversations"] as? [[String: Any]] else {
            return []
        }

        var results: [ParsedConversationMeta] = []
        results.reserveCapacity(rawConversations.count)

        for item in rawConversations {
            guard let rawID = (item["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawID.isEmpty else {
                continue
            }
            if rawID.hasPrefix("48:") { continue }

            let threadProps = item["threadProperties"] as? [String: Any]
            let lastMsg = item["lastMessage"] as? [String: Any]
            let props = item["properties"] as? [String: Any]

            let rawTopic = (threadProps?["topic"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let spaceTopic = (threadProps?["spaceThreadTopic"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let topicTopic = (threadProps?["topicThreadTopic"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let topic: String
            if !rawTopic.isEmpty {
                topic = rawTopic
            } else if !spaceTopic.isEmpty && !topicTopic.isEmpty && spaceTopic.caseInsensitiveCompare(topicTopic) != .orderedSame {
                topic = "\(spaceTopic) — \(topicTopic)"
            } else if !spaceTopic.isEmpty {
                topic = spaceTopic
            } else {
                topic = topicTopic
            }
            let lastSender = (lastMsg?["imdisplayname"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            let rawContent = (lastMsg?["content"] as? String) ?? ""
            let lastMsgType = (lastMsg?["messagetype"] as? String) ?? ""
            let preview: String
            if isCallEvent(msgType: lastMsgType, content: rawContent) {
                preview = parseCallEventSummary(rawContent)
            } else {
                let quoteRemoved = extractReplyQuote(from: rawContent).remainingHTML
                let stripped = stripHTML(quoteRemoved)
                if !stripped.isEmpty {
                    preview = stripped
                } else {
                    let lastFiles = parseFilesProperty(from: lastMsg?["properties"] as? [String: Any])
                    if let firstFile = lastFiles.first {
                        preview = "📎 \(firstFile.filename)"
                    } else if let inline = extractInlineImages(from: quoteRemoved).first {
                        preview = inline.filename.lowercased().hasPrefix("sticker") ? "🖼️ Sticker" : "🖼️ Photo"
                    } else {
                        preview = ""
                    }
                }
            }

            let parsedLastAt = parseISO8601(lastMsg?["originalarrivaltime"] as? String)
                ?? parseISO8601(lastMsg?["composetime"] as? String)
                ?? Date(timeIntervalSince1970: 0)
            let lastAt = preview.isEmpty ? Date(timeIntervalSince1970: 0) : parsedLastAt

            let members = (item["members"] as? [[String: Any]]) ?? []
            let threadType = (threadProps?["threadType"] as? String)?.lowercased() ?? ""
            let isGroup = rawID.contains("@thread.v2")
                || rawID.contains("@thread.tacv2")
                || threadType == "topic"
                || threadType == "space"
                || threadType == "meeting"
                || members.count > 2

            let title = conversationTitle(
                topic: topic, remoteID: rawID, isGroup: isGroup,
                members: members, selfMRI: selfMRI,
                lastSender: lastSender, lastSenderMRI: lastMsg?["from"] as? String
            )

            let unreadCount = isConversationUnread(lastMessage: lastMsg, properties: props, selfMRI: selfMRI) ? 1 : 0

            let rawPic = threadProps?["picture"] as? String
            let pictureURL = normalizePictureURL(rawPic)
            let peerMRI = inferPeerMRI(conversationID: rawID, lastMessage: lastMsg, members: members, selfMRI: selfMRI, isGroup: isGroup)

            let conv = Conversation(
                accountID: accountID,
                providerID: .teams,
                remoteID: rawID,
                title: title,
                subtitle: "Microsoft Teams",
                isGroup: isGroup,
                unreadCount: unreadCount,
                lastMessageAt: lastAt,
                lastMessagePreview: preview,
                participantCount: participantCount(from: item)
            )
            results.append(ParsedConversationMeta(conversation: conv, pictureURL: pictureURL, peerMRI: peerMRI))
        }

        return results.sorted { $0.conversation.lastMessageAt > $1.conversation.lastMessageAt }
    }

    private static func extractForwardMetadata(from props: [String: Any]?) -> (author: String, timestamp: Date?, originalMessageID: String?)? {
        guard let props else { return nil }
        let rawMeta: Any? = props["forwardMetadata"] ?? props["forwardedFrom"] ?? props["forwardmetadata"]
        let metaDict: [String: Any]?
        if let dict = rawMeta as? [String: Any] {
            metaDict = dict
        } else if let str = rawMeta as? String,
                  let data = str.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            metaDict = parsed
        } else {
            metaDict = nil
        }

        if let meta = metaDict {
            let author = (meta["authorDisplayName"] as? String)
                ?? (meta["originalSenderDisplayName"] as? String)
                ?? (meta["senderDisplayName"] as? String)
                ?? (meta["displayName"] as? String)
                ?? (meta["author"] as? String)
                ?? (meta["from"] as? String)
            let trimmed = author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty {
                let rawDate = (meta["originalArrivalTime"] as? String)
                    ?? (meta["originalTimestamp"] as? String)
                    ?? (meta["timestamp"] as? String)
                    ?? (meta["createdAt"] as? String)
                let date = rawDate.flatMap { parseISO8601($0) }
                let rawOrigID = (meta["originalMessageId"] as? String)
                    ?? (meta["messageId"] as? String)
                    ?? (meta["sourceMessageId"] as? String)
                    ?? (meta["parentMessageId"] as? String)
                    ?? (meta["id"] as? String)
                    ?? (props["originalMessageId"] as? String)
                    ?? (props["forwardMessageId"] as? String)
                let trimmedID = rawOrigID?.trimmingCharacters(in: .whitespacesAndNewlines)
                let origID = (trimmedID?.isEmpty == false) ? trimmedID : nil
                return (trimmed, date, origID)
            }
        }
        return nil
    }

    public static func parseMessagesJSON(
        _ data: Data,
        conversation: Conversation,
        account: Account,
        selfMRI: String?
    ) -> [Message] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawMessages = json["messages"] as? [[String: Any]] else {
            return []
        }

        let normalizedSelf = selfMRI.map(extractMRI(from:))?.lowercased()
        let accountIdent = account.accountIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var results: [Message] = []
        results.reserveCapacity(rawMessages.count)

        for dict in rawMessages {
            let msgType = (dict["messagetype"] as? String) ?? "Text"
            let rawContent = (dict["content"] as? String) ?? ""
            if isSystemControlMessage(msgType: msgType, content: rawContent) {
                continue
            }

            let props = dict["properties"] as? [String: Any]
            if props?["deletetime"] != nil || props?["systemdelete"] != nil {
                continue
            }

            let remoteID = ((dict["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
                ?? (dict["clientmessageid"] as? String)
                ?? (dict["originalarrivaltime"] as? String)
                ?? "teams-\(UUID().uuidString)"

            var attachments = parseFilesProperty(from: props)

            let body: String
            let replyToID: String?
            var replySenderName: String?
            var replyPreview: String?
            var mentions: [MessageMention] = []

            if isCallEvent(msgType: msgType, content: rawContent) {
                body = parseCallEventSummary(rawContent)
                replyToID = nil
                replySenderName = nil
                replyPreview = nil
            } else {
                let quote = extractReplyQuote(from: rawContent)
                let parsedBody = bodyWithMentions(quote.remainingHTML, properties: props)
                body = parsedBody.body
                mentions = parsedBody.mentions
                var resolvedReplyToID = quote.replyToID ?? (props?["quoteMessageId"] as? String)
                replySenderName = quote.senderName
                replyPreview = quote.preview

                if replySenderName == nil, let fwd = extractForwardMetadata(from: props) {
                    replySenderName = "Forwarded from \(fwd.author)"
                    if resolvedReplyToID == nil {
                        resolvedReplyToID = fwd.originalMessageID
                    }
                    if let ts = fwd.timestamp {
                        let df = DateFormatter()
                        df.dateStyle = .medium
                        df.timeStyle = .short
                        replyPreview = df.string(from: ts)
                    } else {
                        replyPreview = ""
                    }
                }
                replyToID = resolvedReplyToID

                let existingPayloads = Set(attachments.compactMap(\.remotePayload))
                for inlineImg in extractInlineImages(from: quote.remainingHTML) {
                    if let payload = inlineImg.remotePayload, !existingPayloads.contains(payload) {
                        attachments.append(inlineImg)
                    }
                }
            }

            if body.isEmpty && attachments.isEmpty {
                continue
            }

            let rawFrom = (dict["from"] as? String) ?? ""
            let senderMRI = extractMRI(from: rawFrom)
            let rawDisplayName = (dict["imdisplayname"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            let isOutgoing: Bool = {
                if let normalizedSelf, !normalizedSelf.isEmpty {
                    let lowerSender = senderMRI.lowercased()
                    if lowerSender == normalizedSelf {
                        return true
                    }
                    let bareSelf = stripMRIPrefix(normalizedSelf)
                    let bareSender = stripMRIPrefix(lowerSender)
                    if !bareSelf.isEmpty, bareSender == bareSelf {
                        return true
                    }
                }
                if !accountIdent.isEmpty {
                    if !rawDisplayName.isEmpty && rawDisplayName.lowercased() == accountIdent {
                        return true
                    }
                    if senderMRI.lowercased() == accountIdent {
                        return true
                    }
                }
                return false
            }()

            let senderName = isOutgoing ? "You" : (rawDisplayName.isEmpty ? conversation.title : rawDisplayName)
            let timestamp = parseISO8601(dict["originalarrivaltime"] as? String)
                ?? parseISO8601(dict["composetime"] as? String)
                ?? Date()

            let reactions = parseReactions(from: props, normalizedSelfMRI: normalizedSelf)
            let isPinned = (props?["isPinned"] as? Bool) ?? false
            let threadRootID = extractThreadRootID(from: dict, properties: props)

            results.append(Message(
                conversationID: conversation.id,
                accountID: account.id,
                providerID: .teams,
                remoteID: remoteID,
                senderID: senderMRI.isEmpty ? senderName : senderMRI,
                senderName: senderName,
                body: body,
                timestamp: timestamp,
                isOutgoing: isOutgoing,
                deliveryStatus: isOutgoing ? .sent : .read,
                replyToMessageID: replyToID,
                replyToSenderName: replySenderName,
                replyToPreview: replyPreview,
                threadID: threadRootID,
                attachments: attachments,
                reactions: reactions,
                reactionsAreAuthoritative: reactionSnapshot(from: props) != nil,
                isPinned: isPinned,
                mentions: mentions
            ))
        }

        return results.sorted { $0.timestamp < $1.timestamp }
    }

    public static func isSystemControlMessage(msgType: String, content: String) -> Bool {
        if msgType.hasPrefix("ThreadActivity/")
            || msgType.hasPrefix("Control/")
            || msgType.hasPrefix("InviteFreeRelationshipChanged/") {
            return true
        }
        let lower = content.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let systemPrefixes = [
            "<addmember", "<deletemember", "<topicupdate",
            "<historydisclosedupdate", "<callingalert", "<members"
        ]
        return systemPrefixes.contains { lower.hasPrefix($0) }
    }

    public static func isCallEvent(msgType: String, content: String) -> Bool {
        let lowerType = msgType.lowercased()
        if lowerType == "event/call" || lowerType.hasPrefix("event/call") {
            return true
        }
        let lower = content.lowercased()
        if lower.contains("<partlist") || lower.contains("<callended") || lower.contains("<callstarted") {
            return true
        }
        return isMeetingNotificationJSON(content)
    }

    private static func isMeetingNotificationJSON(_ content: String) -> Bool {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}") else { return false }
        let lower = trimmed.replacingOccurrences(of: "\\\"", with: "\"").lowercased()
        return lower.contains("\"meetingtenantid\"")
            || (lower.contains("\"icaluid\"") && lower.contains("\"callid\""))
            || (lower.contains("\"storageid\"") && lower.contains("\"meetingorganizerid\""))
    }

    public static func parseCallEventSummary(_ xml: String) -> String {
        if isMeetingNotificationJSON(xml),
           let data = xml.trimmingCharacters(in: .whitespacesAndNewlines)
               .replacingOccurrences(of: "\\\"", with: "\"")
               .data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if (json["isDeleted"] as? Bool) == true {
                return "📅 Meeting notification removed"
            }
            if (json["isExportedToOdsp"] as? Bool) == true {
                return "📅 Meeting recap\n1 transcript"
            }
            return "📅 Meeting"
        }
        let lower = xml.lowercased()
        let eventType = firstMatch(pattern: "<partlist[^>]*\\btype=[\"']([^\"']+)[\"']", in: xml)?.lowercased() ?? ""

        let durationSeconds = firstMatch(pattern: "<duration>(\\d+)</duration>", in: xml).flatMap(Int.init)
        let formattedDuration = durationSeconds.flatMap { secs -> String? in
            guard secs > 0 else { return nil }
            let hours = secs / 3600
            let mins = (secs % 3600) / 60
            let remSecs = secs % 60
            if hours > 0 {
                return "\(hours)h \(String(format: "%02d", mins))m"
            } else if mins > 0 {
                return "\(mins)m \(remSecs)s"
            } else {
                return "\(remSecs)s"
            }
        }

        if eventType == "missed" || lower.contains("missed") {
            return "📞 Missed call"
        }
        if eventType == "started" || lower.contains("<callstarted") || lower.contains("callstarted") {
            return "📞 Call started"
        }
        if eventType == "ended" || lower.contains("<callended") || lower.contains("callended") {
            if let formattedDuration {
                return "📞 Call ended (\(formattedDuration))"
            }
            return "📞 Call ended"
        }
        if let formattedDuration {
            return "📞 Call (\(formattedDuration))"
        }
        return "📞 Call"
    }

    public static func extractReplyQuote(
        from html: String
    ) -> (replyToID: String?, senderName: String?, preview: String?, remainingHTML: String) {
        let pattern = "<blockquote[^>]*itemtype=[\"']http://schema\\.skype\\.com/Reply[\"'][^>]*>(.*?)</blockquote>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return (nil, nil, nil, html)
        }
        let nsHTML = html as NSString
        guard let match = regex.firstMatch(in: html, options: [], range: NSRange(location: 0, length: nsHTML.length)) else {
            return (nil, nil, nil, html)
        }

        let fullBlock = nsHTML.substring(with: match.range)
        let innerBlock = nsHTML.substring(with: match.range(at: 1))

        let replyToID = firstMatch(pattern: "\\bitemid=[\"']([^\"']+)[\"']", in: fullBlock)
        let rawSender = firstMatch(pattern: "<strong[^>]*>(.*?)</strong>", in: innerBlock)
        let senderName = rawSender.map { stripHTML($0) }.flatMap { $0.isEmpty ? nil : $0 }

        let rawPreview = firstMatch(pattern: "<p[^>]*itemprop=[\"']preview[\"'][^>]*>(.*?)</p>", in: innerBlock)
        let preview: String?
        if let rawPreview {
            let cleaned = stripHTML(rawPreview)
            preview = cleaned.isEmpty ? nil : cleaned
        } else {
            let fallback = stripHTML(innerBlock)
            if let senderName, fallback.hasPrefix(senderName) {
                let rest = String(fallback.dropFirst(senderName.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                preview = rest.isEmpty ? nil : rest
            } else {
                preview = fallback.isEmpty ? nil : fallback
            }
        }

        let remaining = nsHTML.replacingCharacters(in: match.range, with: "")
        return (replyToID, senderName, preview, remaining)
    }

    public static func parseFilesProperty(from props: [String: Any]?) -> [MessageAttachment] {
        guard let rawFiles = props?["files"] else { return [] }
        let fileDicts: [[String: Any]]
        if let arr = rawFiles as? [[String: Any]] {
            fileDicts = arr
        } else if let str = rawFiles as? String,
                  let data = str.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            fileDicts = parsed
        } else {
            return []
        }

        return fileDicts.compactMap { dict in
            let filename = ((dict["fileName"] as? String)
                ?? (dict["title"] as? String)
                ?? (dict["name"] as? String)
                ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !filename.isEmpty else { return nil }

            let rawType = (dict["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let ext = ((dict["fileType"] as? String) ?? (filename as NSString).pathExtension)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let mimeType: String
            if rawType.contains("/") {
                mimeType = rawType
            } else if !ext.isEmpty, let utType = UTType(filenameExtension: ext)?.preferredMIMEType {
                mimeType = utType
            } else if !rawType.isEmpty, let utType = UTType(filenameExtension: rawType)?.preferredMIMEType {
                mimeType = utType
            } else {
                mimeType = "application/octet-stream"
            }

            let remoteURL = ((dict["objectUrl"] as? String) ?? (dict["url"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let byteSize: Int64
            if let size64 = dict["fileSize"] as? Int64 {
                byteSize = size64
            } else if let sizeInt = dict["fileSize"] as? Int {
                byteSize = Int64(sizeInt)
            } else if let sizeString = dict["fileSize"] as? String,
                      let size = Int64(sizeString.trimmingCharacters(in: .whitespacesAndNewlines)) {
                byteSize = max(0, size)
            } else {
                byteSize = 0
            }

            return MessageAttachment(
                filename: filename,
                mimeType: mimeType,
                byteSize: byteSize,
                remotePayload: (remoteURL?.isEmpty == false) ? remoteURL : nil
            )
        }
    }

    public static func extractInlineImages(from html: String) -> [MessageAttachment] {
        let tagPattern = "<img\\b([^>]*)>"
        let srcPattern = "\\bsrc=[\"']([^\"']+)[\"']"
        guard let tagRegex = try? NSRegularExpression(pattern: tagPattern, options: [.caseInsensitive]),
              let srcRegex = try? NSRegularExpression(pattern: srcPattern, options: [.caseInsensitive]) else {
            return []
        }
        let nsHTML = html as NSString
        let matches = tagRegex.matches(in: html, options: [], range: NSRange(location: 0, length: nsHTML.length))
        var seen: Set<String> = []
        var result: [MessageAttachment] = []

        for match in matches where match.numberOfRanges > 1 {
            let attrs = nsHTML.substring(with: match.range(at: 1))
            let nsAttrs = attrs as NSString
            guard let srcMatch = srcRegex.firstMatch(in: attrs, options: [], range: NSRange(location: 0, length: nsAttrs.length)),
                  srcMatch.numberOfRanges > 1 else {
                continue
            }
            let src = nsAttrs.substring(with: srcMatch.range(at: 1))
                .replacingOccurrences(of: "&amp;", with: "&")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = src.lowercased()
            let lowerAttrs = attrs.lowercased()
            let isEmoji = lowerAttrs.contains("schema.skype.com/emoji")
                || lowerAttrs.contains("schema.skype.com/emoticon")
                || lowerAttrs.contains("class=\"emoji")
                || lowerAttrs.contains("class='emoji")
                || lowerAttrs.contains("class=\"emoticon")
                || lowerAttrs.contains("class='emoticon")
                || lowerAttrs.contains("data-type=\"emoji\"")
                || lowerAttrs.contains("data-type='emoji'")
                || lower.contains("emoticon")
                || lower.contains("emoji")
            let isSticker = lowerAttrs.contains("schema.skype.com/sticker")
                || lowerAttrs.contains("class=\"sticker\"")
                || lowerAttrs.contains("class='sticker'")
                || lower.contains("/pes/")
                || lower.contains("/sticker")
            let isAllowedHost = lower.contains("asm.skype.com")
                || lower.contains("asyncgw.teams.microsoft.com")
                || lower.contains("teams.microsoft.com")
                || lower.contains("teams.cloud.microsoft")
                || lower.contains("sharepoint.com")
                || (isSticker && (lower.contains("static.teams.cdn.office.net") || lower.contains("statics.teams.cdn.office.net")))
            guard lower.hasPrefix("https://"),
                  isAllowedHost,
                  !isEmoji,
                  seen.insert(src).inserted else {
                continue
            }
            let filename: String
            let mimeType: String
            if isSticker {
                if lower.contains(".gif") {
                    filename = "sticker.gif"
                    mimeType = "image/gif"
                } else if lower.contains(".webp") {
                    filename = "sticker.webp"
                    mimeType = "image/webp"
                } else {
                    filename = "sticker.png"
                    mimeType = "image/png"
                }
            } else {
                filename = "image.png"
                mimeType = "image/png"
            }
            result.append(MessageAttachment(
                filename: filename,
                mimeType: mimeType,
                remotePayload: src
            ))
        }
        return result
    }

    static func conversationTitle(
        topic: String, remoteID: String, isGroup: Bool,
        members: [[String: Any]], selfMRI: String?,
        lastSender: String = "", lastSenderMRI: String? = nil
    ) -> String {
        func validName(_ raw: String) -> String? {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty || ["microsoft teams", "teams chat", "you", "me"].contains(name.lowercased()) ? nil : name
        }
        if let topic = validName(topic) { return topic }
        let ownMRI = selfMRI.map { extractMRI(from: $0).lowercased() }
        let names = members.compactMap { member -> String? in
            let rawMRI = (member["mri"] as? String) ?? (member["id"] as? String) ?? ""
            if member["isSelf"] as? Bool == true { return nil }
            if let ownMRI, !rawMRI.isEmpty, extractMRI(from: rawMRI).lowercased() == ownMRI { return nil }
            return validName((member["displayName"] as? String) ?? (member["displayname"] as? String) ?? "")
        }
        if !names.isEmpty { return names.joined(separator: ", ") }
        // A group's last sender is not its name. Neither is our own outgoing name.
        if !isGroup, let name = validName(lastSender) {
            let senderMRI = lastSenderMRI.map { extractMRI(from: $0).lowercased() }
            // Without a known own MRI (or sender MRI) the last sender may be us; leave the title
            // as a placeholder so it is resolved from incoming messages instead.
            if let ownMRI, let senderMRI, senderMRI != ownMRI { return name }
        }
        return remoteID
    }

    static func inferPeerMRI(
        conversationID: String,
        lastMessage: [String: Any]?,
        members: [[String: Any]] = [],
        selfMRI: String?,
        isGroup: Bool
    ) -> String? {
        guard !isGroup else { return nil }
        let normalizedSelf = selfMRI.map(extractMRI(from:))?.lowercased()
        let stripped = normalizeConversationID(conversationID)
        if stripped.hasPrefix("8:") {
            return stripped
        }
        let withoutPrefix = stripped.hasPrefix("19:") ? String(stripped.dropFirst(3)) : stripped
        let body = withoutPrefix.split(separator: "@").first.map(String.init) ?? withoutPrefix
        let parts = body.split(separator: "_").map(String.init)
        if parts.count == 2 {
            let selfUUID = normalizedSelf?
                .replacingOccurrences(of: "8:orgid:", with: "")
                .replacingOccurrences(of: "8:live:", with: "")
            let firstMatch = selfUUID.map { parts[0].lowercased() == $0 } ?? false
            let secondMatch = selfUUID.map { parts[1].lowercased() == $0 } ?? false
            let peerPart = firstMatch ? parts[1] : (secondMatch ? parts[0] : parts[0])
            return peerPart.hasPrefix("8:") ? peerPart : "8:orgid:\(peerPart)"
        }
        for member in members {
            if let rawMember = (member["mri"] ?? member["id"] ?? member["userId"]) as? String {
                let memberMRI = extractMRI(from: rawMember)
                if memberMRI.hasPrefix("8:"), memberMRI.lowercased() != normalizedSelf {
                    return memberMRI
                }
            }
        }
        if let rawFrom = lastMessage?["from"] as? String {
            let fromMRI = extractMRI(from: rawFrom)
            if fromMRI.hasPrefix("8:"),
               fromMRI.lowercased() != normalizedSelf {
                return fromMRI
            }
        }
        return nil
    }

    public static func normalizePictureURL(_ raw: String?) -> String? {
        guard var trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if trimmed.hasPrefix("URL@") {
            trimmed = String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard var components = URLComponents(string: trimmed), components.scheme == "https" else { return nil }
        // Teams still returns legacy ASM distribution URLs using a retired port.
        if let host = components.host?.lowercased(),
           host.hasSuffix(".asm.skype.com"), components.port == 444 {
            components.port = nil
        }
        return components.url?.absoluteString
    }

    static func profilePictureURL(selfMRI: String?, peerMRI: String, mtBaseURL: String?, title: String) -> URL? {
        guard let selfMRI else { return nil }
        let selfID = extractMRI(from: selfMRI).replacingOccurrences(of: "8:orgid:", with: "")
        guard !selfID.isEmpty else { return nil }
        let base = (mtBaseURL ?? "https://teams.cloud.microsoft/api/mt")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var components = URLComponents(string: "\(base)/beta/users/\(encodePathSegment(selfID))/profilepicturev2/\(encodePathSegment(peerMRI))")
        components?.queryItems = [URLQueryItem(name: "displayname", value: title), URLQueryItem(name: "size", value: "HR360x360")]
        return components?.url
    }

    static func middleTierHeaderVariants(mtToken: String?, cookieHeader: String?) -> [(String, [(String, String)])] {
        var variants: [(String, [(String, String)])] = []
        // Profile images use the browser's authtoken cookie. An Authorization header
        // can override that valid cookie and produce an empty 204 response.
        if let cookieHeader, !cookieHeader.isEmpty {
            variants.append(("mtCookie", [("Cookie", cookieHeader), ("Referer", "https://teams.cloud.microsoft/")]))
        }
        if let mtToken, !mtToken.isEmpty {
            variants.append(("mtBearer", [("Authorization", "Bearer \(mtToken)")]))
        }
        return variants
    }

    static func cookieHeader(from credentials: AccountCredentials) -> String? {
        let pairs = credentials.cookies
            .filter { !$0.key.hasPrefix("_") && !$0.value.isEmpty }
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
        return pairs.isEmpty ? nil : pairs.joined(separator: "; ")
    }

    public static func isConversationUnread(
        lastMessage: [String: Any]?,
        properties: [String: Any]?,
        selfMRI: String?
    ) -> Bool {
        if let rawFrom = lastMessage?["from"] as? String,
           let normalizedSelf = selfMRI.map(extractMRI(from:))?.lowercased(),
           !normalizedSelf.isEmpty {
            let senderMRI = extractMRI(from: rawFrom).lowercased()
            if senderMRI == normalizedSelf {
                return false
            }
            let bareSelf = stripMRIPrefix(normalizedSelf)
            let bareSender = stripMRIPrefix(senderMRI)
            if !bareSelf.isEmpty, bareSender == bareSelf {
                return false
            }
        }

        if let horizonRaw = propertyValue(in: properties, key: "consumptionhorizon") as? String {
            let parts = horizonRaw
                .split(separator: ";")
                .compactMap { Int64(String($0).trimmingCharacters(in: .whitespacesAndNewlines)) }
            if let lastReadID = parts.first {
                if let lastMsgID = int64Value(lastMessage?["id"]) {
                    return lastMsgID > lastReadID
                }
                if let lastDate = parseISO8601(lastMessage?["originalarrivaltime"] as? String)
                    ?? parseISO8601(lastMessage?["composetime"] as? String) {
                    let lastMsgMillis = Int64((lastDate.timeIntervalSince1970 * 1000.0).rounded())
                    return lastMsgMillis > lastReadID
                }
            }
        }

        return (propertyValue(in: properties, key: "isread") as? String)?.lowercased() == "false"
    }

    private static func stripMRIPrefix(_ mri: String) -> String {
        for prefix in ["8:orgid:", "8:live:", "8:teamsvisitor:", "8:guest:"] {
            if mri.hasPrefix(prefix) {
                return String(mri.dropFirst(prefix.count))
            }
        }
        return mri
    }

    private static func propertyValue(in properties: [String: Any]?, key: String) -> Any? {
        guard let properties else { return nil }
        if let direct = properties[key] { return direct }
        let target = key.lowercased()
        return properties.first { $0.key.lowercased() == target }?.value
    }

    private static func int64Value(_ value: Any?) -> Int64? {
        if let v = value as? Int64 { return v }
        if let v = value as? Int { return Int64(v) }
        if let v = value as? Double { return Int64(v) }
        if let v = value as? String {
            return Int64(v.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private static func parseEpochMillis(_ value: Any?) -> Date? {
        guard let raw = int64Value(value), raw > 0 else { return nil }
        if raw > 1_000_000_000_000 {
            return Date(timeIntervalSince1970: Double(raw) / 1000.0)
        }
        if raw > 1_000_000_000 {
            return Date(timeIntervalSince1970: Double(raw))
        }
        return nil
    }

    static func fetchAndCacheAvatar(
        accountID: UUID,
        conversationID: String,
        selfMRI: String?,
        title: String,
        pictureURL: String?,
        peerMRI: String?,
        isGroup: Bool,
        skypeToken: String,
        mtToken: String?,
        graphToken: String?,
        mtBaseURL: String?,
        region: String?,
        cookieHeader: String?
    ) async -> String? {
        let cacheRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = cacheRoot.appendingPathComponent("MultumChat/avatars", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let targetURL = dir.appendingPathComponent("teams-\(accountID.uuidString)-\(sha256Hex(conversationID).prefix(20)).jpg")
        if FileManager.default.fileExists(atPath: targetURL.path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: targetURL.path),
           let size = attrs[.size] as? Int64, size > 100 {
            return targetURL.absoluteString
        }

        var candidateURLs: [URL] = []
        if !isGroup, let graphToken, !graphToken.isEmpty, let peerMRI {
            let peerUUID = peerMRI
                .replacingOccurrences(of: "8:orgid:", with: "")
                .replacingOccurrences(of: "8:live:", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !peerUUID.isEmpty, !peerUUID.hasPrefix("8:"),
               let graphURL = URL(string: "https://graph.microsoft.com/v1.0/users/\(encodePathSegment(peerUUID))/photo/$value") {
                candidateURLs.append(graphURL)
            }
        }
        if let pictureURL, let url = URL(string: pictureURL) {
            candidateURLs.append(url)
        }
        if !isGroup, let peerMRI, !peerMRI.isEmpty,
           let url = profilePictureURL(selfMRI: selfMRI, peerMRI: peerMRI, mtBaseURL: mtBaseURL, title: title) {
            candidateURLs.append(url)
        }

        for url in candidateURLs {
            do {
                let data = try await downloadAuthenticatedData(
                    url: url,
                    skypeToken: skypeToken,
                    mtToken: mtToken,
                    graphToken: graphToken,
                    cookieHeader: cookieHeader,
                    requireImageContent: true
                )
                if !data.isEmpty {
                    try data.write(to: targetURL, options: .atomic)
                    return targetURL.absoluteString
                }
            } catch {
                logger.info("Teams avatar fetch failed for \(url.host ?? "?", privacy: .public)\(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                continue
            }
        }
        return nil
    }

    private static func downloadAuthenticatedData(
        url: URL,
        skypeToken: String,
        mtToken: String?,
        graphToken: String? = nil,
        cookieHeader: String? = nil,
        requireImageContent: Bool = false
    ) async throws -> Data {
        var headerVariants: [(String, [(String, String)])] = []
        var statuses: [String] = []
        if let host = url.host?.lowercased(), host.hasSuffix(".sharepoint.com") {
            if let graphToken, !graphToken.isEmpty {
                let encoded = Data(url.absoluteString.utf8)
                    .base64EncodedString()
                    .replacingOccurrences(of: "+", with: "-")
                    .replacingOccurrences(of: "/", with: "_")
                    .trimmingCharacters(in: CharacterSet(charactersIn: "="))
                if let shareURL = URL(string: "https://graph.microsoft.com/v1.0/shares/u!\(encoded)/driveItem/content") {
                    var shareReq = URLRequest(url: shareURL)
                    shareReq.httpMethod = "GET"
                    shareReq.timeoutInterval = 15
                    shareReq.setValue("Bearer \(graphToken)", forHTTPHeaderField: "Authorization")
                    do {
                        let (data, response) = try await URLSession.shared.data(for: shareReq)
                        if let http = response as? HTTPURLResponse {
                            let ct = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                            if (200..<300).contains(http.statusCode), !data.isEmpty, !ct.contains("text/html") {
                                return data
                            }
                            var detail = ct
                            if ct.contains("json"),
                               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                               let errObj = obj["error"] as? [String: Any],
                               let code = errObj["code"] as? String {
                                let msg = (errObj["message"] as? String)?.prefix(80).description ?? ""
                                detail = msg.isEmpty ? code : "\(code): \(msg)"
                            }
                            statuses.append("graphShare=\(http.statusCode)(\(detail))")
                        } else {
                            statuses.append("graphShare=nonHTTP")
                        }
                    } catch {
                        statuses.append("graphShare=err:\(error.localizedDescription)")
                    }
                }
            } else {
                statuses.append("graphShare=no-token")
            }
        }
        if url.host?.lowercased() == "graph.microsoft.com" {
            if let graphToken, !graphToken.isEmpty {
                headerVariants.append(("graph", [("Authorization", "Bearer \(graphToken)")]))
            }
        } else if url.path.contains("/api/mt/") {
            headerVariants = middleTierHeaderVariants(mtToken: mtToken, cookieHeader: cookieHeader)
        } else {
            if let mtToken, !mtToken.isEmpty {
                var variant: [(String, String)] = [
                    ("Authorization", "Bearer \(mtToken)")
                ]
                if let cookieHeader { variant.append(("Cookie", cookieHeader)) }
                headerVariants.append(("mtBearer", variant))
            }
            headerVariants.insert(("asmCookieOnly", [("Cookie", "skypetoken_asm=\(skypeToken)")]), at: 0)
            headerVariants.append(("asmCleanCookie", [
                ("X-Skypetoken", skypeToken),
                ("Authorization", "skype_token \(skypeToken)"),
                ("Cookie", "skypetoken_asm=\(skypeToken)")
            ]))
            headerVariants.append(("asmSkypeClean", [
                ("Authorization", "skype_token \(skypeToken)"),
                ("Origin", "https://teams.cloud.microsoft"),
                ("Referer", "https://teams.cloud.microsoft/")
            ]))
            let skypeCookie = "skypetoken_asm=\(skypeToken)"
            let mergedCookie = cookieHeader.map { "\($0); \(skypeCookie)" } ?? skypeCookie
            headerVariants.append(("skypeCookie", [
                ("Authentication", "skypetoken=\(skypeToken)"),
                ("Cookie", mergedCookie)
            ]))
            if let cookieHeader {
                headerVariants.append(("cookie", [("Cookie", cookieHeader)]))
            }
        }

        for (tag, headers) in headerVariants {
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.timeoutInterval = 8
            for (k, v) in headers {
                req.setValue(v, forHTTPHeaderField: k)
            }
            do {
                let (data, response) = try await URLSession.shared.data(for: req)
                guard let http = response as? HTTPURLResponse else {
                    statuses.append("\(tag)=nonHTTP")
                    continue
                }
                if (200..<300).contains(http.statusCode), !data.isEmpty {
                    let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                    if requireImageContent {
                        let looksLikeImage = contentType.hasPrefix("image/")
                            || data.starts(with: [0xFF, 0xD8, 0xFF])
                            || data.starts(with: [0x89, 0x50, 0x4E, 0x47])
                            || data.starts(with: [0x47, 0x49, 0x46])
                            || data.starts(with: [0x52, 0x49, 0x46, 0x46])
                        guard looksLikeImage else {
                            statuses.append("\(tag)=\(http.statusCode)(nonImage:\(contentType))")
                            continue
                        }
                    } else if contentType.contains("text/html") {
                        statuses.append("\(tag)=\(http.statusCode)(html-redirect)")
                        continue
                    }
                    return data
                }
                statuses.append("\(tag)=\(http.statusCode)")
            } catch {
                statuses.append("\(tag)=err:\(error.localizedDescription)")
            }
        }
        let summary = statuses.isEmpty ? "no-auth-headers" : statuses.joined(separator: ",")
        throw ProviderError.networkFailure("Teams avatar status [\(summary)]")
    }

    private static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func escapeHTML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func firstMatch(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return nil
        }
        let nsText = text as NSString
        guard let match = regex.firstMatch(in: text, options: [], range: NSRange(location: 0, length: nsText.length)),
              match.numberOfRanges > 1 else {
            return nil
        }
        let groupRange = match.range(at: 1)
        guard groupRange.location != NSNotFound else { return nil }
        return nsText.substring(with: groupRange)
    }

    public static func stripHTML(_ html: String) -> String {
        guard !html.isEmpty else { return "" }
        var text = html
            .replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "</(p|div|h[1-6]|tr|blockquote|pre)>", with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "</li>", with: "\n", options: [.caseInsensitive])
            .replacingOccurrences(of: "<li\\b[^>]*>", with: "• ", options: [.regularExpression, .caseInsensitive])

        // Convert basic inline formatting tags to Markdown before stripping remaining HTML.
        for (pattern, marker) in [
            ("<(?:strong|b)\\b[^>]*>(.*?)</(?:strong|b)>", "**"),
            ("<(?:em|i)\\b[^>]*>(.*?)</(?:em|i)>", "*"),
            ("<(?:s|del|strike)\\b[^>]*>(.*?)</(?:s|del|strike)>", "~~"),
            ("<code\\b[^>]*>(.*?)</code>", "`")
        ] {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
                let ns = text as NSString
                let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
                for match in matches.reversed() where match.numberOfRanges > 1 {
                    let inner = ns.substring(with: match.range(at: 1))
                    let trimmed = inner.trimmingCharacters(in: .whitespacesAndNewlines)
                    let replacement = trimmed.isEmpty ? inner : "\(marker)\(trimmed)\(marker)"
                    if let range = Range(match.range, in: text) {
                        text.replaceSubrange(range, with: replacement)
                    }
                }
            }
        }

        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        text = text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")

        text = replaceRegexMatches(in: text, pattern: "&#(\\d+);") { numStr in
            UInt32(numStr).flatMap(UnicodeScalar.init).map(String.init)
        }
        text = replaceRegexMatches(in: text, pattern: "&#x([0-9a-fA-F]+);") { hexStr in
            UInt32(hexStr, radix: 16).flatMap(UnicodeScalar.init).map(String.init)
        }

        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var collapsed: [String] = []
        var lastWasEmpty = true
        for line in lines {
            if line.isEmpty {
                if !lastWasEmpty {
                    collapsed.append("")
                    lastWasEmpty = true
                }
            } else {
                collapsed.append(line)
                lastWasEmpty = false
            }
        }
        while collapsed.last == "" { collapsed.removeLast() }
        return collapsed.joined(separator: "\n")
    }

    private static func replaceRegexMatches(
        in input: String,
        pattern: String,
        options: NSRegularExpression.Options = [.caseInsensitive],
        transform: (String) -> String?
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return input
        }
        var result = input as NSString
        let matches = regex.matches(in: input, options: [], range: NSRange(location: 0, length: result.length))
        for match in matches.reversed() where match.numberOfRanges > 1 {
            let captured = result.substring(with: match.range(at: 1))
            if let replacement = transform(captured) {
                result = result.replacingCharacters(in: match.range, with: replacement) as NSString
            }
        }
        return result as String
    }

    public static func parseISO8601(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = frac.date(from: raw) { return d }

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    // MARK: - Helpers

    static func performRequest(
        url: URL,
        method: String,
        token: String,
        jsonBody: [String: Any]? = nil
    ) async throws -> Data {
        try await performRequestResponse(url: url, method: method, token: token, jsonBody: jsonBody).0
    }

    private static func performRequestResponse(
        url: URL, method: String, token: String, jsonBody: [String: Any]? = nil
    ) async throws -> (Data, HTTPURLResponse?) {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("skypetoken=\(token)", forHTTPHeaderField: "Authentication")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let jsonBody {
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
        }

        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        if status == 401 || status == 403 {
            logger.error("Teams chatsvc auth error HTTP \(status, privacy: .public)")
            if status == 403 {
                throw ProviderError.authenticationFailed("Microsoft Teams denied this request (HTTP 403). Check account permissions or organization policy.")
            }
            throw ProviderError.authenticationFailed("Microsoft Teams rejected the session token (HTTP 401). Open Teams sign-in in Settings if automatic renewal cannot restore access.")
        }
        if status >= 400 {
            let bodyText = String(data: data, encoding: .utf8).map { String($0.prefix(300)) } ?? ""
            logger.error("Teams chatsvc HTTP \(status, privacy: .public) \(method, privacy: .public) \(url.path, privacy: .public) body=\(bodyText, privacy: .public)")
            throw ProviderError.networkFailure("Teams chatsvc HTTP \(status)")
        }
        return (data, response as? HTTPURLResponse)
    }

    static func normalizeConversationID(_ remoteID: String) -> String {
        if remoteID.hasPrefix("teams:") {
            return String(remoteID.dropFirst(6))
        }
        return remoteID
    }

    static func encodePathSegment(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: ":@/")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func extractThreadRootID(from dict: [String: Any], properties: [String: Any]?) -> String? {
        for candidate in [
            dict["conversationid"] as? String,
            dict["conversationLink"] as? String,
            dict["threadid"] as? String,
            properties?["rootMessageId"] as? String,
            properties?["rootmessageid"] as? String
        ].compactMap({ $0 }) {
            if let range = candidate.lowercased().range(of: ";messageid=") {
                let tail = candidate[range.upperBound...]
                let id = tail.prefix { $0.isNumber }
                if !id.isEmpty { return String(id) }
            } else if !candidate.isEmpty, candidate.allSatisfy(\.isNumber) {
                return candidate
            }
        }
        return nil
    }

    private static func extractMRI(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: "8:") else {
            return trimmed
        }
        return String(trimmed[range.lowerBound...])
    }

    private static func extractMRIFromJWT(_ jwt: String) -> String? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let payloadData = Data(base64Encoded: base64),
              let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
            return nil
        }
        if let skypeid = json["skypeid"] as? String, !skypeid.isEmpty {
            return skypeid.hasPrefix("8:") ? skypeid : "8:\(skypeid)"
        }
        return nil
    }

    /// Missing/null/unreadable emotions are an omitted field, not a removal.
    private static func reactionSnapshot(from props: [String: Any]?) -> [[String: Any]]? {
        if let array = props?["emotions"] as? [[String: Any]] { return array }
        if let encoded = props?["emotions"] as? String,
           let data = encoded.data(using: .utf8) {
            return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
        }
        return nil
    }

    private static func parseReactions(
        from props: [String: Any]?,
        normalizedSelfMRI: String?
    ) -> [MessageReaction] {
        guard let emotions = reactionSnapshot(from: props) else {
            return []
        }
        var result: [MessageReaction] = []
        for entry in emotions {
            guard let rawKey = entry["key"] as? String, !rawKey.isEmpty,
                  let users = entry["users"] as? [[String: Any]] else {
                continue
            }
            let emoji = emojiForEmotionKey(rawKey)
            let imageURL = customEmojiImageURL(forEmotionKey: rawKey)
            for user in users {
                let mri = extractMRI(from: (user["mri"] as? String) ?? "")
                let timeMs = (user["time"] as? Double) ?? 0
                let date = timeMs > 0 ? Date(timeIntervalSince1970: timeMs / 1000.0) : Date(timeIntervalSince1970: 0)
                let isFromMe = normalizedSelfMRI.map { !$0.isEmpty && mri.lowercased() == $0 } ?? false
                result.append(MessageReaction(
                    emoji: emoji,
                    senderID: mri.isEmpty ? "unknown" : mri,
                    senderName: isFromMe ? "You" : mri,
                    isFromMe: isFromMe,
                    timestamp: date,
                    imageURL: imageURL
                ))
            }
        }
        return result
    }

    private static func emotionKey(for emoji: String) -> String {
        switch emoji {
        case "👍": return "like"
        case "❤️", "\u{2764}": return "heart"
        case "😂": return "laugh"
        case "😮": return "surprised"
        case "😢": return "sad"
        case "😡", "🤬": return "angry"
        default: return emoji
        }
    }

    public static func emojiForEmotionKey(_ key: String) -> String {
        let lower = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return key }

        let namedMap: [String: String] = [
            "like": "👍",
            "thumbsup": "👍",
            "yes": "👍",
            "heart": "❤️",
            "redheart": "❤️",
            "brokenheart": "💔",
            "laugh": "😂",
            "facewithtearsofjoy": "😂",
            "surprised": "😮",
            "sad": "😢",
            "cry": "😢",
            "angry": "😡",
            "praying": "🙏",
            "foldedhands": "🙏",
            "no": "👎",
            "thumbsdown": "👎",
            "clap": "👏",
            "clappinghands": "👏",
            "fire": "🔥",
            "100": "💯",
            "hundredpointssymbol": "💯",
            "tada": "🎉",
            "celebrate": "🎉",
            "partypopper": "🎉",
            "party": "🥳",
            "thinking": "🤔",
            "mindblown": "🤯",
            "rofl": "🤣",
            "smile": "😊",
            "hearteyes": "😍",
            "smilingfacewithhearteyes": "😍",
            "wink": "😉",
            "cool": "😎",
            "ok": "👌",
            "okhand": "👌",
            "handshake": "🤝",
            "wave": "👋",
            "muscle": "💪",
            "check": "✅",
            "checkmark": "✅",
            "star": "⭐",
            "sparkles": "✨",
            "eyes": "👀",
            "poop": "💩",
            "skull": "💀",
            "salute": "🫡",
            "shrug": "🤷",
            "facepalm": "🤦",
            "rocket": "🚀",
            "handsinair": "🙌",
            "raisinghands": "🙌",
            "support": "🫂",
            "womanridingbike": "🚴‍♀️",
            "manridingbike": "🚴‍♂️",
            "ridingbike": "🚴",
            "highfive": "🙌",
            "angel": "😇",
            "brownmushroom4": "🍄",
            "cakeslice": "🍰",
            "car": "🚗",
            "cigarette": "🚬",
            "coolcat": "😎",
            "cwl": "😂",
            "detective": "🕵️",
            "elephant": "🐘",
            "emo": "🖤",
            "faceinclouds": "😶‍🌫️",
            "fistbump": "👊",
            "follow": "👀",
            "giggle": "🤭",
            "hearteyesrobot": "😍",
            "heartgreen": "💚",
            "hearthands": "🫶",
            "heartpurple": "💜",
            "heartwhite": "🤍",
            "hi": "👋",
            "holidayspirit": "🎄",
            "hug": "🤗",
            "hungover": "🥴",
            "laughrobot": "🤖",
            "loudlycrying": "😭",
            "mmm": "😋",
            "nerdy": "🤓",
            "peekingeye": "🫣",
            "pinchedfingers": "🤌",
            "rock": "🤘",
            "runner": "🏃",
            "sadcat": "😿",
            "santa": "🎅",
            "seenoevil": "🙈",
            "smilingfacewithtear": "🥲",
            "smirk": "😏",
            "snake": "🐍",
            "starmser": "⭐",
            "sweatgrinning": "😅",
            "think": "🤔",
            "tongueout": "😛",
            "upsidedownface": "🙃",
            "vulcansalute": "🖖",
            "worry": "😟",
            "xmastree": "🎄",
            "yoga": "🧘",
            "check-mark": "✅"
        ]

        let baseLower: String
        if let toneRange = lower.range(of: "-tone") {
            baseLower = String(lower[..<toneRange.lowerBound])
        } else {
            baseLower = lower
        }

        if let direct = namedMap[baseLower] {
            return direct
        }
        let uncoloned = baseLower.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
        if !uncoloned.isEmpty, let directUncoloned = namedMap[uncoloned] {
            return directUncoloned
        }

        if let semiIdx = lower.firstIndex(of: ";") {
            let shortName = String(key[key.startIndex..<key.index(key.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: semiIdx))])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let mapped = namedMap[shortName.lowercased()] {
                return mapped
            }
            if !shortName.isEmpty {
                return ":\(shortName):"
            }
        }

        if let underscoreIdx = lower.firstIndex(of: "_") {
            let prefix = String(lower[..<underscoreIdx])
            let suffix = String(lower[lower.index(after: underscoreIdx)...])
            if let bySuffix = namedMap[suffix] {
                return bySuffix
            }
            let scalars = prefix.split(separator: "-").compactMap { part -> UnicodeScalar? in
                guard let code = UInt32(part, radix: 16) else { return nil }
                return UnicodeScalar(code)
            }
            if !scalars.isEmpty {
                return String(String.UnicodeScalarView(scalars))
            }
        }

        return key
    }

    /// Extracts the AMS media URL for a Teams custom org emoji key like
    /// `pepe_happy;0-eus-d18-b1770967b80bb4618bbec35c005127c4`.
    public static func customEmojiImageURL(forEmotionKey key: String) -> String? {
        guard let semiIdx = key.firstIndex(of: ";") else { return nil }
        let objectID = String(key[key.index(after: semiIdx)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard objectID.hasPrefix("0-"),
              objectID.count > 10,
              !objectID.contains("/"),
              !objectID.contains(" ") else {
            return nil
        }
        let lowerID = objectID.lowercased()
        let host: String
        if lowerID.hasPrefix("0-as-") || lowerID.hasPrefix("0-sea-") || lowerID.hasPrefix("0-ea-") {
            host = "as-api.asm.skype.com"
        } else if lowerID.hasPrefix("0-wus-") || lowerID.hasPrefix("0-cus-") || lowerID.hasPrefix("0-scus-") {
            host = "us-api.asm.skype.com"
        } else {
            host = "eu-api.asm.skype.com"
        }
        return "https://\(host)/v1/objects/\(objectID)/views/imgpsh_fullsize_anim"
    }
}
