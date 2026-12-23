import Foundation
import MultumCore

/// Direct Teams push transport. Events invalidate the local inbox snapshot;
/// chatsvc remains the source of truth for message content and reactions.
struct TeamsTrouter {
    struct Allocation: Decodable, Sendable {
        let socketio: URL
        let surl: String
        let connectparams: [String: String]
        let ccid: String?
    }

    static func trusted(_ url: URL) -> Bool {
        guard ["https", "wss"].contains(url.scheme?.lowercased() ?? ""), let host = url.host?.lowercased() else { return false }
        return ["trouter.teams.microsoft.com", "trouter.skype.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }

    static func json(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    static func acknowledgement(_ packet: String) throws -> String? {
        guard packet.hasPrefix("3:::"),
              let request = try JSONSerialization.jsonObject(with: Data(packet.dropFirst(4).utf8)) as? [String: Any],
              let id = request["id"], request["method"] != nil else { return nil }
        let headers = request["headers"] as? [String: String] ?? [:]
        var responseHeaders = ["trouter-client": "{\"cd\":0}"]
        if let cv = headers.first(where: { $0.key.lowercased() == "ms-cv" })?.value { responseHeaders["MS-CV"] = cv + ".0" }
        if let trace = headers.first(where: { $0.key.lowercased() == "trouter-request" })?.value { responseHeaders["trouter-request"] = trace }
        return "3:::" + (try json(["id": id, "status": 200, "headers": responseHeaders, "body": ""]))
    }

    /// Push contents are hints, not message state. Only recognized conversation
    /// fields may select a locally known chat for an authenticated history GET.
    static func changedConversationIDs(_ packet: String) -> Set<String> {
        guard packet.hasPrefix("3:::"), packet.utf8.count <= 1_048_576,
              let root = try? JSONSerialization.jsonObject(with: Data(packet.dropFirst(4).utf8)) else { return [] }
        var result = Set<String>()
        func collect(_ value: Any, key: String = "", depth: Int = 0) {
            guard depth < 12, result.count < 100 else { return }
            if let dictionary = value as? [String: Any] {
                for (name, child) in dictionary { collect(child, key: name.lowercased(), depth: depth + 1) }
            } else if let array = value as? [Any] {
                for child in array.prefix(200) { collect(child, key: key, depth: depth + 1) }
            } else if let text = value as? String {
                if ["body", "payload", "resource"].contains(key), let data = text.data(using: .utf8),
                   let child = try? JSONSerialization.jsonObject(with: data) {
                    collect(child, depth: depth + 1)
                }
                var candidate: String?
                if ["conversationid", "threadid", "chatid"].contains(key) { candidate = text }
                if ["conversationlink", "resourcelink"].contains(key), let range = text.range(of: "/conversations/") {
                    candidate = String(text[range.upperBound...].prefix { $0 != "/" && $0 != "?" })
                }
                if let raw = candidate, let id = raw.removingPercentEncoding,
                   id.hasPrefix("19:"), id.count <= 512, !id.contains(where: \.isWhitespace) {
                    result.insert(id)
                }
            }
        }
        collect(root)
        return result
    }

    static func request(_ url: URL, method: String = "GET", credentials: AccountCredentials, body: Data? = nil) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = method
        request.httpBody = body
        request.setValue(TeamsChatServiceClient.skypeToken(from: credentials), forHTTPHeaderField: "X-Skypetoken")
        if let bearer = TeamsChatServiceClient.mtToken(from: credentials) {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        request.setValue("True", forHTTPHeaderField: "X-MS-Migration")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ProviderError.networkFailure("Teams push registration failed.")
        }
        return data
    }

    static func listen(credentials: AccountCredentials, onReady: @escaping @Sendable () async -> Void,
                       onChange: @escaping @Sendable (Set<String>) async -> Void) async throws {
        let personal = TeamsChatServiceClient.baseURL(from: credentials).contains("live.com")
        let root = personal ? "https://go.trouter.skype.com" : "https://go.trouter.teams.microsoft.com"
        let endpoint = UUID().uuidString.lowercased()
        let data = try await request(URL(string: "\(root)/v4/a?epid=\(endpoint)")!, method: "POST", credentials: credentials, body: Data())
        let allocation = try JSONDecoder().decode(Allocation.self, from: data)
        guard trusted(allocation.socketio), let serviceURL = URL(string: allocation.surl), trusted(serviceURL),
              !allocation.connectparams.isEmpty else { throw ProviderError.protocolError("Invalid Teams push endpoint.") }
        var components = URLComponents(url: allocation.socketio.appendingPathComponent("socket.io/1/"), resolvingAgainstBaseURL: false)!
        var query = allocation.connectparams.map { URLQueryItem(name: $0.key, value: $0.value) }
        query += [URLQueryItem(name: "v", value: "v4"), URLQueryItem(name: "epid", value: endpoint),
                  URLQueryItem(name: "auth", value: "true"), URLQueryItem(name: "timeout", value: "40")]
        if let ccid = allocation.ccid { query.append(URLQueryItem(name: "ccid", value: ccid)) }
        components.queryItems = query
        let handshake = try await request(components.url!, credentials: credentials)
        let sessionID = String(decoding: handshake, as: UTF8.self).split(separator: ":").first.map(String.init) ?? ""
        guard !sessionID.isEmpty, sessionID.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
            throw ProviderError.protocolError("Invalid Teams push session.")
        }
        components.path += "websocket/\(sessionID)"
        components.scheme = "wss"
        var socketRequest = URLRequest(url: components.url!)
        socketRequest.setValue(TeamsChatServiceClient.skypeToken(from: credentials), forHTTPHeaderField: "X-Skypetoken")
        let session = URLSession(configuration: .ephemeral)
        let socket = session.webSocketTask(with: socketRequest)
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel() }
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Void.self) { tasks in
                tasks.addTask {
                    // Reallocate regularly to refresh registrations and expiring tokens.
                    for _ in 0..<8 {
                        try await Task.sleep(for: .seconds(30))
                        try await socket.send(.string("5:::{\"name\":\"ping\"}"))
                    }
                    socket.cancel(with: .goingAway, reason: nil)
                }
                tasks.addTask {
                    while !Task.isCancelled {
                        let message = try await socket.receive()
                        let packet: String
                        switch message {
                        case .string(let value): packet = value
                        case .data(let value): packet = String(decoding: value, as: UTF8.self)
                        @unknown default: continue
                        }
                        if packet.hasPrefix("1:") {
                            var headers = ["X-MS-Migration": "True"]
                            if let bearer = TeamsChatServiceClient.mtToken(from: credentials) { headers["Authorization"] = "Bearer \(bearer)" }
                            let authentication = try json(["name": "user.authenticate", "args": [["headers": headers, "connectparams": allocation.connectparams]]])
                            try await socket.send(.string("5:::" + authentication))
                            try await register(allocation: allocation, endpoint: endpoint, personal: personal, credentials: credentials)
                            await onReady()
                            await onChange([])
                        } else if packet.hasPrefix("2:") {
                            try await socket.send(.string("2::"))
                        } else if let ack = try acknowledgement(packet) {
                            // Acknowledge before any disk/network work, including opaque compressed bodies.
                            try await socket.send(.string(ack))
                            await onChange(changedConversationIDs(packet))
                        } else if packet.hasPrefix("0:") || packet.hasPrefix("7:") {
                            throw ProviderError.networkFailure("Teams push connection closed.")
                        } else if packet.hasPrefix("5:") && packet.contains("message_loss") {
                            await onChange([])
                        }
                    }
                }
                try await tasks.next()
                tasks.cancelAll()
            }
        } onCancel: { socket.cancel(with: .goingAway, reason: nil) }
    }

    private static func register(allocation: Allocation, endpoint: String, personal: Bool, credentials: AccountCredentials) async throws {
        let registrar = personal ? "https://edge.skype.com/registrar/prod/v2/registrations" : "https://teams.microsoft.com/registrar/prod/V2/registrations"
        let body: [String: Any] = [
            "registrationId": endpoint, "nodeId": "",
            "clientDescription": ["appId": "TeamsCDLWebWorker", "templateKey": personal ? "TeamsCDLWebWorker_2.6" : "TeamsCDLWebWorker_2.1",
                                  "platform": "edge", "platformUIVersion": "1.0", "languageId": "en-US", "aesKey": "", "productContext": personal ? "TFL" : ""],
            "transports": ["TROUTER": [["context": "", "path": allocation.surl, "ttl": 600]]]
        ]
        _ = try await request(URL(string: registrar)!, method: "POST", credentials: credentials, body: JSONSerialization.data(withJSONObject: body))
    }
}
