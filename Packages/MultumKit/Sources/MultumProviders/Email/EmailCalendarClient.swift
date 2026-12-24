import Foundation
import MultumCore

extension EmailProvider: CalendarEventProviding {
    public func calendarEvents(account: Account, credentials: AccountCredentials, interval: DateInterval) async throws -> [CalendarEvent] {
        guard !account.isDemo else { return [] }
        guard let token = credentials.secrets["accessToken"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            return []
        }
        let service = account.config["mailOAuthService"]?.lowercased() ?? ""
        switch service {
        case "google":
            return try await EmailCalendarClient.googleEvents(account: account, token: token, interval: interval)
        case "microsoft":
            return try await EmailCalendarClient.microsoftEvents(account: account, token: token, interval: interval)
        default:
            return []
        }
    }
}

enum EmailCalendarClient {
    private static let transport: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    static func googleEvents(account: Account, token: String, interval: DateInterval) async throws -> [CalendarEvent] {
        var events: [CalendarEvent] = []
        var pageToken: String?
        var visited = Set<String>()
        repeat {
            try Task.checkCancellation()
            var url = URLComponents(string: "https://www.googleapis.com/calendar/v3/calendars/primary/events")!
            url.queryItems = [
                URLQueryItem(name: "timeMin", value: interval.start.ISO8601Format()),
                URLQueryItem(name: "timeMax", value: interval.end.ISO8601Format()),
                URLQueryItem(name: "singleEvents", value: "true"),
                URLQueryItem(name: "orderBy", value: "startTime"),
                URLQueryItem(name: "maxResults", value: "250")
            ]
            if let pageToken {
                url.queryItems?.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            var request = URLRequest(url: url.url!)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let data = try await read(request, providerName: "Gmail")
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = root["items"] as? [[String: Any]] else {
                throw ProviderError.protocolError("Google returned an unreadable calendar.")
            }
            events += GoogleCalendarClient.parseOAuthEvents(items, account: account)
            pageToken = root["nextPageToken"] as? String
            if let pageToken, !visited.insert(pageToken).inserted {
                throw ProviderError.protocolError("Google returned a repeated calendar page.")
            }
        } while pageToken != nil
        return events
    }

    static func microsoftEvents(account: Account, token: String, interval: DateInterval) async throws -> [CalendarEvent] {
        var components = URLComponents(string: "https://graph.microsoft.com/v1.0/me/calendarView")!
        components.queryItems = [
            URLQueryItem(name: "startDateTime", value: interval.start.ISO8601Format()),
            URLQueryItem(name: "endDateTime", value: interval.end.ISO8601Format()),
            URLQueryItem(name: "$top", value: "100"),
            URLQueryItem(name: "$orderby", value: "start/dateTime asc")
        ]
        var nextURL: URL? = components.url
        var visited = Set<URL>()
        var result: [CalendarEvent] = []
        while let url = nextURL {
            try Task.checkCancellation()
            guard visited.insert(url).inserted else {
                throw ProviderError.protocolError("Outlook returned a repeated calendar page.")
            }
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let data = try await read(request, providerName: "Outlook")
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = root["value"] as? [[String: Any]] else {
                throw ProviderError.protocolError("Outlook returned an unreadable calendar.")
            }
            result += TeamsCalendarClient.parseEvents(items, account: account)
            if let next = root["@odata.nextLink"] as? String,
               let parsed = URL(string: next),
               parsed.scheme == "https",
               parsed.host?.lowercased() == "graph.microsoft.com" {
                nextURL = parsed
            } else {
                nextURL = nil
            }
        }
        return result
    }

    private static func read(_ request: URLRequest, providerName: String) async throws -> Data {
        let (data, response) = try await transport.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ProviderError.networkFailure("\(providerName) calendar request returned no HTTP response.")
        }
        if http.statusCode == 401 {
            throw ProviderError.authenticationFailed("Re-sign in to \(providerName) in Settings to load calendar events.")
        }
        if http.statusCode == 403 {
            let detail = String(data: data, encoding: .utf8)?
                .replacingOccurrences(of: "\n", with: " ")
                .prefix(240) ?? ""
            throw ProviderError.authenticationFailed("This \(providerName) session returned HTTP 403: \(detail)")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ProviderError.protocolError("\(providerName) calendar request failed (HTTP \(http.statusCode)).")
        }
        return data
    }
}
