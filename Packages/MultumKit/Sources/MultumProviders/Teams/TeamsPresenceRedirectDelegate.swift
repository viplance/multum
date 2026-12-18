import Foundation

/// Preserves the presence query when Microsoft routes it to a regional server.
/// Credentials may only follow HTTPS redirects within the original presence service.
final class TeamsPresenceRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let request: URLRequest

    init(request: URLRequest) {
        self.request = request
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(Self.redirectedRequest(original: self.request, response: response, proposed: request))
    }

    static func redirectedRequest(
        original: URLRequest, response: HTTPURLResponse, proposed: URLRequest
    ) -> URLRequest? {
        guard [301, 302, 307, 308].contains(response.statusCode),
              let source = original.url,
              let current = response.url,
              let destination = proposed.url,
              let family = ["presence.teams.microsoft.com", "presence.teams.live.com"].first(where: {
                  belongs(source, to: $0)
              }),
              belongs(current, to: family), belongs(destination, to: family),
              source.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "v1/presence/getpresence",
              destination.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "v1/presence/getpresence" else { return nil }

        var redirected = original
        redirected.url = destination
        return redirected
    }

    private static func belongs(_ url: URL, to family: String) -> Bool {
        guard url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil, let host = url.host?.lowercased() else { return false }
        return host == family || host.hasSuffix("." + family)
    }
}
