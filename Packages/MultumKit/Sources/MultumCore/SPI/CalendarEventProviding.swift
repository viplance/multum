import Foundation

/// Optional provider capability. Calendars are read directly using the account's session.
public protocol CalendarEventProviding: MessengerProvider {
    func calendarEvents(account: Account, credentials: AccountCredentials, interval: DateInterval) async throws -> [CalendarEvent]
}
