import Foundation

/// Formats message timestamps with device-localized date context when older than 24 hours
/// (adding day + short month) and year context when older than 1 year.
public enum MessageTimestampFormatter {
    public static func format(
        _ date: Date,
        now: Date = Date(),
        locale: Locale = .autoupdatingCurrent,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone

        let age = now.timeIntervalSince(date)
        if age < 86_400 {
            formatter.dateStyle = .none
            formatter.timeStyle = .short
        } else if age < 365 * 86_400 {
            formatter.dateFormat = DateFormatter.dateFormat(fromTemplate: "dMMMjm", options: 0, locale: locale)
        } else {
            formatter.dateFormat = DateFormatter.dateFormat(fromTemplate: "dMMMyjm", options: 0, locale: locale)
        }
        return formatter.string(from: date)
    }
}
