import Foundation
import OSLog
import MultumCore
import WebKit

private let googleCalendarLogger = Logger(subsystem: "enotix.MultumChat", category: "GoogleCalendar")

extension GoogleChatProvider: CalendarEventProviding {
    public func calendarEvents(account: Account, credentials: AccountCredentials, interval: DateInterval) async throws -> [CalendarEvent] {
        return try await GoogleCalendarClient.events(account: account, credentials: credentials, interval: interval)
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
        request.setValue("application/x-www-form-urlencoded;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "X-Is-Xhr-Request")
        request.setValue("1", forHTTPHeaderField: "X-If-No-Redirect")
        request.setValue("https://calendar.google.com", forHTTPHeaderField: "Origin")
        request.setValue("https://calendar.google.com/calendar/u/0/r", forHTTPHeaderField: "Referer")
        let browserStore = await MainActor.run { WebAccountDataStore.saved(accountID: account.id, cookies: credentials.cookies) }
        let browserCookies = await browserStore.httpCookieStore.allCookies()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .always
        configuration.httpCookieStorage?.cookieAcceptPolicy = .always
        if browserCookies.isEmpty {
            for (name, value) in credentials.cookies where !name.hasPrefix("_") || name.hasPrefix("__Secure-") || name.hasPrefix("__Host-") {
                if let cookie = HTTPCookie(properties: [.name: name, .value: value, .domain: ".google.com", .path: "/", .secure: "TRUE"]) {
                    configuration.httpCookieStorage?.setCookie(cookie)
                }
            }
        } else {
            for cookie in browserCookies { configuration.httpCookieStorage?.setCookie(cookie) }
        }
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        func fetchEvents() async throws -> [CalendarEvent] {
            var authenticated = request
            // A calendar-scoped OSID must take precedence over an OSID from another Google service.
            authenticated.setValue(Self.calendarCookieHeader(configuration.httpCookieStorage?.cookies(for: request.url!) ?? []), forHTTPHeaderField: "Cookie")
            let data = try await read(authenticated, session: session)
            return try parseSessionEvents(data, account: account)
        }
        let events: [CalendarEvent]
        do { events = try await fetchEvents() }
        catch ProviderError.authenticationFailed {
            try await establishCalendarSession(session: session)
            events = try await fetchEvents()
        }
        // Retain domain/path information; never flatten Calendar's OSID into Chat credentials.
        for cookie in configuration.httpCookieStorage?.cookies ?? [] where cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == "calendar.google.com" {
            try Task.checkCancellation()
            await browserStore.httpCookieStore.setCookie(cookie)
        }
        return events.filter { $0.start < interval.end && $0.end >= interval.start }
    }

    private static func read(_ original: URLRequest, session: URLSession = transport) async throws -> Data {
        var request = original
        request.timeoutInterval = 25
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let contentType = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? "unknown"
        if status == 401 {
            googleCalendarLogger.warning("Google Calendar HTTP 401 contentType=\(contentType, privacy: .public) bytes=\(data.count, privacy: .public)")
            throw ProviderError.authenticationFailed("Sign in to Google again in Accounts to load calendar events.")
        }
        if status == 403 {
            googleCalendarLogger.warning("Google Calendar HTTP 403 contentType=\(contentType, privacy: .public) bytes=\(data.count, privacy: .public)")
            throw ProviderError.authenticationFailed("This Google session does not have calendar access.")
        }
        guard (200..<300).contains(status) else {
            googleCalendarLogger.error("Google Calendar HTTP \(status, privacy: .public) contentType=\(contentType, privacy: .public) bytes=\(data.count, privacy: .public)")
            throw ProviderError.networkFailure("Google Calendar is unavailable (HTTP \(status)).")
        }
        return data
    }

    private static let browserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15"

    static func calendarCookieHeader(_ cookies: [HTTPCookie]) -> String {
        var values: [String: String] = [:]
        for cookie in cookies.sorted(by: { ($0.domain.count, $0.path.count) < ($1.domain.count, $1.path.count) }) {
            values[cookie.name] = cookie.value
        }
        return values.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    private static func establishCalendarSession(session: URLSession) async throws {
        var request = URLRequest(url: URL(string: "https://calendar.google.com/calendar/u/0/r")!)
        request.timeoutInterval = 25
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        let (page, response) = try await session.data(for: request)
        guard response.url?.host == "accounts.google.com", response.url?.path == "/ServiceLogin" else {
            googleCalendarLogger.info("Calendar bootstrap did not redirect to ServiceLogin (host=\(response.url?.host ?? "nil", privacy: .public))")
            return
        }
        guard let exchange = try sessionExchangeRequest(page) else {
            googleCalendarLogger.warning("Calendar bootstrap redirected to ServiceLogin without SetOSID form (bytes=\(page.count, privacy: .public))")
            throw ProviderError.authenticationFailed("Sign in to Google again in Accounts to load calendar events.")
        }
        // Google auto-submits this form with JavaScript. URLSession follows HTTP redirects only.
        _ = try await session.data(for: exchange)
        googleCalendarLogger.info("Calendar bootstrap completed SetOSID exchange")
    }

    static func sessionExchangeRequest(_ page: Data) throws -> URLRequest? {
        let html = String(decoding: page, as: UTF8.self)
        func matches(_ pattern: String, in text: String) throws -> [String] {
            let regex = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
            return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
                Range($0.range, in: text).map { String(text[$0]) }
            }
        }
        func attributes(_ tag: String) throws -> [String: String] {
            let regex = try NSRegularExpression(pattern: #"([a-zA-Z]+)\s*=\s*(["'])(.*?)\2"#, options: [.dotMatchesLineSeparators])
            var result: [String: String] = [:]
            for match in regex.matches(in: tag, range: NSRange(tag.startIndex..., in: tag)) {
                guard let key = Range(match.range(at: 1), in: tag), let value = Range(match.range(at: 3), in: tag) else { continue }
                result[String(tag[key]).lowercased()] = String(tag[value]).replacingOccurrences(of: "&amp;", with: "&")
                    .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&quot;", with: "\"")
            }
            return result
        }
        for form in try matches(#"<form\b[^>]*>.*?</form\s*>"#, in: html) {
            guard let opening = form.firstIndex(of: ">") else { continue }
            let attrs = try attributes(String(form[...opening]))
            guard attrs["method"]?.lowercased() == "post", let action = attrs["action"],
                  let url = URL(string: action), url.scheme == "https", url.host == "calendar.google.com",
                  url.path == "/accounts/SetOSID", url.user == nil, url.password == nil,
                  url.port == nil || url.port == 443 else { continue }
            var fields: [URLQueryItem] = []
            for input in try matches(#"<input\b[^>]*>"#, in: form) {
                let attrs = try attributes(input)
                guard let name = attrs["name"], ["authuser", "continue", "osidt", "nojssubmit"].contains(name), let value = attrs["value"] else { continue }
                fields.append(URLQueryItem(name: name, value: value))
            }
            guard fields.contains(where: { $0.name == "osidt" && !($0.value ?? "").isEmpty }) else { continue }
            guard let next = fields.first(where: { $0.name == "continue" })?.value.flatMap(URL.init(string:)),
                  next.scheme == "https", next.host == "calendar.google.com", next.user == nil, next.password == nil else { continue }
            var encoded = URLComponents(); encoded.queryItems = fields
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = Data((encoded.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
            request.timeoutInterval = 25
            request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            return request
        }
        return nil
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
                googleCalendarLogger.error("Google OAuth calendar unreadable accountID=\(account.id.uuidString, privacy: .public) bytes=\(data.count, privacy: .public)")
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
        let hadXSSI = text.hasPrefix(")]}'")
        if hadXSSI { text = String(text.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines) }
        let jsonObject: Any
        do {
            jsonObject = try JSONSerialization.jsonObject(with: Data(text.utf8))
        } catch {
            let looksHTML = text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<")
            googleCalendarLogger.error("Google session calendar JSON parse failed accountID=\(account.id.uuidString, privacy: .public) bytes=\(data.count, privacy: .public) xssi=\(hadXSSI, privacy: .public) looksHTML=\(looksHTML, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            throw error
        }
        guard let root = jsonObject as? [[Any]], let envelope = root.first else {
            googleCalendarLogger.error("Google session calendar root unreadable accountID=\(account.id.uuidString, privacy: .public) bytes=\(data.count, privacy: .public) xssi=\(hadXSSI, privacy: .public) rootType=\(String(describing: type(of: jsonObject)), privacy: .public)")
            throw ProviderError.protocolError("Google returned an unreadable calendar.")
        }
        if envelope.first as? String == "er" {
            let status = envelope.count > 5 ? (envelope[5] as? NSNumber)?.intValue ?? 0 : 0
            googleCalendarLogger.warning("Google session calendar RPC error accountID=\(account.id.uuidString, privacy: .public) status=\(status, privacy: .public)")
            switch status {
            case 401:
                throw ProviderError.authenticationFailed("Sign in to Google again in Accounts to load calendar events.")
            case 403:
                throw ProviderError.authenticationFailed("This Google session does not have calendar access (HTTP 403).")
            case 500...599:
                throw ProviderError.networkFailure("Google Calendar is unavailable (HTTP \(status)).")
            default:
                throw ProviderError.protocolError("Google Calendar rejected the calendar request (HTTP \(status)).")
            }
        }
        guard envelope.first as? String == "prefetcheventrangeaction.perr", envelope.count > 2,
              let payload = envelope[2] as? [Any], payload.count > 1, let blocks = payload[1] as? [[Any]], !blocks.isEmpty else {
            let tag = envelope.first as? String ?? String(describing: type(of: envelope.first))
            googleCalendarLogger.warning("Google session calendar inaccessible accountID=\(account.id.uuidString, privacy: .public) tag=\(tag, privacy: .public) envelopeCount=\(envelope.count, privacy: .public)")
            throw ProviderError.protocolError("Google did not return an accessible calendar.")
        }
        var result: [CalendarEvent] = []
        var seen = Set<String>()
        for (blockIndex, block) in blocks.enumerated() {
            if block.count > 1, block[1] is NSNull {
                googleCalendarLogger.info("Google session calendar block has null entries accountID=\(account.id.uuidString, privacy: .public) blockIndex=\(blockIndex, privacy: .public) blockCount=\(block.count, privacy: .public)")
                continue
            }
            guard block.count > 1, let entries = block[1] as? [[Any]] else {
                let elementType = block.count > 1 ? String(describing: type(of: block[1])) : "missing"
                googleCalendarLogger.error("Google session calendar block unreadable accountID=\(account.id.uuidString, privacy: .public) blockIndex=\(blockIndex, privacy: .public) blockCount=\(block.count, privacy: .public) elementType=\(elementType, privacy: .public)")
                throw ProviderError.protocolError("Google returned an unreadable calendar.")
            }
            for entry in entries {
                if entry.count > 1, (entry[1] as? NSNumber)?.intValue == 2 { continue }
                guard entry.count > 36, let id = entry[0] as? String,
                      let startTuple = entry[35] as? [Any], let endTuple = entry[36] as? [Any],
                      let (start, allDay) = timestamp(startTuple), let (end, _) = timestamp(endTuple), end >= start else {
                    googleCalendarLogger.error("Google session calendar event unreadable accountID=\(account.id.uuidString, privacy: .public) blockIndex=\(blockIndex, privacy: .public) entryCount=\(entry.count, privacy: .public)")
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
