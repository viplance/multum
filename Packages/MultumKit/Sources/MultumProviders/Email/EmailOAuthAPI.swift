import Foundation
import OSLog
import MultumCore

private let emailOAuthLogger = Logger(subsystem: "enotix.MultumChat", category: "EmailOAuthAPI")

struct EmailOAuthAPI: Sendable {
    let google: OAuthSession
    let microsoft: OAuthSession

    static func service(_ account: Account) -> String? {
        guard let value = account.config["mailOAuthService"], ["google", "microsoft"].contains(value) else { return nil }
        return value
    }
    static func identity(service: String, token: String) async throws -> String {
        let url = service == "google" ? "https://gmail.googleapis.com/gmail/v1/users/me/profile" : "https://graph.microsoft.com/v1.0/me?$select=mail,userPrincipalName"
        var request = URLRequest(url: URL(string: url)!); request.timeoutInterval = 30
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        try check(response)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let email = (json["emailAddress"] as? String) ?? (json["mail"] as? String) ?? (json["userPrincipalName"] as? String) ?? ""
        guard email.contains("@"), !email.contains(where: { $0.isNewline }) else {
            throw ProviderError.authenticationFailed("The mail service did not return an email address.")
        }
        return email
    }
    func request(_ path: String, account: Account, credentials: AccountCredentials, method: String = "GET", body: Data? = nil, contentType: String = "application/json") async throws -> Data {
        guard let service = Self.service(account) else { throw ProviderError.missingCredentials("Unknown mail sign-in method.") }
        let base = service == "google" ? "https://gmail.googleapis.com/gmail/v1/users/me/" : "https://graph.microsoft.com/v1.0/me/"
        var request = URLRequest(url: URL(string: base + path)!); request.httpMethod = method; request.httpBody = body; request.timeoutInterval = 30
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        if service == "microsoft" { request.setValue("outlook.body-content-type=\"text\", IdType=\"ImmutableId\"", forHTTPHeaderField: "Prefer") }
        let session = service == "google" ? google : microsoft
        let (data, response) = try await session.request(request, account: account, credentials: credentials)
        try Self.check(response, data: data, service: service, path: path)
        return data
    }
    static func check(_ response: URLResponse, data: Data? = nil, service: String = "unknown", path: String = "") throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let detail: String = {
                guard let data, !data.isEmpty,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let err = json["error"] as? [String: Any] else { return "" }
                let code = (err["code"] as? String) ?? (err["status"] as? String) ?? ""
                let msg = (err["message"] as? String) ?? ""
                return [code, msg].filter { !$0.isEmpty }.joined(separator: ": ")
            }()
            if status == 403, detail.localizedCaseInsensitiveContains("Quota exceeded")
                || detail.localizedCaseInsensitiveContains("rateLimitExceeded")
                || detail.localizedCaseInsensitiveContains("userRateLimitExceeded") {
                emailOAuthLogger.warning("Email OAuth rate limit (service=\(service, privacy: .public), status=\(status), path=\(path, privacy: .public), detail=\(detail, privacy: .public))")
                throw ProviderError.networkFailure("Mail rate limit reached (HTTP 403). Will retry automatically.")
            }
            if status == 401 || status == 403 {
                emailOAuthLogger.warning("Email OAuth auth failure (service=\(service, privacy: .public), status=\(status), path=\(path, privacy: .public), detail=\(detail, privacy: .public))")
                throw ProviderError.authenticationFailed("Mail access was rejected (HTTP \(status)). Sign in again or check your organization's permissions.")
            }
            emailOAuthLogger.warning("Email OAuth request failure (service=\(service, privacy: .public), status=\(status), path=\(path, privacy: .public), detail=\(detail, privacy: .public))")
            throw ProviderError.networkFailure("Mail request failed (HTTP \(status)).")
        }
    }
    func inbox(account: Account, credentials: AccountCredentials) async throws -> [ParsedEmailEnvelope] {
        if Self.service(account) == "microsoft" {
            let data = try await request("mailFolders/inbox/messages?$top=100&$orderby=receivedDateTime%20desc&$select=id,from,subject,receivedDateTime,internetMessageId,internetMessageHeaders,body,isRead", account: account, credentials: credentials)
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            return (json["value"] as? [[String: Any]] ?? []).compactMap(Self.microsoftEnvelope)
        }
        let list = try await request("messages?labelIds=INBOX&maxResults=30", account: account, credentials: credentials)
        let json = try JSONSerialization.jsonObject(with: list) as? [String: Any] ?? [:]
        let ids = (json["messages"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        return try await withThrowingTaskGroup(of: ParsedEmailEnvelope?.self) { group in
            var iterator = ids.makeIterator()
            func enqueue(_ id: String) {
                group.addTask {
                    let data = try await request("messages/\(Self.pathID(id))?format=full", account: account, credentials: credentials)
                    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
                    return Self.googleEnvelope(json)
                }
            }
            for _ in 0..<min(5, ids.count) { if let id = iterator.next() { enqueue(id) } }
            var result: [ParsedEmailEnvelope] = []
            while let envelope = try await group.next() {
                if let envelope { result.append(envelope) }
                if let id = iterator.next() { enqueue(id) }
            }
            return result.sorted { $0.date > $1.date }
        }
    }

    func googleProfileHistoryID(account: Account, credentials: AccountCredentials) async throws -> String? {
        guard Self.service(account) == "google" else { return nil }
        let data = try await request("profile", account: account, credentials: credentials)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        return json["historyId"] as? String
    }

    func googleHasHistoryChanges(account: Account, credentials: AccountCredentials, startHistoryID: String) async throws -> (hasChanges: Bool, latestHistoryID: String?) {
        guard Self.service(account) == "google" else { return (true, nil) }
        let safeID = Self.pathID(startHistoryID)
        let path = "history?startHistoryId=\(safeID)&historyTypes=messageAdded&historyTypes=labelAdded&historyTypes=labelRemoved&maxResults=10"
        do {
            let data = try await request(path, account: account, credentials: credentials)
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            let latest = json["historyId"] as? String
            let history = json["history"] as? [[String: Any]] ?? []
            return (!history.isEmpty, latest)
        } catch ProviderError.networkFailure(let message) where message.contains("HTTP 404") {
            return (true, nil)
        }
    }
    static func pathID(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")) ?? ""
    }
    static func googleEnvelope(_ item: [String: Any]) -> ParsedEmailEnvelope? {
        guard let id = item["id"] as? String, let payload = item["payload"] as? [String: Any] else { return nil }
        let headers = payload["headers"] as? [[String: Any]] ?? []
        func text(_ part: [String: Any], mime: String) -> String? {
            if part["mimeType"] as? String == mime, let body = part["body"] as? [String: Any], let raw = body["data"] as? String {
                var base64 = raw.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
                if let data = Data(base64Encoded: base64) { return String(decoding: data, as: UTF8.self) }
            }
            for child in part["parts"] as? [[String: Any]] ?? [] { if let value = text(child, mime: mime) { return value } }
            return nil
        }
        let rawHeaders = headers.compactMap { header -> String? in
            guard let name = header["name"] as? String, let value = header["value"] as? String else { return nil }
            return "\(name): \(value)"
        }.joined(separator: "\r\n")
        var parsed = RFC5322Parser.parse(uid: "gmail-" + id, rawHeaders: rawHeaders,
            rawBody: text(payload, mime: "text/html") ?? text(payload, mime: "text/plain") ?? (item["snippet"] as? String ?? ""))
        let isUnread = (item["labelIds"] as? [String])?.contains("UNREAD") == true
        parsed.isUnread = isUnread
        if let internalDateStr = item["internalDate"] as? String,
           let ms = Double(internalDateStr), ms > 0 {
            let internalDate = Date(timeIntervalSince1970: ms / 1000.0)
            // Guard against RFC5322Parser falling back to Date() (now) when Date: header is missing or unparseable.
            if abs(parsed.date.timeIntervalSinceNow) < 10 && abs(internalDate.timeIntervalSinceNow) > 60 {
                return ParsedEmailEnvelope(
                    uid: parsed.uid, fromRaw: parsed.fromRaw, senderAddress: parsed.senderAddress,
                    senderName: parsed.senderName, subject: parsed.subject, date: internalDate,
                    messageID: parsed.messageID, inReplyTo: parsed.inReplyTo,
                    references: parsed.references, bodyText: parsed.bodyText,
                    isUnread: isUnread
                )
            }
        }
        return parsed
    }
    static func microsoftEnvelope(_ item: [String: Any]) -> ParsedEmailEnvelope? {
        guard let id = item["id"] as? String else { return nil }
        let sender = ((item["from"] as? [String: Any])?["emailAddress"] as? [String: Any]) ?? [:]
        let address = sender["address"] as? String ?? "unknown@local"
        let name = sender["name"] as? String ?? address
        let headers = item["internetMessageHeaders"] as? [[String: String]] ?? []
        func header(_ name: String) -> String? { headers.first { $0["name"]?.lowercased() == name }?["value"] }
        return ParsedEmailEnvelope(uid: "outlook-" + id, fromRaw: "\(name) <\(address)>", senderAddress: EmailThreadingEngine.canonicalSenderKey(from: address), senderName: name,
            subject: item["subject"] as? String ?? "", date: CalendarEvent.parseDate(item["receivedDateTime"] as? String) ?? .distantPast,
            messageID: item["internetMessageId"] as? String, inReplyTo: header("in-reply-to"),
            references: header("references")?.split(whereSeparator: \.isWhitespace).map(String.init) ?? [],
            bodyText: (item["body"] as? [String: Any])?["content"] as? String ?? "",
            isUnread: (item["isRead"] as? Bool) == false)
    }
    func send(account: Account, credentials: AccountCredentials, to: String, subject: String, body: String, messageID: String,
              inReplyTo: String?, references: [String], attachments: [(filename: String, mimeType: String, data: Data)] = []) async throws {
        let from = account.config["email"] ?? account.accountIdentifier
        let raw = try Self.mimeMessage(from: from, to: to, subject: subject, body: body, messageID: messageID, inReplyTo: inReplyTo, references: references, attachments: attachments)
        if Self.service(account) == "google" {
            let encoded = raw.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            _ = try await request("messages/send", account: account, credentials: credentials, method: "POST", body: JSONSerialization.data(withJSONObject: ["raw": encoded]))
        } else {
            _ = try await request("sendMail", account: account, credentials: credentials, method: "POST", body: Data(raw.base64EncodedString().utf8), contentType: "text/plain")
        }
    }
    static func mimeMessage(from: String, to: String, subject: String, body: String, messageID: String, inReplyTo: String?, references: [String], attachments: [(filename: String, mimeType: String, data: Data)]) throws -> Data {
        guard ([from, to, messageID] + references + [inReplyTo].compactMap { $0 }).allSatisfy({ !$0.contains(where: \.isNewline) }), from.contains("@"), to.contains("@") else {
            throw ProviderError.protocolError("Invalid mail address or message headers.")
        }
        var headers = ["From: <\(from)>", "To: <\(to)>", "Subject: =?UTF-8?B?\(Data(subject.utf8).base64EncodedString())?=", "Message-ID: \(messageID)", "MIME-Version: 1.0"]
        if let inReplyTo { headers.append("In-Reply-To: \(inReplyTo)") }
        if !references.isEmpty { headers.append("References: " + references.joined(separator: " ")) }
        let boundary = "Multum-\(UUID().uuidString)"
        headers.append("Content-Type: multipart/mixed; boundary=\"\(boundary)\"")
        func encoded(_ data: Data) -> String { data.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed]) }
        var parts = ["--\(boundary)\r\nContent-Type: text/plain; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n\(encoded(Data(body.utf8)))"]
        for attachment in attachments {
            let name = attachment.filename.replacingOccurrences(of: "\"", with: "_").replacingOccurrences(of: "\\", with: "_").filter { !$0.isNewline }
            guard !attachment.mimeType.contains(where: \.isNewline) else { throw ProviderError.protocolError("Invalid attachment type.") }
            parts.append("--\(boundary)\r\nContent-Type: \(attachment.mimeType)\r\nContent-Disposition: attachment; filename=\"\(name)\"\r\nContent-Transfer-Encoding: base64\r\n\r\n\(encoded(attachment.data))")
        }
        parts.append("--\(boundary)--\r\n")
        return Data((headers.joined(separator: "\r\n") + "\r\n\r\n" + parts.joined(separator: "\r\n")).utf8)
    }
    func markRead(account: Account, credentials: AccountCredentials, messages: [Message]) async throws {
        if Self.service(account) == "google" {
            let ids = messages.compactMap { $0.remoteID.hasPrefix("imap-gmail-") ? String($0.remoteID.dropFirst("imap-gmail-".count)) : nil }
            guard !ids.isEmpty else { return }
            _ = try await request("messages/batchModify", account: account, credentials: credentials, method: "POST", body: JSONSerialization.data(withJSONObject: ["ids": ids, "removeLabelIds": ["UNREAD"]]))
        } else {
            for message in messages where message.remoteID.hasPrefix("imap-outlook-") {
                let id = String(message.remoteID.dropFirst("imap-outlook-".count))
                _ = try await request("messages/\(Self.pathID(id))", account: account, credentials: credentials, method: "PATCH", body: Data("{\"isRead\":true}".utf8))
            }
        }
    }

    func deleteMessages(account: Account, credentials: AccountCredentials, messages: [Message]) async throws {
        if Self.service(account) == "google" {
            let ids = messages.compactMap { $0.remoteID.hasPrefix("imap-gmail-") ? String($0.remoteID.dropFirst("imap-gmail-".count)) : nil }
            guard !ids.isEmpty else { return }
            for id in ids {
                _ = try await request("messages/\(Self.pathID(id))/trash", account: account, credentials: credentials, method: "POST")
            }
        } else {
            for message in messages where message.remoteID.hasPrefix("imap-outlook-") {
                let id = String(message.remoteID.dropFirst("imap-outlook-".count))
                _ = try await request("messages/\(Self.pathID(id))", account: account, credentials: credentials, method: "DELETE")
            }
        }
    }
}
