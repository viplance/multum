import Foundation
import MultumCore

extension GoogleChatProvider: CalendarEventProviding {
    public func calendarEvents(account: Account, credentials: AccountCredentials, interval: DateInterval) async throws -> [CalendarEvent] {
        try await GoogleCalendarClient.events(account: account, credentials: credentials, interval: interval)
    }
}

public enum GoogleCalendarClient {
    private static let transport: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    public static func events(account: Account, credentials: AccountCredentials, interval: DateInterval) async throws -> [CalendarEvent] {
        if let token = credentials.secrets["accessToken"], !token.isEmpty {
            return try await oauthEvents(account: account, token: token, interval: interval)
        }
        let address = account.accountIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard address.contains("@") else {
            throw ProviderError.authenticationFailed("Open Google sign-in in Accounts to identify your calendar.")
        }
        let days = [Int(floor(interval.start.timeIntervalSince1970 / 86400)) - 1,
                    Int(ceil(interval.end.timeIntervalSince1970 / 86400)) + 1]
        let null = NSNull()
        let query: [Any] = [[[address], [null, null, days[0], days[1]],
                             [null, 3, "calendar.web_20260909.10_p0"], [null, 1, 1, 1, 1, null, 0, 0]]]
        let payload = String(decoding: try JSONSerialization.data(withJSONObject: query), as: UTF8.self)
        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "f.req", value: payload)]
        var request = URLRequest(url: URL(string: "https://calendar.google.com/calendar/u/0/sync.prefetcheventrange")!)
        request.httpMethod = "POST"
        request.httpBody = Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        let cookies = credentials.cookies.filter { !$0.key.hasPrefix("_") || $0.key.hasPrefix("__Secure-") || $0.key.hasPrefix("__Host-") }
        request.setValue(cookies.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        request.setValue("application/x-www-form-urlencoded;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "X-Is-Xhr-Request")
        request.setValue("1", forHTTPHeaderField: "X-If-No-Redirect")
        request.setValue("https://calendar.google.com", forHTTPHeaderField: "Origin")
        request.setValue("https://calendar.google.com/calendar/u/0/r", forHTTPHeaderField: "Referer")
        let data = try await read(request)
        return try parseSessionEvents(data, account: account).filter { $0.start < interval.end && $0.end >= interval.start }
    }

    private static func read(_ original: URLRequest) async throws -> Data {
        var request = original
        request.timeoutInterval = 25
        let (data, response) = try await transport.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw ProviderError.authenticationFailed("Sign in to Google again in Accounts to load calendar events.") }
        if status == 403 { throw ProviderError.authenticationFailed("This Google session does not have calendar access.") }
        guard (200..<300).contains(status) else { throw ProviderError.networkFailure("Google Calendar is unavailable (HTTP \(status)).") }
        return data
    }

    private static func oauthEvents(account: Account, token: String, interval: DateInterval) async throws -> [CalendarEvent] {
        var events: [CalendarEvent] = []
        var pageToken: String?
        var visited = Set<String>()
        repeat {
            try Task.checkCancellation()
            var url = URLComponents(string: "https://www.googleapis.com/calendar/v3/calendars/primary/events")!
            url.queryItems = [URLQueryItem(name: "timeMin", value: interval.start.ISO8601Format()),
                              URLQueryItem(name: "timeMax", value: interval.end.ISO8601Format()),
                              URLQueryItem(name: "singleEvents", value: "true"), URLQueryItem(name: "orderBy", value: "startTime"),
                              URLQueryItem(name: "maxResults", value: "250")]
            if let pageToken { url.queryItems?.append(URLQueryItem(name: "pageToken", value: pageToken)) }
            var request = URLRequest(url: url.url!)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let data = try await read(request)
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = root["items"] as? [[String: Any]] else {
                throw ProviderError.protocolError("Google returned an unreadable calendar.")
            }
            events += parseOAuthEvents(items, account: account)
            pageToken = root["nextPageToken"] as? String
            if let pageToken, !visited.insert(pageToken).inserted { throw ProviderError.protocolError("Google returned a repeated calendar page.") }
        } while pageToken != nil
        return events
    }

    public static func parseOAuthEvents(_ items: [[String: Any]], account: Account) -> [CalendarEvent] {
        items.compactMap { item in
            guard item["status"] as? String != "cancelled", let id = item["id"] as? String,
                  let startObject = item["start"] as? [String: Any], let endObject = item["end"] as? [String: Any],
                  let start = CalendarEvent.parseDate(startObject["dateTime"] as? String ?? startObject["date"] as? String),
                  let end = CalendarEvent.parseDate(endObject["dateTime"] as? String ?? endObject["date"] as? String), end >= start else { return nil }
            let conference = item["conferenceData"] as? [String: Any]
            let video = (conference?["entryPoints"] as? [[String: Any]])?.first { $0["entryPointType"] as? String == "video" }
            let organizer = item["organizer"] as? [String: Any]
            return CalendarEvent(accountID: account.id, providerID: account.providerID, remoteID: id,
                                 title: item["summary"] as? String ?? "", start: start, end: end,
                                 isAllDay: startObject["date"] != nil, details: item["description"] as? String ?? "",
                                 location: item["location"] as? String ?? "", organizer: organizer?["displayName"] as? String ?? "",
                                 joinURL: CalendarEvent.safeURL(video?["uri"] as? String ?? item["hangoutLink"] as? String),
                                 sourceURL: CalendarEvent.safeURL(item["htmlLink"] as? String))
        }
    }

    public static func parseSessionEvents(_ data: Data, account: Account) throws -> [CalendarEvent] {
        var text = String(decoding: data, as: UTF8.self)
        if text.hasPrefix(")]}'") { text = String(text.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let root = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[Any]], let envelope = root.first else {
            throw ProviderError.protocolError("Google returned an unreadable calendar.")
        }
        if envelope.first as? String == "er" {
            throw ProviderError.authenticationFailed("Sign in to Google again in Accounts to load calendar events.")
        }
        guard envelope.first as? String == "prefetcheventrangeaction.perr", envelope.count > 2,
              let payload = envelope[2] as? [Any], payload.count > 1, let blocks = payload[1] as? [[Any]], !blocks.isEmpty else {
            throw ProviderError.protocolError("Google did not return an accessible calendar.")
        }
        var result: [CalendarEvent] = []
        var seen = Set<String>()
        for block in blocks {
            guard block.count > 1, let entries = block[1] as? [[Any]] else { throw ProviderError.protocolError("Google returned an unreadable calendar.") }
            for entry in entries {
                if entry.count > 1, (entry[1] as? NSNumber)?.intValue == 2 { continue }
                guard entry.count > 36, let id = entry[0] as? String,
                      let startTuple = entry[35] as? [Any], let endTuple = entry[36] as? [Any],
                      let (start, allDay) = timestamp(startTuple), let (end, _) = timestamp(endTuple), end >= start else {
                    throw ProviderError.protocolError("Google returned an unreadable calendar event.")
                }
                let uid = entry.count > 18 ? entry[18] as? String ?? id : id
                guard seen.insert(uid + ":" + String(start.timeIntervalSince1970)).inserted else { continue }
                let join = entry.count > 57 ? videoURL(entry[57]) : nil
                let meet = entry.count > 45 ? entry[45] as? String : nil
                let details = entry.count > 64 ? entry[64] as? String ?? "" : ""
                let organizer = entry.count > 9 ? (entry[9] as? [Any])?.first as? String ?? "" : ""
                result.append(CalendarEvent(accountID: account.id, providerID: account.providerID, remoteID: id,
                                            title: entry[5] as? String ?? "", start: start, end: end, isAllDay: allDay,
                                            details: details, location: entry[7] as? String ?? "", organizer: organizer,
                                            joinURL: join ?? CalendarEvent.safeURL(meet), sourceURL: CalendarEvent.safeURL(entry[2] as? String)))
            }
        }
        return result.sorted { $0.start < $1.start }
    }

    private static func timestamp(_ tuple: [Any]) -> (Date, Bool)? {
        let milliseconds: Double
        let allDay: Bool
        if tuple.count > 1, let nested = tuple[1] as? [Any], let value = nested.first as? NSNumber {
            milliseconds = value.doubleValue; allDay = false
        } else if let value = tuple.first as? NSNumber {
            milliseconds = value.doubleValue; allDay = true
        } else { return nil }
        guard milliseconds.isFinite, milliseconds > -2_208_988_800_000, milliseconds < 4_133_980_800_000 else { return nil }
        let instant = Date(timeIntervalSince1970: milliseconds / 1000)
        if allDay {
            var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(secondsFromGMT: 0)!
            guard let date = Calendar.current.date(from: utc.dateComponents([.year, .month, .day], from: instant)) else { return nil }
            return (date, true)
        }
        return (instant, false)
    }

    private static func videoURL(_ value: Any, depth: Int = 0) -> URL? {
        guard depth < 4, let array = value as? [Any] else { return nil }
        if array.count > 1, (array[0] as? NSNumber)?.intValue == 3, let url = CalendarEvent.safeURL(array[1] as? String) { return url }
        return array.lazy.compactMap { videoURL($0, depth: depth + 1) }.first
    }
}
