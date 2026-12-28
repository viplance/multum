import Foundation

/// Discord Gateway v10 WebSocket client (`wss://gateway.discord.gg/?v=10&encoding=json`).
///
/// Manages connection lifecycle, `HELLO` heartbeat scheduling, `IDENTIFY`, `RESUME`,
/// `RECONNECT`, `INVALID_SESSION`, sequence tracking, and typed dispatch event parsing.
public actor DiscordGateway {
    public static let defaultGatewayURL = URL(string: "wss://gateway.discord.gg/?v=10&encoding=json")!

    private let token: String
    private let gatewayURL: URL
    private let session: URLSession
    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?

    private var sequenceNumber: Int?
    private var sessionID: String?
    private var resumeGatewayURL: URL?
    private var awaitingHeartbeatAck = false
    private var isClosing = false

    private var eventContinuation: AsyncStream<DiscordGatewayEvent>.Continuation?

    public init(
        token: String,
        gatewayURL: URL = DiscordGateway.defaultGatewayURL,
        session: URLSession = .shared
    ) {
        self.token = token
        self.gatewayURL = gatewayURL
        self.session = session
    }

    /// Connects to the Discord Gateway and returns a stream of typed Gateway events.
    public func connect() -> AsyncStream<DiscordGatewayEvent> {
        isClosing = false
        let stream = AsyncStream<DiscordGatewayEvent> { continuation in
            self.eventContinuation = continuation
            continuation.onTermination = { _ in
                Task { await self.disconnect() }
            }
        }
        openSocket(url: resumeGatewayURL ?? gatewayURL)
        return stream
    }

    /// Gracefully closes the Gateway WebSocket connection and stops background tasks.
    public func disconnect() {
        isClosing = true
        heartbeatTask?.cancel()
        heartbeatTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        eventContinuation?.finish()
        eventContinuation = nil
    }

    // MARK: - Socket Management

    private func openSocket(url: URL) {
        heartbeatTask?.cancel()
        receiveTask?.cancel()
        webSocketTask?.cancel(with: .goingAway, reason: nil)

        var request = URLRequest(url: url)
        request.setValue(DiscordClient.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        let task = session.webSocketTask(with: request)
        self.webSocketTask = task
        task.resume()

        receiveTask = Task { [weak self] in
            await self?.receiveLoop(task: task)
        }
    }

    private func receiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled && !isClosing {
            do {
                let message = try await task.receive()
                let data: Data
                switch message {
                case .string(let text):
                    data = Data(text.utf8)
                case .data(let raw):
                    data = raw
                @unknown default:
                    continue
                }
                await handlePayload(data)
            } catch {
                if !isClosing {
                    eventContinuation?.yield(.disconnected(code: nil, reason: error.localizedDescription))
                }
                break
            }
        }
    }

    // MARK: - Payload Handling

    func handlePayload(_ data: Data) async {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let opRaw = object["op"] as? Int,
              let opcode = DiscordGatewayOpcode(rawValue: opRaw) else {
            return
        }

        if let seq = object["s"] as? Int {
            sequenceNumber = seq
        }

        switch opcode {
        case .hello:
            guard let d = object["d"] as? [String: Any],
                  let intervalMs = d["heartbeat_interval"] as? Double else {
                return
            }
            startHeartbeat(intervalSeconds: intervalMs / 1000.0)
            if let sessionID, let sequenceNumber {
                await sendResume(sessionID: sessionID, sequence: sequenceNumber)
            } else {
                await sendIdentify()
            }

        case .heartbeatAck:
            awaitingHeartbeatAck = false

        case .heartbeat:
            await sendHeartbeat()

        case .reconnect:
            eventContinuation?.yield(.reconnecting)
            if let url = resumeGatewayURL ?? Optional(gatewayURL) {
                openSocket(url: url)
            }

        case .invalidSession:
            let resumable = (object["d"] as? Bool) ?? false
            if !resumable {
                sessionID = nil
                sequenceNumber = nil
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if !isClosing {
                await sendIdentify()
            }

        case .dispatch:
            let eventName = object["t"] as? String
            let payloadData = object["d"] as? [String: Any]
            if let event = Self.parseDispatchEvent(name: eventName, data: payloadData) {
                if case let .ready(_, sid, resumeURL, _) = event {
                    self.sessionID = sid
                    if let resumeURL, let url = URL(string: resumeURL) {
                        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                        comps?.queryItems = [
                            URLQueryItem(name: "v", value: "10"),
                            URLQueryItem(name: "encoding", value: "json")
                        ]
                        self.resumeGatewayURL = comps?.url
                    }
                }
                eventContinuation?.yield(event)
            }

        default:
            break
        }
    }

    public static func parseDispatchEvent(name: String?, data: [String: Any]?) -> DiscordGatewayEvent? {
        guard let name, let data else { return nil }
        let decoder = JSONDecoder()

        switch name {
        case "READY":
            guard let userDict = data["user"] as? [String: Any],
                  let userData = try? JSONSerialization.data(withJSONObject: userDict),
                  let user = try? decoder.decode(DiscordUser.self, from: userData),
                  let sessionID = data["session_id"] as? String else {
                return nil
            }
            let resumeURL = data["resume_gateway_url"] as? String
            var privateChannels: [DiscordChannel] = []
            if let channelsArray = data["private_channels"] as? [[String: Any]],
               let channelsData = try? JSONSerialization.data(withJSONObject: channelsArray),
               let decoded = try? decoder.decode([DiscordChannel].self, from: channelsData) {
                privateChannels = decoded
            }
            return .ready(user: user, sessionID: sessionID, resumeURL: resumeURL, privateChannels: privateChannels)

        case "MESSAGE_CREATE":
            guard let jsonData = try? JSONSerialization.data(withJSONObject: data),
                  let message = try? decoder.decode(DiscordMessage.self, from: jsonData) else {
                return nil
            }
            return .messageCreate(message)

        case "MESSAGE_UPDATE":
            guard let channelID = data["channel_id"] as? String,
                  let messageID = data["id"] as? String else {
                return nil
            }
            return .messageUpdate(channelID: channelID, messageID: messageID, content: data["content"] as? String)

        case "MESSAGE_DELETE":
            guard let channelID = data["channel_id"] as? String,
                  let messageID = data["id"] as? String else {
                return nil
            }
            return .messageDelete(channelID: channelID, messageID: messageID)

        case "CHANNEL_CREATE":
            guard let jsonData = try? JSONSerialization.data(withJSONObject: data),
                  let channel = try? decoder.decode(DiscordChannel.self, from: jsonData) else {
                return nil
            }
            return .channelCreate(channel)

        case "CHANNEL_UPDATE":
            guard let jsonData = try? JSONSerialization.data(withJSONObject: data),
                  let channel = try? decoder.decode(DiscordChannel.self, from: jsonData) else {
                return nil
            }
            return .channelUpdate(channel)

        case "CHANNEL_DELETE":
            guard let channelID = data["id"] as? String else {
                return nil
            }
            return .channelDelete(channelID: channelID)

        case "TYPING_START":
            guard let channelID = data["channel_id"] as? String,
                  let userID = data["user_id"] as? String else {
                return nil
            }
            return .typingStart(channelID: channelID, userID: userID)

        default:
            return nil
        }
    }

    // MARK: - Outbound Gateway Frames

    private func startHeartbeat(intervalSeconds: TimeInterval) {
        heartbeatTask?.cancel()
        awaitingHeartbeatAck = false
        let safeInterval = max(intervalSeconds, 1.0)
        heartbeatTask = Task { [weak self] in
            // Per Discord Gateway docs, first heartbeat includes jitter.
            let jitter = Double.random(in: 0.1...0.5) * safeInterval
            try? await Task.sleep(nanoseconds: UInt64(jitter * 1_000_000_000))
            while !Task.isCancelled {
                await self?.performHeartbeatTick()
                try? await Task.sleep(nanoseconds: UInt64(safeInterval * 1_000_000_000))
            }
        }
    }

    private func performHeartbeatTick() async {
        if awaitingHeartbeatAck {
            eventContinuation?.yield(.reconnecting)
            openSocket(url: resumeGatewayURL ?? gatewayURL)
            return
        }
        await sendHeartbeat()
    }

    private func sendHeartbeat() async {
        awaitingHeartbeatAck = true
        let payload: [String: Any] = [
            "op": DiscordGatewayOpcode.heartbeat.rawValue,
            "d": sequenceNumber as Any? ?? NSNull()
        ]
        await sendJSON(payload)
    }

    private func sendIdentify() async {
        let payload: [String: Any] = [
            "op": DiscordGatewayOpcode.identify.rawValue,
            "d": [
                "token": token,
                "capabilities": 30717,
                "properties": [
                    "os": "Mac OS X",
                    "browser": "Chrome",
                    "device": "",
                    "browser_user_agent": DiscordClient.defaultUserAgent,
                    "browser_version": "131.0.0.0",
                    "os_version": "10.15.7",
                    "release_channel": "stable",
                    "client_build_number": 350_000
                ],
                "presence": [
                    "status": "online",
                    "since": 0,
                    "activities": [],
                    "afk": false
                ],
                "compress": false
            ]
        ]
        await sendJSON(payload)
    }

    private func sendResume(sessionID: String, sequence: Int) async {
        let payload: [String: Any] = [
            "op": DiscordGatewayOpcode.resume.rawValue,
            "d": [
                "token": token,
                "session_id": sessionID,
                "seq": sequence
            ]
        ]
        await sendJSON(payload)
    }

    private func sendJSON(_ object: [String: Any]) async {
        guard let webSocketTask,
              let data = try? JSONSerialization.data(withJSONObject: object),
              let string = String(data: data, encoding: .utf8) else {
            return
        }
        try? await webSocketTask.send(.string(string))
    }
}
