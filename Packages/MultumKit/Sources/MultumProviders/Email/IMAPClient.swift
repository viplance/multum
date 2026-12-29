import Foundation
import Network
import MultumCore

/// Lightweight local IMAP4rev1 client over TLS (`NWConnection`) requiring zero external servers.
public actor IMAPClient {
    private let host: String
    private let port: UInt16
    private var connection: NWConnection?
    private var tagCounter = 0

    public init(host: String, port: UInt16 = 993) {
        self.host = host
        self.port = port
    }

    public func verifyCredentials(username: String, password: String) async throws {
        try await connect()
        defer { disconnect() }
        _ = try await readGreeting()
        try await sendCommand("LOGIN \"\(escape(username))\" \"\(escape(password))\"")
        try await sendCommand("LOGOUT")
    }

    public func fetchRecentInbox(username: String, password: String, limit: Int = 25) async throws -> [ParsedEmailEnvelope] {
        try await connect()
        defer { disconnect() }
        _ = try await readGreeting()
        try await sendCommand("LOGIN \"\(escape(username))\" \"\(escape(password))\"")
        _ = try await sendCommand("SELECT INBOX")
        let searchLines = try await sendCommand("UID SEARCH ALL")

        let uids = searchLines
            .first(where: { $0.uppercased().hasPrefix("* SEARCH") })?
            .split(separator: " ")
            .dropFirst(2)
            .map(String.init) ?? []

        let recentUIDs = Array(uids.suffix(limit))
        guard !recentUIDs.isEmpty else {
            _ = try? await sendCommand("LOGOUT")
            return []
        }

        let uidRange = "\(recentUIDs.first!):\(recentUIDs.last!)"
        let fetchResponse = try await sendCommandRaw(
            "UID FETCH \(uidRange) (UID FLAGS BODY.PEEK[HEADER.FIELDS (FROM SUBJECT DATE MESSAGE-ID IN-REPLY-TO REFERENCES)] BODY.PEEK[TEXT])"
        )
        _ = try? await sendCommand("LOGOUT")

        return parseFetchPayload(fetchResponse)
    }

    public func markMessagesSeen(username: String, password: String, uids: [String]) async throws {
        let validUIDs = uids.filter { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
        guard !validUIDs.isEmpty else { return }
        try await connect()
        defer { disconnect() }
        _ = try await readGreeting()
        try await sendCommand("LOGIN \"\(escape(username))\" \"\(escape(password))\"")
        _ = try await sendCommand("SELECT INBOX")
        let uidSet = validUIDs.joined(separator: ",")
        _ = try await sendCommand("UID STORE \(uidSet) +FLAGS.SILENT (\\Seen)")
        _ = try? await sendCommand("LOGOUT")
    }

    public func deleteMessages(username: String, password: String, uids: [String]) async throws {
        let validUIDs = uids.filter { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
        guard !validUIDs.isEmpty else { return }
        try await connect()
        defer { disconnect() }
        _ = try await readGreeting()
        try await sendCommand("LOGIN \"\(escape(username))\" \"\(escape(password))\"")
        _ = try await sendCommand("SELECT INBOX")
        let uidSet = validUIDs.joined(separator: ",")
        _ = try await sendCommand("UID STORE \(uidSet) +FLAGS.SILENT (\\Deleted)")
        _ = try await sendCommand("EXPUNGE")
        _ = try? await sendCommand("LOGOUT")
    }

    private func connect() async throws {
        let nwPort = NWEndpoint.Port(rawValue: port) ?? 993
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tls)
        self.connection = conn

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let resumed = LockedFlag()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.trySet() { cont.resume() }
                case .failed(let err):
                    if resumed.trySet() { cont.resume(throwing: ProviderError.networkFailure(err.localizedDescription)) }
                case .cancelled:
                    if resumed.trySet() { cont.resume(throwing: ProviderError.networkFailure("IMAP connection cancelled")) }
                default:
                    break
                }
            }
            conn.start(queue: DispatchQueue(label: "multum.imap.\(host)"))
        }
    }

    private func disconnect() {
        connection?.cancel()
        connection = nil
    }

    private func readGreeting() async throws -> String {
        let chunk = try await receiveChunk()
        guard chunk.contains("OK") else {
            throw ProviderError.protocolError("Unexpected IMAP greeting: \(chunk)")
        }
        return chunk
    }

    @discardableResult
    private func sendCommand(_ command: String) async throws -> [String] {
        let raw = try await sendCommandRaw(command)
        return raw.components(separatedBy: "\r\n")
    }

    private func sendCommandRaw(_ command: String) async throws -> String {
        guard let conn = connection else {
            throw ProviderError.networkFailure("IMAP not connected")
        }
        tagCounter += 1
        let tag = "M\(tagCounter)"
        let line = "\(tag) \(command)\r\n"

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: Data(line.utf8), completion: .contentProcessed { err in
                if let err {
                    cont.resume(throwing: ProviderError.networkFailure(err.localizedDescription))
                } else {
                    cont.resume()
                }
            })
        }

        var buffer = ""
        while true {
            let chunk = try await receiveChunk()
            buffer += chunk
            if buffer.contains("\(tag) OK") {
                return buffer
            }
            if buffer.contains("\(tag) NO") || buffer.contains("\(tag) BAD") {
                throw ProviderError.authenticationFailed("IMAP command \(command.prefix(16)) failed")
            }
        }
    }

    private func receiveChunk() async throws -> String {
        guard let conn = connection else {
            throw ProviderError.networkFailure("IMAP connection closed")
        }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if let error {
                    cont.resume(throwing: ProviderError.networkFailure(error.localizedDescription))
                    return
                }
                if let data, !data.isEmpty {
                    cont.resume(returning: String(decoding: data, as: UTF8.self))
                } else if isComplete {
                    cont.resume(throwing: ProviderError.networkFailure("IMAP EOF"))
                } else {
                    cont.resume(returning: "")
                }
            }
        }
    }

    private func parseFetchPayload(_ payload: String) -> [ParsedEmailEnvelope] {
        // Split records by "* <seq> FETCH"
        let blocks = payload.components(separatedBy: "\r\n* ")
        var envelopes: [ParsedEmailEnvelope] = []
        for block in blocks where block.contains("FETCH") {
            let uid = extractUID(from: block) ?? UUID().uuidString
            let parts = block.components(separatedBy: "\r\n\r\n")
            let headers = parts.first ?? ""
            let body = parts.dropFirst().joined(separator: "\r\n\r\n")
            var envelope = RFC5322Parser.parse(uid: uid, rawHeaders: headers, rawBody: body)
            if let flags = extractFlags(from: headers) {
                envelope.isUnread = !flags.contains(where: { $0.caseInsensitiveCompare("\\Seen") == .orderedSame })
            }
            envelopes.append(envelope)
        }
        return envelopes
    }

    private func extractUID(from block: String) -> String? {
        guard let range = block.range(of: "UID ") else { return nil }
        let suffix = block[range.upperBound...]
        let digits = suffix.prefix(while: \.isNumber)
        return digits.isEmpty ? nil : String(digits)
    }

    private func extractFlags(from headerSection: String) -> [String]? {
        guard let start = headerSection.range(of: "FLAGS (") else { return nil }
        let suffix = headerSection[start.upperBound...]
        guard let end = suffix.firstIndex(of: ")") else { return nil }
        return suffix[..<end].split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var set = false
    func trySet() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if set { return false }
        set = true
        return true
    }
}
