import Foundation
import MultumCore

private final class BiPHTTPDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}

actor BiPNativeSessions {
    static let shared = BiPNativeSessions()
    private var sessions: [UUID: BiPNativeSession] = [:]

    func session(accountID: UUID) -> BiPNativeSession {
        if let existing = sessions[accountID] { return existing }
        let session = BiPNativeSession()
        sessions[accountID] = session
        return session
    }

    func disconnect(accountID: UUID) async {
        await sessions.removeValue(forKey: accountID)?.disconnect()
    }
}

actor BiPNativeSession {
    private let http: URLSession
    private let socket: BiPWebSocket
    private var cipher: BiPTunnelCipher?
    private var connected: BiPNativeCredentials?
    private var connecting: Task<Void, Error>?

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 25
        let http = URLSession(configuration: configuration, delegate: BiPHTTPDelegate(), delegateQueue: nil)
        self.http = http
        socket = BiPWebSocket(session: http)
    }

    func connect(credentials: AccountCredentials) async throws -> BiPNativeCredentials {
        let captured = try BiPNativeCredentials(credentials: credentials)
        if connected == captured, await socket.isConnected { return captured }
        if let connecting {
            try await connecting.value
            if connected == captured { return captured }
            return try await connect(credentials: credentials)
        }
        let task = Task { try await establish(captured, cookies: credentials.cookies) }
        connecting = task
        do {
            try await task.value
            connecting = nil
            return captured
        } catch {
            connecting = nil
            connected = nil
            cipher = nil
            await socket.close()
            throw error
        }
    }

    func disconnect() async {
        connecting?.cancel()
        connecting = nil
        connected = nil
        cipher = nil
        await socket.close()
    }

    private func establish(_ credentials: BiPNativeCredentials, cookies: [String: String]) async throws {
        try Task.checkCancellation()
        var request = URLRequest(url: URL(string: "https://web.bip.com/web/service/jwt")!)
        request.setValue("Bearer \(credentials.token)", forHTTPHeaderField: "Authorization")
        request.setValue(credentials.fingerprint, forHTTPHeaderField: "fp")
        let (_, response) = try await http.data(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
            throw ProviderError.authenticationFailed("BiP rejected the saved session. Sign in with QR again.")
        }
        let url = URL(string: "https://web.bip.com/")!
        let headers = response.allHeaderFields.reduce(into: [String: String]()) { result, entry in
            if let key = entry.key as? String, let value = entry.value as? String { result[key] = value }
        }
        var nativeCookies = cookies.filter { !$0.key.hasPrefix("_") }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: headers, for: url)
            where cookie.domain == "web.bip.com" || cookie.domain == ".bip.com" || cookie.domain == "bip.com" {
            nativeCookies[cookie.name] = cookie.value
        }
        let cookieHeader = nativeCookies.sorted { $0.key < $1.key }
            .filter { !$0.key.contains(where: { "\r\n;=".contains($0) }) && !$0.value.contains(where: { "\r\n;".contains($0) }) }
            .map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
        var components = URLComponents(string: credentials.socketURL)!
        components.queryItems = (components.queryItems ?? []).filter { !["t", "i"].contains($0.name) }
            + [URLQueryItem(name: "t", value: String(Int64(Date().timeIntervalSince1970 * 1_000))),
               URLQueryItem(name: "i", value: "0")]
        guard let socketURL = components.url else { throw ProviderError.protocolError("Invalid BiP socket URL.") }
        await socket.connect(url: socketURL, cookieHeader: cookieHeader)
        try await openStream()
        let features = try await socket.receive { $0.name == "features" }
        guard features.child("mechanisms")?.children.contains(where: { $0.name == "mechanism" && $0.text == "PLAIN" }) == true else {
            throw ProviderError.protocolError("BiP did not offer its expected XMPP sign-in mechanism.")
        }
        let auth = Data("\0\(credentials.jid)/BipWebClient\0-".utf8).base64EncodedString()
        try await socket.send(BiPXML(name: "auth", attributes: ["xmlns": "urn:ietf:params:xml:ns:xmpp-sasl", "mechanism": "PLAIN"], text: auth))
        let authenticated = try await socket.receive { ["success", "failure"].contains($0.name) }
        guard authenticated.name == "success" else { throw ProviderError.authenticationFailed("BiP XMPP sign-in was rejected.") }
        try await openStream()
        let boundFeatures = try await socket.receive { $0.name == "features" }
        if boundFeatures.child("bind") != nil {
            let id = UUID().uuidString
            try await socket.send(BiPXML(name: "iq", attributes: ["xmlns": BiPWire.client, "type": "set", "id": id],
                children: [BiPXML(name: "bind", attributes: ["xmlns": "urn:ietf:params:xml:ns:xmpp-bind"],
                    children: [BiPXML(name: "resource", text: "BipWebClient")])]))
            let binding = try await socket.receive { $0.name == "iq" && $0.attributes["id"] == id }
            guard binding.attributes["type"] == "result" else { throw ProviderError.authenticationFailed("BiP refused the XMPP resource binding.") }
        }
        if boundFeatures.child("session") != nil {
            let id = UUID().uuidString
            try await socket.send(BiPXML(name: "iq", attributes: ["xmlns": BiPWire.client, "type": "set", "id": id],
                children: [BiPXML(name: "session", attributes: ["xmlns": "urn:ietf:params:xml:ns:xmpp-session"])]))
            let result = try await socket.receive { $0.name == "iq" && $0.attributes["id"] == id }
            guard result.attributes["type"] == "result" else { throw ProviderError.authenticationFailed("BiP refused the XMPP session.") }
        }
        guard let identity = Data(base64Encoded: credentials.identityPrivateKey),
              let mobileIdentity = Data(base64Encoded: credentials.mobileIdentityKey) else {
            throw ProviderError.authenticationFailed("Missing BiP device identity.")
        }
        var tunnel = try BiPTunnelCipher(identityPrivateKey: identity)
        guard tunnel.identity.publicKey.rawRepresentation.base64EncodedString() == credentials.identityPublicKey else {
            throw ProviderError.authenticationFailed("The saved BiP identity keys do not match.")
        }
        let tunnelID = UUID().uuidString
        let hello = BiPXML(name: "hello", attributes: ["xmlns": BiPWire.tunnel], children: [
            BiPXML(name: "tunnelsessionid", attributes: ["xmlns": BiPWire.extensions], text: tunnelID),
            BiPXML(name: "ephemeralkey", attributes: ["xmlns": BiPWire.extensions], text: tunnel.ephemeralPublicKey),
            BiPXML(name: "loginid", attributes: ["xmlns": BiPWire.extensions], text: tunnel.loginID)])
        try await socket.send(BiPWire.envelope(id: UUID().uuidString, jid: credentials.jid, payload: hello))
        let answer = try await socket.receive { $0.child("hello")?.child("tunnelsessionid")?.text == tunnelID }
        guard let remote = answer.child("hello")?.child("ephemeralkey")?.text,
              let mobileEphemeral = Data(base64Encoded: remote) else {
            throw ProviderError.protocolError("BiP mobile did not complete the paired-device handshake.")
        }
        // The phone advertises ticker encryption with feature `t` in hello; retain the captured
        // negotiated value when the phone omits its feature list in a resumed session.
        let helloFeatures = answer.child("hello")?.child("fl")?.children.filter { $0.name == "f" }
        let ticker = helloFeatures.map { $0.contains(where: { $0.text == "t" }) } ?? credentials.tickerEncryption
        try tunnel.establish(username: credentials.username, mobileIdentity: mobileIdentity,
            mobileEphemeral: mobileEphemeral, ticker: ticker)
        cipher = tunnel
        try Task.checkCancellation()
        connected = credentials
    }

    private func openStream() async throws {
        try await socket.send(BiPXML(name: "open", attributes: ["xmlns": "urn:ietf:params:xml:ns:xmpp-framing",
            "to": "tims.turkcell.com.tr", "version": "1.0", "xml:lang": "en"]))
    }

    func relay(event: String, payload: Data, type: String = "json", receipt: Bool = false) async throws -> BiPXML {
        guard let credentials = connected, let cipher else { throw ProviderError.networkFailure("BiP Native is disconnected.") }
        let id = UUID().uuidString
        let sealed = try cipher.seal(payload)
        let relay = BiPXML(name: "relayMessage", attributes: ["type": type, "event": event], children: [
            BiPXML(name: "data", text: sealed.data), BiPXML(name: "sign", text: sealed.signature)])
        do {
            try await socket.send(BiPWire.envelope(id: id, jid: credentials.jid, request: receipt ? 3 : 4, payload: relay))
            let response = try await socket.receive { stanza in
                if receipt { return stanza.child("received", namespace: BiPWire.receipts)?.attributes["id"] == id }
                return stanza.child("relayMessage")?.attributes["id"] == id
                    || (stanza.attributes["id"] == id && (stanza.child("relayMessage") != nil || stanza.attributes["type"] == "error"))
            }
            if response.attributes["type"] == "error" { throw ProviderError.protocolError("BiP rejected the \(event) request.") }
            if receipt { return response }
            guard var responseRelay = response.child("relayMessage"),
                  let encrypted = responseRelay.child("data")?.text, let tag = responseRelay.child("sign")?.text else {
                throw ProviderError.protocolError("BiP returned an unauthenticated tunnel response.")
            }
            guard responseRelay.attributes["encoding"] == nil else {
                throw ProviderError.unsupportedCapability("This BiP response uses compression that the native bridge has not negotiated.")
            }
            let data = try cipher.open(data: encrypted, signature: tag)
            guard let text = String(data: data, encoding: .utf8) else { throw ProviderError.protocolError("BiP returned non-UTF8 tunnel data.") }
            responseRelay.children = []
            responseRelay.text = text
            return responseRelay
        } catch {
            // A write may already have reached the phone. Never automatically replay it.
            await disconnect()
            throw error
        }
    }

    func json(event: String, body: [String: String] = [:]) async throws -> Data {
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let result = try await relay(event: event, payload: data)
        return Data(result.text.utf8)
    }
}
