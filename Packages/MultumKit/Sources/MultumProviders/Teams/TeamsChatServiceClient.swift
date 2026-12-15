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

    // MARK: - Network Operations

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

        await withTaskGroup(of: (Int, String?).self) { group in
            for idx in parsed.indices {
                let entry = parsed[idx]
                group.addTask {
                    let cached = await fetchAndCacheAvatar(
                        conversationID: entry.conversation.remoteID,
                        pictureURL: entry.pictureURL,
                        peerMRI: entry.peerMRI,
                        isGroup: entry.conversation.isGroup,
                        skypeToken: token,
                        mtToken: bearer
                    )
                    return (idx, cached)
                }
            }
            for await (idx, cachedURL) in group {
                if let cachedURL {
                    parsed[idx].conversation.avatarURL = cachedURL
                }
            }
        }

        return parsed.map(\.conversation)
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
                  string: "\(base)/users/ME/conversations/\(encodedID)/messages?view=msnp24Equivalent&pageSize=50"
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
        let convID = normalizeConversationID(conversation.remoteID)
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
        if let replyTo, !replyTo.remoteID.isEmpty {
            payload["properties"] = ["quoteMessageId": replyTo.remoteID]
        }

        let data = try await performRequest(url: url, method: "POST", token: token, jsonBody: payload)
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let arrivalMillis = (json["OriginalArrivalTime"] as? Double)
            ?? (json["arrivalTime"] as? Double)
        let remoteID: String
        if let arrivalMillis {
            remoteID = String(Int64(arrivalMillis))
        } else {
            remoteID = (json["id"] as? String) ?? clientID
        }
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

    public static func toggleReaction(
        emoji: String,
        on message: Message,
        in conversation: Conversation,
        credentials: AccountCredentials
    ) async throws {
        guard let token = skypeToken(from: credentials) else { return }
        let base = baseURL(from: credentials)
        let convID = encodePathSegment(normalizeConversationID(conversation.remoteID))
        let msgID = encodePathSegment(message.remoteID)
        guard !convID.isEmpty, !msgID.isEmpty,
              let url = URL(string: "\(base)/users/ME/conversations/\(convID)/messages/\(msgID)/properties?name=emotions") else {
            return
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
        let data = try await downloadAuthenticatedData(url: url, skypeToken: token, mtToken: bearer)
        try data.write(to: targetURL, options: .atomic)
        return targetURL.path
    }

    // MARK: - Parsers (Testable & Pure)

    private struct ParsedConversationMeta {
        var conversation: Conversation
        let pictureURL: String?
        let peerMRI: String?
    }

    public static func parseConversationsJSON(_ data: Data, accountID: UUID) -> [Conversation] {
        parseConversationsWithMetadata(data, accountID: accountID, selfMRI: nil).map(\.conversation)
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

            let topic = (threadProps?["topic"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let lastSender = (lastMsg?["imdisplayname"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title: String
            if !topic.isEmpty {
                title = topic
            } else if !lastSender.isEmpty {
                title = lastSender
            } else {
                title = "Teams Chat"
            }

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
                    } else if !extractInlineImages(from: quoteRemoved).isEmpty {
                        preview = "🖼️ Photo"
                    } else {
                        preview = ""
                    }
                }
            }

            let lastAt = parseISO8601(lastMsg?["originalarrivaltime"] as? String)
                ?? parseISO8601(lastMsg?["composetime"] as? String)
                ?? Date()

            let threadType = (threadProps?["threadType"] as? String)?.lowercased() ?? ""
            let isGroup = rawID.contains("@thread.v2")
                || rawID.contains("@thread.tacv2")
                || threadType == "topic"
                || threadType == "space"
                || threadType == "meeting"

            let isUnread = (props?["isread"] as? String)?.lowercased() == "false"
            let unreadCount = isUnread ? 1 : 0

            let rawPic = (threadProps?["picture"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let pictureURL = (rawPic?.hasPrefix("https://") == true) ? rawPic : nil
            let peerMRI = inferPeerMRI(conversationID: rawID, lastMessage: lastMsg, selfMRI: selfMRI, isGroup: isGroup)

            let conv = Conversation(
                accountID: accountID,
                providerID: .teams,
                remoteID: rawID,
                title: title,
                subtitle: "Microsoft Teams",
                isGroup: isGroup,
                unreadCount: unreadCount,
                lastMessageAt: lastAt,
                lastMessagePreview: preview
            )
            results.append(ParsedConversationMeta(conversation: conv, pictureURL: pictureURL, peerMRI: peerMRI))
        }

        return results.sorted { $0.conversation.lastMessageAt > $1.conversation.lastMessageAt }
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
            let replySenderName: String?
            let replyPreview: String?

            if isCallEvent(msgType: msgType, content: rawContent) {
                body = parseCallEventSummary(rawContent)
                replyToID = nil
                replySenderName = nil
                replyPreview = nil
            } else {
                let quote = extractReplyQuote(from: rawContent)
                body = stripHTML(quote.remainingHTML)
                replyToID = quote.replyToID ?? (props?["quoteMessageId"] as? String)
                replySenderName = quote.senderName
                replyPreview = quote.preview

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
                if let normalizedSelf, !normalizedSelf.isEmpty, senderMRI.lowercased() == normalizedSelf {
                    return true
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
                attachments: attachments,
                reactions: reactions,
                isPinned: isPinned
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
        return lower.contains("<partlist") || lower.contains("<callended") || lower.contains("<callstarted")
    }

    public static func parseCallEventSummary(_ xml: String) -> String {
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
        let pattern = "<img[^>]*\\bsrc=[\"']([^\"']+)[\"'][^>]*>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let nsHTML = html as NSString
        let matches = regex.matches(in: html, options: [], range: NSRange(location: 0, length: nsHTML.length))
        var seen: Set<String> = []
        var result: [MessageAttachment] = []

        for match in matches where match.numberOfRanges > 1 {
            let src = nsHTML.substring(with: match.range(at: 1))
                .replacingOccurrences(of: "&amp;", with: "&")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = src.lowercased()
            guard lower.hasPrefix("https://"),
                  (lower.contains("asm.skype.com")
                    || lower.contains("teams.microsoft.com")
                    || lower.contains("teams.cloud.microsoft")
                    || lower.contains("sharepoint.com")),
                  !lower.contains("/pes/"),
                  !lower.contains("emoticon"),
                  !lower.contains("emoji"),
                  seen.insert(src).inserted else {
                continue
            }
            result.append(MessageAttachment(
                filename: "image.png",
                mimeType: "image/png",
                remotePayload: src
            ))
        }
        return result
    }

    private static func inferPeerMRI(
        conversationID: String,
        lastMessage: [String: Any]?,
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
        if let rawFrom = lastMessage?["from"] as? String {
            let fromMRI = extractMRI(from: rawFrom)
            if fromMRI.hasPrefix("8:"),
               fromMRI.lowercased() != normalizedSelf {
                return fromMRI
            }
        }
        return nil
    }

    private static func fetchAndCacheAvatar(
        conversationID: String,
        pictureURL: String?,
        peerMRI: String?,
        isGroup: Bool,
        skypeToken: String,
        mtToken: String?
    ) async -> String? {
        let cacheRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = cacheRoot.appendingPathComponent("MultumChat/avatars", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let targetURL = dir.appendingPathComponent("teams-\(sha256Hex(conversationID).prefix(20)).jpg")
        if FileManager.default.fileExists(atPath: targetURL.path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: targetURL.path),
           let size = attrs[.size] as? Int64, size > 100 {
            return targetURL.absoluteString
        }

        var candidateURLs: [URL] = []
        if let pictureURL, let url = URL(string: pictureURL) {
            candidateURLs.append(url)
        }
        if !isGroup, let peerMRI, !peerMRI.isEmpty {
            let encoded = encodePathSegment(peerMRI)
            if let mtPicURL = URL(string: "https://teams.cloud.microsoft/api/mt/beta/users/\(encoded)/profilepicturev2?size=HR96x96") {
                candidateURLs.append(mtPicURL)
            }
        }

        for url in candidateURLs {
            if let data = try? await downloadAuthenticatedData(
                url: url,
                skypeToken: skypeToken,
                mtToken: mtToken,
                requireImageContent: true
            ), !data.isEmpty {
                do {
                    try data.write(to: targetURL, options: .atomic)
                    return targetURL.absoluteString
                } catch {
                    continue
                }
            }
        }
        return nil
    }

    private static func downloadAuthenticatedData(
        url: URL,
        skypeToken: String,
        mtToken: String?,
        requireImageContent: Bool = false
    ) async throws -> Data {
        var headerVariants: [[(String, String)]] = []
        if let mtToken, !mtToken.isEmpty {
            headerVariants.append([
                ("Authorization", "Bearer \(mtToken)"),
                ("Authentication", "skypetoken=\(skypeToken)")
            ])
        }
        headerVariants.append([
            ("Authentication", "skypetoken=\(skypeToken)")
        ])

        var lastError: Error = ProviderError.networkFailure("Download failed")
        for headers in headerVariants {
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            for (k, v) in headers {
                req.setValue(v, forHTTPHeaderField: k)
            }
            do {
                let (data, response) = try await URLSession.shared.data(for: req)
                guard let http = response as? HTTPURLResponse else { continue }
                if (200..<300).contains(http.statusCode), !data.isEmpty {
                    if requireImageContent {
                        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                        let looksLikeImage = contentType.hasPrefix("image/")
                            || data.starts(with: [0xFF, 0xD8, 0xFF])
                            || data.starts(with: [0x89, 0x50, 0x4E, 0x47])
                            || data.starts(with: [0x47, 0x49, 0x46])
                            || data.starts(with: [0x52, 0x49, 0x46, 0x46])
                        guard looksLikeImage else { continue }
                    }
                    return data
                }
                lastError = ProviderError.networkFailure("Teams HTTP \(http.statusCode)")
            } catch {
                lastError = error
            }
        }
        throw lastError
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
            .replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "</p>", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "</div>", with: "\n", options: .caseInsensitive)
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        text = text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")

        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.joined(separator: "\n")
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

    private static func performRequest(
        url: URL,
        method: String,
        token: String,
        jsonBody: [String: Any]? = nil
    ) async throws -> Data {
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
            logger.error("Teams chatsvc auth error HTTP \(status, privacy: .public) for \(url.path, privacy: .public)")
            throw ProviderError.authenticationFailed("Microsoft Teams session expired (HTTP \(status)). Please re-link in Settings.")
        }
        if status >= 400 {
            throw ProviderError.networkFailure("Teams chatsvc HTTP \(status)")
        }
        return data
    }

    private static func normalizeConversationID(_ remoteID: String) -> String {
        if remoteID.hasPrefix("teams:") {
            return String(remoteID.dropFirst(6))
        }
        return remoteID
    }

    private static func encodePathSegment(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: ":@/")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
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

    private static func parseReactions(
        from props: [String: Any]?,
        normalizedSelfMRI: String?
    ) -> [MessageReaction] {
        guard let emotions = props?["emotions"] as? [[String: Any]] else {
            return []
        }
        var result: [MessageReaction] = []
        for entry in emotions {
            guard let rawKey = entry["key"] as? String, !rawKey.isEmpty,
                  let users = entry["users"] as? [[String: Any]] else {
                continue
            }
            let emoji = emojiForEmotionKey(rawKey)
            for user in users {
                let mri = extractMRI(from: (user["mri"] as? String) ?? "")
                let timeMs = (user["time"] as? Double) ?? 0
                let date = timeMs > 0 ? Date(timeIntervalSince1970: timeMs / 1000.0) : Date()
                let isFromMe = normalizedSelfMRI.map { !$0.isEmpty && mri.lowercased() == $0 } ?? false
                result.append(MessageReaction(
                    emoji: emoji,
                    senderID: mri.isEmpty ? "unknown" : mri,
                    senderName: isFromMe ? "You" : mri,
                    isFromMe: isFromMe,
                    timestamp: date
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

    private static func emojiForEmotionKey(_ key: String) -> String {
        switch key.lowercased() {
        case "like": return "👍"
        case "heart": return "❤️"
        case "laugh": return "😂"
        case "surprised": return "😮"
        case "sad": return "😢"
        case "angry": return "😡"
        default: return key
        }
    }
}
