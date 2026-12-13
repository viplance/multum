import Foundation
import Network
import MultumCore

/// Lightweight local SMTP client over TLS (`NWConnection`) for direct email sending.
public actor SMTPClient {
    private let host: String
    private let port: UInt16
    private var connection: NWConnection?

    public init(host: String, port: UInt16 = 465) {
        self.host = host
        self.port = port
    }

    public func sendEmail(
        username: String,
        password: String,
        from: String,
        to: String,
        subject: String,
        body: String,
        messageID: String,
        inReplyTo: String?,
        references: [String],
        attachments: [(filename: String, mimeType: String, data: Data)] = []
    ) async throws {
        try await connect()
        defer { disconnect() }

        _ = try await readResponse(expectedPrefix: "220")
        _ = try await sendAndRead("EHLO multum.local", expectedPrefix: "250")
        _ = try await sendAndRead("AUTH LOGIN", expectedPrefix: "334")
        _ = try await sendAndRead(Data(username.utf8).base64EncodedString(), expectedPrefix: "334")
        _ = try await sendAndRead(Data(password.utf8).base64EncodedString(), expectedPrefix: "235")
        _ = try await sendAndRead("MAIL FROM:<\(from)>", expectedPrefix: "250")
        _ = try await sendAndRead("RCPT TO:<\(to)>", expectedPrefix: "250")
        _ = try await sendAndRead("DATA", expectedPrefix: "354")

        var headers = [
            "From: <\(from)>",
            "To: <\(to)>",
            "Subject: \(subject)",
            "Message-ID: \(messageID)",
            "MIME-Version: 1.0"
        ]
        if let inReplyTo {
            headers.append("In-Reply-To: \(inReplyTo)")
        }
        if !references.isEmpty {
            headers.append("References: \(references.joined(separator: " "))")
        }

        let safeBody = body.replacingOccurrences(of: "\r\n.", with: "\r\n..")
        let payload: String
        if attachments.isEmpty {
            headers.append("Content-Type: text/plain; charset=UTF-8")
            payload = headers.joined(separator: "\r\n") + "\r\n\r\n" + safeBody + "\r\n.\r\n"
        } else {
            let boundary = "Multum-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
            headers.append("Content-Type: multipart/mixed; boundary=\"\(boundary)\"")
            var parts: [String] = []
            parts.append("""
            --\(boundary)\r
            Content-Type: text/plain; charset=UTF-8\r
            Content-Transfer-Encoding: 8bit\r
            \r
            \(safeBody)
            """)
            for att in attachments {
                let sanitizedName = att.filename.replacingOccurrences(of: "\"", with: "_")
                let b64 = att.data.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn])
                parts.append("""
                --\(boundary)\r
                Content-Type: \(att.mimeType); name="\(sanitizedName)"\r
                Content-Disposition: attachment; filename="\(sanitizedName)"\r
                Content-Transfer-Encoding: base64\r
                \r
                \(b64)
                """)
            }
            parts.append("--\(boundary)--")
            payload = headers.joined(separator: "\r\n") + "\r\n\r\n" + parts.joined(separator: "\r\n") + "\r\n.\r\n"
        }
        _ = try await sendAndRead(payload, expectedPrefix: "250")
        _ = try? await sendAndRead("QUIT", expectedPrefix: "221")
    }

    private func connect() async throws {
        let nwPort = NWEndpoint.Port(rawValue: port) ?? 465
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tls)
        self.connection = conn
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let flag = SMTPLockedFlag()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if flag.trySet() { cont.resume() }
                case .failed(let err):
                    if flag.trySet() { cont.resume(throwing: ProviderError.networkFailure(err.localizedDescription)) }
                default:
                    break
                }
            }
            conn.start(queue: DispatchQueue(label: "multum.smtp.\(host)"))
        }
    }

    private func disconnect() {
        connection?.cancel()
        connection = nil
    }

    private func sendAndRead(_ line: String, expectedPrefix: String) async throws -> String {
        guard let conn = connection else { throw ProviderError.networkFailure("SMTP not connected") }
        let payload = line.hasSuffix("\r\n") ? line : line + "\r\n"
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: Data(payload.utf8), completion: .contentProcessed { err in
                if let err { cont.resume(throwing: ProviderError.networkFailure(err.localizedDescription)) }
                else { cont.resume() }
            })
        }
        return try await readResponse(expectedPrefix: expectedPrefix)
    }

    private func readResponse(expectedPrefix: String) async throws -> String {
        guard let conn = connection else { throw ProviderError.networkFailure("SMTP closed") }
        let text: String = try await withCheckedThrowingContinuation { cont in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, err in
                if let err { cont.resume(throwing: ProviderError.networkFailure(err.localizedDescription)) }
                else { cont.resume(returning: String(decoding: data ?? Data(), as: UTF8.self)) }
            }
        }
        guard text.hasPrefix(expectedPrefix) else {
            throw ProviderError.protocolError("SMTP expected \(expectedPrefix), got: \(text)")
        }
        return text
    }
}

private final class SMTPLockedFlag: @unchecked Sendable {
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
