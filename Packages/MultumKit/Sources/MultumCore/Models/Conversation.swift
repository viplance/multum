import Foundation

public enum UserPresence: String, Codable, Hashable, Sendable {
    case unknown
    case offline
    case online
    case away
    case busy
}

public struct Conversation: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let accountID: UUID
    public let providerID: ProviderID
    public let remoteID: String
    public var title: String
    public var subtitle: String?
    public var senderAddress: String?
    public var isGroup: Bool
    public var participantNames: [String]
    public var unreadCount: Int
    public var lastMessageAt: Date
    public var lastMessagePreview: String
    public var isPinned: Bool
    public var isArchived: Bool
    public var avatarURL: String?
    public var parentRemoteID: String?
    public var hasSubchats: Bool
    public var presence: UserPresence
    public var participantCount: Int?
    /// Target BCP-47 language code (e.g. "ru", "en") when auto-translation is enabled for this chat.
    public var autoTranslateLanguage: String?

    public init(
        id: UUID = UUID(),
        accountID: UUID,
        providerID: ProviderID,
        remoteID: String,
        title: String,
        subtitle: String? = nil,
        senderAddress: String? = nil,
        isGroup: Bool = false,
        participantNames: [String] = [],
        unreadCount: Int = 0,
        lastMessageAt: Date = Date(),
        lastMessagePreview: String = "",
        isPinned: Bool = false,
        isArchived: Bool = false,
        avatarURL: String? = nil,
        parentRemoteID: String? = nil,
        hasSubchats: Bool = false,
        presence: UserPresence = .unknown,
        participantCount: Int? = nil,
        autoTranslateLanguage: String? = nil
    ) {
        self.id = id
        self.accountID = accountID
        self.providerID = providerID
        self.remoteID = remoteID
        self.title = title
        self.subtitle = subtitle
        self.senderAddress = senderAddress
        self.isGroup = isGroup
        self.participantNames = participantNames
        self.unreadCount = unreadCount
        self.lastMessageAt = lastMessageAt
        self.lastMessagePreview = lastMessagePreview
        self.isPinned = isPinned
        self.isArchived = isArchived
        self.avatarURL = avatarURL
        self.parentRemoteID = parentRemoteID
        self.hasSubchats = hasSubchats
        self.presence = presence
        self.participantCount = participantCount.flatMap { $0 > 0 ? $0 : nil }
        self.autoTranslateLanguage = autoTranslateLanguage
    }

    /// Group presentation is shared by every provider; partial name lists are not member counts.
    public var displaySubtitle: String? {
        guard isGroup else { return subtitle }
        let group = participantCount.flatMap { $0 > 0 ? "Group (\($0))" : nil } ?? "Group"
        var detail = subtitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if detail == "Group" { detail = "" }
        else if detail.hasPrefix("Group · ") { detail = String(detail.dropFirst("Group · ".count)) }
        return detail.isEmpty ? group : "\(group) · \(detail)"
    }

}

public enum ConversationDateFormatter {
    /// Formats a conversation timestamp using device locale:
    /// - within 24 hours / today: localized time
    /// - within 7 days: localized weekday
    /// - within 1 year: localized day and month
    /// - older than 1 year: localized day, month, and full year
    public static func format(
        _ date: Date,
        now: Date = Date(),
        locale: Locale = .autoupdatingCurrent,
        calendar: Calendar = .autoupdatingCurrent
    ) -> String {
        guard date.timeIntervalSince1970 > 0 else { return "" }

        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone

        let elapsed = now.timeIntervalSince(date)
        if calendar.isDate(date, inSameDayAs: now) || (elapsed >= 0 && elapsed < 86_400) {
            formatter.dateStyle = .none
            formatter.timeStyle = .short
            return formatter.string(from: date)
        }

        if elapsed >= 0 && elapsed < 7 * 86_400 {
            formatter.setLocalizedDateFormatFromTemplate("EEE")
            return formatter.string(from: date)
        }

        let oneYearAgo = calendar.date(byAdding: .year, value: -1, to: now)
            ?? now.addingTimeInterval(-365 * 86_400)
        if date >= oneYearAgo {
            formatter.setLocalizedDateFormatFromTemplate("ddMM")
        } else {
            formatter.setLocalizedDateFormatFromTemplate("ddMMyyyy")
        }
        return formatter.string(from: date)
    }
}
