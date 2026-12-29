import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

@Suite("Calendar events")
struct CalendarEventTests {
    @Test("Agenda dims past and future days, highlights the next meeting, and changes urgency with time")
    func agendaEmphasis() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = CalendarEvent.parseDate("2026-12-21T12:00:00Z")!
        let account = UUID()
        func event(_ id: String, start: TimeInterval, end: TimeInterval, allDay: Bool = false) -> CalendarEvent {
            CalendarEvent(accountID: account, providerID: .teams, remoteID: id, title: id,
                          start: now.addingTimeInterval(start), end: now.addingTimeInterval(end), isAllDay: allDay)
        }
        let past = event("past", start: -3600, end: 0)
        let ongoing = event("ongoing", start: -600, end: 300)
        let nearest = event("nearest", start: 900, end: 1800)
        let later = event("later", start: 2400, end: 3600)
        let tomorrow = event("tomorrow", start: 86400, end: 90000)
        let allDay = event("all-day", start: -43200, end: 43200, allDay: true)
        let events = [later, tomorrow, nearest, ongoing, past, allDay]
        let initial = CalendarEvent.agendaEmphasis(events: events, now: now, calendar: calendar)
        #expect(initial[past.id] == .subdued)
        #expect(initial[ongoing.id] == .ongoing)
        #expect(initial[nearest.id] == .next)
        #expect(initial[later.id] == .normal)
        #expect(initial[tomorrow.id] == .subdued)
        #expect(initial[allDay.id] == .normal)
        #expect(CalendarEvent.agendaEmphasis(events: events, now: now.addingTimeInterval(1), calendar: calendar)[nearest.id] == .soon)
        let started = CalendarEvent.agendaEmphasis(events: events, now: nearest.start, calendar: calendar)
        #expect(started[nearest.id] == .ongoing)
        #expect(started[later.id] == .next)
        #expect(CalendarEvent.agendaEmphasis(events: events, now: nearest.end, calendar: calendar)[nearest.id] == .subdued)
    }

    @Test("SQL cache freshness survives reopening, including empty calendars and account isolation")
    func durableCalendarFreshness() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("calendar-\(UUID()).sqlite").path
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        }
        let store = try SQLiteStore(path: path)
        let first = Account(providerID: .teams, displayName: "First", accountIdentifier: "first")
        let second = Account(providerID: .teams, displayName: "Second", accountIdentifier: "second")
        try await store.upsertAccount(first)
        try await store.upsertAccount(second)
        let interval = DateInterval(start: Date(timeIntervalSince1970: 100), end: Date(timeIntervalSince1970: 1000))
        let now = Date(timeIntervalSince1970: 2000)
        #expect(try await !store.calendarCacheIsFresh(accountID: first.id, interval: interval, now: now))
        try await store.replaceCalendarEvents(accountID: first.id, interval: interval, events: [], refreshedAt: now)
        let reopened = try SQLiteStore(path: path)
        #expect(try await reopened.calendarCacheIsFresh(accountID: first.id, interval: interval, now: now.addingTimeInterval(299)))
        #expect(try await !reopened.calendarCacheIsFresh(accountID: first.id, interval: interval, now: now.addingTimeInterval(300)))
        #expect(try await !reopened.calendarCacheIsFresh(accountID: second.id, interval: interval, now: now))
        let expanded = DateInterval(start: interval.start, end: interval.end.addingTimeInterval(1))
        #expect(try await !reopened.calendarCacheIsFresh(accountID: first.id, interval: expanded, now: now))
        #expect(try await !reopened.calendarCacheIsFresh(accountID: first.id, interval: interval, now: now.addingTimeInterval(-1)))
        let wrongAccount = CalendarEvent(accountID: second.id, providerID: .teams, remoteID: "invalid", title: "Invalid", start: interval.start, end: interval.end)
        await #expect(throws: SQLiteStoreError.self) {
            try await store.replaceCalendarEvents(accountID: first.id, interval: interval, events: [wrongAccount], refreshedAt: now.addingTimeInterval(300))
        }
        #expect(try await !reopened.calendarCacheIsFresh(accountID: first.id, interval: interval, now: now.addingTimeInterval(300)))
    }

    @Test("Stale calendar events remain readable the next day while a refresh is needed")
    func nextDayCalendarCache() async throws {
        let store = try SQLiteStore()
        let account = Account(providerID: .teams, displayName: "Work", accountIdentifier: "work")
        try await store.upsertAccount(account)
        let today = Date(timeIntervalSince1970: 1_800_000_000)
        let tomorrow = today.addingTimeInterval(86400)
        let interval = DateInterval(start: today, duration: 30 * 86400)
        let event = CalendarEvent(accountID: account.id, providerID: .teams, remoteID: "meeting", title: "Tomorrow's meeting",
                                  start: tomorrow.addingTimeInterval(3600), end: tomorrow.addingTimeInterval(7200))
        try await store.replaceCalendarEvents(accountID: account.id, interval: interval, events: [event], refreshedAt: today)
        let nextDayRange = DateInterval(start: tomorrow, duration: 30 * 86400)
        #expect(try await !store.calendarCacheIsFresh(accountID: account.id, interval: nextDayRange, now: tomorrow))
        #expect(try await store.fetchCalendarEvents(interval: nextDayRange) == [event])
    }

    @Test("Teams calendar expands individual occurrences and omits cancelled events")
    func teamsEvents() {
        let account = Account(providerID: .teams, displayName: "Work", accountIdentifier: "test")
        let item: [String: Any] = ["objectId": "occurrence", "subject": "Meeting",
                                   "startTime": "2026-12-18T10:30:00+03:00", "endTime": "2026-12-18T11:00:00+03:00",
                                   "bodyPreview": "Agenda", "organizerName": "Organizer", "location": "Room",
                                   "skypeTeamsMeetingUrl": "https://teams.microsoft.com/l/meetup-join/test"]
        var cancelled = item; cancelled["isCancelled"] = true
        let result = TeamsCalendarClient.parseEvents([item, cancelled, ["objectId": "invalid"]], account: account)
        #expect(result.count == 1)
        #expect(result.first?.start == CalendarEvent.parseDate("2026-12-18T07:30:00Z"))
        #expect(result.first?.joinURL?.host == "teams.microsoft.com")
        #expect(result.first?.details == "Agenda")
    }

    @Test("Graph calendar reads UTC dates without offsets and structured join links")
    func graphDates() {
        let account = Account(providerID: .teams, displayName: "Work", accountIdentifier: "test")
        let events = TeamsCalendarClient.parseEvents([["id": "graph", "subject": "Graph meeting",
            "start": ["dateTime": "2026-12-18T10:30:00.0000000", "timeZone": "UTC"],
            "end": ["dateTime": "2026-12-18T11:00:00.0000000", "timeZone": "UTC"],
            "onlineMeeting": ["joinUrl": "https://teams.microsoft.com/l/meetup-join/test"]]], account: account)
        #expect(events.first?.start == CalendarEvent.parseDate("2026-12-18T10:30:00Z"))
        #expect(events.first?.joinURL != nil)
    }

    @Test("Google session calendar decodes timed instances, details, conferences and duplicate copies")
    func googleSession() throws {
        let account = Account(providerID: .googleChat, displayName: "Google", accountIdentifier: "test@example.com")
        let null = NSNull()
        var event = [Any](repeating: null, count: 65)
        event[0] = "event"; event[1] = 0; event[5] = "Meeting"; event[18] = "uid"
        event[35] = [null, [1_797_585_000_000 as Int64], "UTC"]
        event[36] = [null, [1_797_586_800_000 as Int64], "UTC"]
        event[57] = [[[3, "https://meet.google.com/abc-defg-hij", "Video"]]]
        event[64] = "Agenda"
        let payload: [Any] = [["prefetcheventrangeaction.perr", 0, ["sync", [["test@example.com", [event, event]]]]]]
        let data = Data(")]}'\n".utf8) + (try JSONSerialization.data(withJSONObject: payload))
        let parsed = try GoogleCalendarClient.parseSessionEvents(data, account: account)
        #expect(parsed.count == 1)
        #expect(parsed.first?.isAllDay == false)
        #expect(parsed.first?.details == "Agenda")
        #expect(parsed.first?.joinURL?.host == "meet.google.com")
    }

    @Test("Google distinguishes an empty authenticated calendar from an expired or unreadable session")
    func googleEmptyAndExpired() throws {
        let account = Account(providerID: .googleChat, displayName: "Google", accountIdentifier: "test@example.com")
        let empty: [Any] = [["prefetcheventrangeaction.perr", 0, ["sync", [["test@example.com", [Any]()]]]]]
        #expect(try GoogleCalendarClient.parseSessionEvents(JSONSerialization.data(withJSONObject: empty), account: account).isEmpty)
        let nullBlock: [Any] = [["prefetcheventrangeaction.perr", 0, ["sync", [["test@example.com", NSNull(), NSNull(), NSNull()]]]]]
        #expect(try GoogleCalendarClient.parseSessionEvents(JSONSerialization.data(withJSONObject: nullBlock), account: account).isEmpty)
        let expired: [Any] = [["er", NSNull(), NSNull(), NSNull(), NSNull(), 401]]
        #expect(throws: ProviderError.self) {
            try GoogleCalendarClient.parseSessionEvents(JSONSerialization.data(withJSONObject: expired), account: account)
        }
        #expect(throws: ProviderError.self) {
            try GoogleCalendarClient.parseSessionEvents(Data("[]".utf8), account: account)
        }
    }

    @Test("Google RPC errors request sign-in only for an expired session")
    func googleRPCErrorClassification() throws {
        let account = Account(providerID: .googleChat, displayName: "Google", accountIdentifier: "test@example.com")
        for status in [400, 401, 403, 503] {
            let data = try JSONSerialization.data(withJSONObject: [["er", NSNull(), NSNull(), NSNull(), NSNull(), status]])
            do {
                _ = try GoogleCalendarClient.parseSessionEvents(data, account: account)
                Issue.record("An error envelope must not become an empty calendar")
            } catch let error as ProviderError {
                switch (status, error) {
                case (400, .protocolError), (401, .authenticationFailed), (403, .authenticationFailed), (503, .networkFailure): break
                default: Issue.record("Wrong classification for HTTP \(status)")
                }
                if status != 401 { #expect(!error.localizedDescription.lowercased().contains("sign in")) }
            }
        }
    }

    @Test("Calendar bootstrap follows only Google's session exchange and preserves form tokens")
    func googleSessionExchange() throws {
        let html = """
        <form method="post" action="https://calendar.google.com/accounts/SetOSID">
        <input type="hidden" name="authuser" value="0">
        <input name="continue" value="https://calendar.google.com/calendar/u/0/r?a=1&amp;b=2">
        <input name="osidt" value="test+token/=">
        </form>
        """
        let request = try #require(try GoogleCalendarClient.sessionExchangeRequest(Data(html.utf8)))
        #expect(request.httpMethod == "POST")
        var body = URLComponents(); body.percentEncodedQuery = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        #expect(body.queryItems?.first { $0.name == "osidt" }?.value == "test+token/=")
        #expect(body.queryItems?.first { $0.name == "continue" }?.value == "https://calendar.google.com/calendar/u/0/r?a=1&b=2")
        for replacement in ["https://example.com/accounts/SetOSID", "http://calendar.google.com/accounts/SetOSID", "https://calendar.google.com.evil.test/accounts/SetOSID"] {
            let invalid = html.replacingOccurrences(of: "https://calendar.google.com/accounts/SetOSID", with: replacement)
            #expect(try GoogleCalendarClient.sessionExchangeRequest(Data(invalid.utf8)) == nil)
        }
        let loginPage = html.replacingOccurrences(of: "name=\"osidt\"", with: "name=\"password\"")
        #expect(try GoogleCalendarClient.sessionExchangeRequest(Data(loginPage.utf8)) == nil)
    }

    @Test("Calendar-scoped session cookies override Google-wide cookies regardless of order")
    func googleCookieScope() throws {
        let shared = try #require(HTTPCookie(properties: [.name: "OSID", .value: "chat", .domain: ".google.com", .path: "/"]))
        let calendar = try #require(HTTPCookie(properties: [.name: "OSID", .value: "calendar", .domain: "calendar.google.com", .path: "/"]))
        #expect(GoogleCalendarClient.calendarCookieHeader([calendar, shared]) == "OSID=calendar")
        #expect(GoogleCalendarClient.calendarCookieHeader([shared, calendar]) == "OSID=calendar")
    }

    @Test("Google OAuth calendar preserves all-day dates and rejects unsafe conference URLs")
    func googleOAuth() {
        let account = Account(providerID: .googleChat, displayName: "Google", accountIdentifier: "test")
        let parsed = GoogleCalendarClient.parseOAuthEvents([["id": "day", "summary": "Day event",
            "start": ["date": "2026-12-18"], "end": ["date": "2026-12-19"],
            "hangoutLink": "javascript:alert(1)"]], account: account)
        #expect(parsed.first?.isAllDay == true)
        #expect(parsed.first?.start == CalendarEvent.parseDate("2026-12-18"))
        #expect(parsed.first?.joinURL == nil)
        #expect(CalendarEvent.safeURL("https://user:password@example.com") == nil)
    }

    @Test("Calendar snapshots isolate accounts, replace cancelled events, and preserve other ranges")
    func calendarSnapshots() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let first = Account(providerID: .teams, displayName: "First", accountIdentifier: "first")
        let second = Account(providerID: .teams, displayName: "Second", accountIdentifier: "second")
        try await store.upsertAccount(first); try await store.upsertAccount(second)
        let interval = DateInterval(start: Date(timeIntervalSince1970: 100), end: Date(timeIntervalSince1970: 1000))
        let a = CalendarEvent(accountID: first.id, providerID: .teams, remoteID: "same", title: "First", start: interval.start, end: interval.end)
        let b = CalendarEvent(accountID: second.id, providerID: .teams, remoteID: "same", title: "Second", start: interval.start, end: interval.end)
        try await store.replaceCalendarEvents(accountID: first.id, interval: interval, events: [a])
        try await store.replaceCalendarEvents(accountID: second.id, interval: interval, events: [b])
        #expect(try await store.fetchCalendarEvents(interval: interval).count == 2)
        await #expect(throws: SQLiteStoreError.self) {
            try await store.replaceCalendarEvents(accountID: first.id, interval: interval, events: [b])
        }
        #expect(try await store.fetchCalendarEvents(interval: interval).count == 2)
        try await store.replaceCalendarEvents(accountID: first.id, interval: interval, events: [])
        #expect(try await store.fetchCalendarEvents(interval: interval).map(\.accountID) == [second.id])
    }
}
