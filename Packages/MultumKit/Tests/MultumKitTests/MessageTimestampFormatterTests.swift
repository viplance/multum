import Foundation
import Testing
@testable import MultumCore

@Suite("MessageTimestampFormatter")
struct MessageTimestampFormatterTests {
    @Test("Formats recent (<24h) as time only, >24h with day+month, and >1y with year")
    func ageRangesWithExplicitLocale() {
        let tz = TimeZone(secondsFromGMT: 0)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz

        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 21, minute: 0))!
        let locale = Locale(identifier: "en_US")

        // 1. Within 24h -> time only (no month/day/year)
        let twoHoursAgo = now.addingTimeInterval(-2 * 3600)
        let recent = MessageTimestampFormatter.format(twoHoursAgo, now: now, locale: locale, timeZone: tz)
        #expect(!recent.contains("Dec"))
        #expect(!recent.contains("2026"))
        #expect(recent.contains("19") || recent.contains("7"))

        // 2. Older than 24h, within 1 year -> includes day + month + time, omits year
        let tenDaysAgo = cal.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 15, minute: 30))!
        let thisYear = MessageTimestampFormatter.format(tenDaysAgo, now: now, locale: locale, timeZone: tz)
        #expect(thisYear.contains("Dec"))
        #expect(thisYear.contains("4"))
        #expect(!thisYear.contains("2026"))

        // 3. Older than 1 year -> includes day + month + year + time
        let overYearAgo = cal.date(from: DateComponents(year: 2025, month: 11, day: 10, hour: 9, minute: 45))!
        let lastYear = MessageTimestampFormatter.format(overYearAgo, now: now, locale: locale, timeZone: tz)
        #expect(lastYear.contains("Nov"))
        #expect(lastYear.contains("10"))
        #expect(lastYear.contains("2025"))
    }
}
