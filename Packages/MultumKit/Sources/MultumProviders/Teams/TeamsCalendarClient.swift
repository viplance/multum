import Foundation
import MultumCore

extension TeamsProvider: CalendarEventProviding {
    public func calendarEvents(account: Account, credentials: AccountCredentials, interval: DateInterval) async throws -> [CalendarEvent] {
        try await readWithRenewal(account: account, credentials: credentials) { current in
            try await TeamsCalendarClient.events(account: account, credentials: current, interval: interval)
        }
    }
}

public enum TeamsCalendarClient {
    private static let transport: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    public static func events(account: Account, credentials: AccountCredentials, interval: DateInterval) async throws -> [CalendarEvent] {
        if let bearer = TeamsChatServiceClient.mtToken(from: credentials),
           let skype = TeamsChatServiceClient.skypeToken(from: credentials),
           let base = TeamsChatServiceClient.mtBaseURL(from: credentials),
           let baseURL = URL(string: base), baseURL.scheme == "https",
           ["teams.microsoft.com", "teams.cloud.microsoft", "teams.live.com"].contains(baseURL.host?.lowercased() ?? ""),
           baseURL.user == nil, baseURL.password == nil, baseURL.port == nil || baseURL.port == 443,
           baseURL.path.hasPrefix("/api/mt/") {
            var result: [CalendarEvent] = []
            for page in 0..<40 {
                try Task.checkCancellation()
                var components = URLComponents(string: base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v2.1/me/calendars/calendarView")!
                components.queryItems = [
                    URLQueryItem(name: "startDate", value: interval.start.ISO8601Format()),
                    URLQueryItem(name: "endDate", value: interval.end.ISO8601Format()),
                    URLQueryItem(name: "$top", value: "100"), URLQueryItem(name: "$skip", value: String(page * 100)),
                    URLQueryItem(name: "$orderby", value: "startTime asc")
                ]
                var request = URLRequest(url: components.url!)
                request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
                request.setValue("skypetoken=\(skype)", forHTTPHeaderField: "Authentication")
                let data = try await read(request)
                let items = try eventObjects(data)
                result += parseEvents(items, account: account)
                if items.count < 100 { return filtered(result, interval: interval) }
            }
            throw ProviderError.protocolError("The calendar returned too many events. Try a shorter date range.")
        }
        guard let bearer = TeamsChatServiceClient.graphToken(from: credentials) else {
            throw ProviderError.authenticationFailed("Sign in to Microsoft Teams again to load calendar events.")
        }
        var components = URLComponents(string: "https://graph.microsoft.com/v1.0/me/calendarView")!
        components.queryItems = [URLQueryItem(name: "startDateTime", value: interval.start.ISO8601Format()),
                                 URLQueryItem(name: "endDateTime", value: interval.end.ISO8601Format()),
                                 URLQueryItem(name: "$top", value: "100"), URLQueryItem(name: "$orderby", value: "start/dateTime")]
        var next = components.url
        var events: [CalendarEvent] = []
        var visited = Set<URL>()
        while let url = next {
            guard url.scheme == "https", url.host == "graph.microsoft.com", url.user == nil, url.password == nil,
                  url.port == nil || url.port == 443, visited.insert(url).inserted else {
                throw ProviderError.protocolError("Microsoft returned an unexpected calendar page.")
            }
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
            request.setValue("outlook.timezone=\"UTC\"", forHTTPHeaderField: "Prefer")
            let data = try await read(request)
            events += parseEvents(try eventObjects(data), account: account)
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            next = (json?["@odata.nextLink"] as? String).flatMap(URL.init(string:))
        }
        return filtered(events, interval: interval)
    }

    private static func read(_ request: URLRequest) async throws -> Data {
        var request = request
        request.timeoutInterval = 25
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await transport.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw ProviderError.authenticationFailed("Calendar session expired (HTTP 401). Sign in to Teams again.") }
        if status == 403 { throw ProviderError.authenticationFailed("This Teams account does not allow access to its calendar.") }
        guard (200..<300).contains(status) else { throw ProviderError.networkFailure("Microsoft calendar is unavailable (HTTP \(status)).") }
        return data
    }

    private static func eventObjects(_ data: Data) throws -> [[String: Any]] {
        let json = try JSONSerialization.jsonObject(with: data)
        if let items = json as? [[String: Any]] { return items }
        if let items = (json as? [String: Any])?["value"] as? [[String: Any]] { return items }
        throw ProviderError.protocolError("Microsoft returned an unreadable calendar.")
    }

    public static func parseEvents(_ items: [[String: Any]], account: Account) -> [CalendarEvent] {
        items.compactMap { item in
            guard item["isCancelled"] as? Bool != true,
                  let id = (item["objectId"] ?? item["id"]) as? String, !id.isEmpty else { return nil }
            let startObject = item["start"] as? [String: Any]
            let endObject = item["end"] as? [String: Any]
            let allDay = (item["isAllDayEvent"] ?? item["isAllDay"]) as? Bool ?? false
            let rawStart = item["startTime"] as? String ?? startObject?["dateTime"] as? String
            let rawEnd = item["endTime"] as? String ?? endObject?["dateTime"] as? String
            guard let start = CalendarEvent.parseDate(allDay ? rawStart.map { String($0.prefix(10)) } : rawStart),
                  let end = CalendarEvent.parseDate(allDay ? rawEnd.map { String($0.prefix(10)) } : rawEnd), end >= start else { return nil }
            let meeting = item["onlineMeeting"] as? [String: Any]
            let location = (item["location"] as? String) ?? (item["location"] as? [String: Any])?["displayName"] as? String ?? ""
            let organizer = (item["organizer"] as? [String: Any])?["emailAddress"] as? [String: Any]
            let body = item["body"] as? [String: Any]
            let details = item["bodyPreview"] as? String ?? body?["content"] as? String ?? ""
            return CalendarEvent(accountID: account.id, providerID: account.providerID, remoteID: id,
                                 title: item["subject"] as? String ?? "", start: start, end: end, isAllDay: allDay,
                                 details: details, location: location,
                                 organizer: item["organizerName"] as? String ?? organizer?["name"] as? String ?? "",
                                 joinURL: CalendarEvent.safeURL(item["skypeTeamsMeetingUrl"] as? String ?? meeting?["joinUrl"] as? String ?? item["onlineMeetingUrl"] as? String),
                                 sourceURL: CalendarEvent.safeURL(item["webLink"] as? String))
        }
    }

    private static func filtered(_ events: [CalendarEvent], interval: DateInterval) -> [CalendarEvent] {
        var seen = Set<String>()
        return events.filter { $0.start < interval.end && $0.end >= interval.start && seen.insert($0.id).inserted }.sorted { $0.start < $1.start }
    }
}
