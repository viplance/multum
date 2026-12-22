import Foundation
import MultumCore

public struct ParsedEmailEnvelope: Sendable, Equatable {
    public let uid: String
    public let fromRaw: String
    public let senderAddress: String
    public let senderName: String
    public let subject: String
    public let date: Date
    public let messageID: String?
    public let inReplyTo: String?
    public let references: [String]
    public let bodyText: String
    public var isUnread: Bool = false
}

/// Lightweight RFC 5322 email header & plaintext body parser.
public enum RFC5322Parser {

    public static func parse(uid: String, rawHeaders: String, rawBody: String) -> ParsedEmailEnvelope {
        let unfolded = unfoldHeaders(rawHeaders)
        var headers: [String: String] = [:]
        for line in unfolded.split(whereSeparator: \.isNewline) {
            let s = String(line)
            if let colon = s.firstIndex(of: ":") {
                let key = s[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = s[s.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        let fromRaw = headers["from"] ?? "unknown@local"
        let senderAddr = EmailThreadingEngine.canonicalSenderKey(from: fromRaw)
        let senderName = EmailThreadingEngine.displayName(from: fromRaw)
        let subject = headers["subject"] ?? "(no subject)"
        let date = parseDate(headers["date"]) ?? Date()
        let messageID = headers["message-id"]
        let inReplyTo = headers["in-reply-to"]
        let references = (headers["references"] ?? "")
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }

        let cleanedBody = cleanBody(rawBody)

        return ParsedEmailEnvelope(
            uid: uid,
            fromRaw: fromRaw,
            senderAddress: senderAddr,
            senderName: senderName,
            subject: subject,
            date: date,
            messageID: messageID,
            inReplyTo: inReplyTo,
            references: references,
            bodyText: cleanedBody
        )
    }

    private static func unfoldHeaders(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n ", with: " ")
            .replacingOccurrences(of: "\n\t", with: " ")
    }

    private static func cleanBody(_ raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        return normalized.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseDate(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        // Strip trailing RFC 5322 comments like "(UTC)" and collapse repeated whitespace.
        let cleaned = raw
            .replacingOccurrences(of: "\\s*\\([^)]*\\)\\s*$", with: "", options: .regularExpression)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !cleaned.isEmpty else { return nil }
        let formats = [
            "EEE, d MMM yyyy HH:mm:ss Z",
            "EEE, d MMM yyyy HH:mm:ss z",
            "EEE, d MMM yyyy HH:mm Z",
            "d MMM yyyy HH:mm:ss Z",
            "d MMM yyyy HH:mm:ss z",
            "EEE, dd MMM yyyy HH:mm:ss Z",
            "yyyy-MM-dd'T'HH:mm:ssZ"
        ]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for fmt in formats {
            formatter.dateFormat = fmt
            if let d = formatter.date(from: cleaned) {
                return d
            }
        }
        return ISO8601DateFormatter().date(from: cleaned)
    }
}
