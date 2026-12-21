import Foundation

public enum CalendarEventEmphasis: String, Sendable {
    case subdued, normal, next, soon, ongoing
}

public struct CalendarEvent: Identifiable, Codable, Hashable, Sendable {
    public static func agendaEmphasis(events: [CalendarEvent], now: Date, calendar: Calendar = .current) -> [String: CalendarEventEmphasis] {
        let today = calendar.startOfDay(for: now)
        let nextDay = calendar.date(byAdding: .day, value: 1, to: today)!
        let next = events.filter { !$0.isAllDay && $0.start > now && $0.start < nextDay }
            .min { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }?.id
        var result: [String: CalendarEventEmphasis] = [:]
        for event in events {
            if event.end <= now || event.start >= nextDay {
                result[event.id] = .subdued
            } else if !event.isAllDay && event.start <= now && event.end > now {
                result[event.id] = .ongoing
            } else if event.id == next {
                result[event.id] = event.start.timeIntervalSince(now) < 15 * 60 ? .soon : .next
            } else {
                result[event.id] = .normal
            }
        }
        return result
    }

    public var id: String { "\(accountID.uuidString):\(remoteID):\(start.timeIntervalSince1970)" }
    public let accountID: UUID
    public let providerID: ProviderID
    public let remoteID: String
    public var title: String
    public var start: Date
    public var end: Date
    public var isAllDay: Bool
    public var details: String
    public var location: String
    public var organizer: String
    public var joinURL: URL?
    public var sourceURL: URL?

    public init(accountID: UUID, providerID: ProviderID, remoteID: String, title: String,
                start: Date, end: Date, isAllDay: Bool = false, details: String = "",
                location: String = "", organizer: String = "", joinURL: URL? = nil, sourceURL: URL? = nil) {
        self.accountID = accountID; self.providerID = providerID; self.remoteID = remoteID
        self.title = title; self.start = start; self.end = end; self.isAllDay = isAllDay
        self.details = details; self.location = location; self.organizer = organizer
        self.joinURL = Self.safeURL(joinURL?.absoluteString)
        self.sourceURL = Self.safeURL(sourceURL?.absoluteString)
    }

    public static func safeURL(_ raw: String?) -> URL? {
        guard let raw, let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", url.host != nil,
              url.user == nil, url.password == nil else { return nil }
        return url
    }

    public static func parseDate(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: raw) { return date }
        // Graph returns UTC dateTime fields without an offset when UTC is requested.
        if raw.contains("T"), !raw.hasSuffix("Z"), !raw.dropFirst(10).contains("+"), !raw.dropFirst(10).contains("-") {
            return parseDate(raw + "Z")
        }
        let dateOnly = DateFormatter()
        dateOnly.locale = Locale(identifier: "en_US_POSIX")
        dateOnly.timeZone = .current
        dateOnly.dateFormat = "yyyy-MM-dd"
        return dateOnly.date(from: raw)
    }
}
