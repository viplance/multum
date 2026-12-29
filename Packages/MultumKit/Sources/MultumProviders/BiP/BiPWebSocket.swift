import Foundation
import MultumCore

/// One bounded, cancellable native WebSocket per account. No browser execution.
actor BiPWebSocket {
    private struct Waiter {
        let matches: @Sendable (BiPXML) -> Bool
        let continuation: CheckedContinuation<BiPXML, Error>
        let timer: Task<Void, Never>
    }
    private let session: URLSession
    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var waiters: [UUID: Waiter] = [:]
    private var inbox: [BiPXML] = []
    private var terminalError: (any Error)?
    private var generation = UUID()

    var isConnected: Bool { socket != nil && terminalError == nil }

    init(session: URLSession) { self.session = session }

    func connect(url: URL, cookieHeader: String) {
        close()
        let generation = UUID()
        self.generation = generation
        terminalError = nil
        var request = URLRequest(url: url)
        request.timeoutInterval = 25
        request.setValue("https://web.bip.com", forHTTPHeaderField: "Origin")
        request.setValue("xmpp", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        if !cookieHeader.isEmpty { request.setValue(cookieHeader, forHTTPHeaderField: "Cookie") }
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 8 * 1_024 * 1_024
        socket = task
        task.resume()
        reader = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let message = try await task.receive()
                    let string: String
                    switch message {
                    case .string(let value): string = value
                    case .data(let data):
                        guard let value = String(data: data, encoding: .utf8) else {
                            throw ProviderError.protocolError("BiP sent a non-UTF8 XMPP frame.")
                        }
                        string = value
                    @unknown default: throw ProviderError.protocolError("Unknown BiP WebSocket frame.")
                    }
                    let stanza = try BiPXML.parse(string)
                    await self?.received(stanza, generation: generation)
                }
            } catch { await self?.readerFailed(error, generation: generation) }
        }
    }

    func send(_ stanza: BiPXML) async throws {
        try Task.checkCancellation()
        if let terminalError { throw terminalError }
        guard let socket else { throw ProviderError.networkFailure("BiP is disconnected.") }
        do { try await socket.send(.string(stanza.xml)) }
        catch is CancellationError { throw CancellationError() }
        catch { throw ProviderError.networkFailure("BiP could not write to its protocol connection.") }
    }

    func receive(timeout: Duration = .seconds(25), matching: @escaping @Sendable (BiPXML) -> Bool) async throws -> BiPXML {
        try Task.checkCancellation()
        if let index = inbox.firstIndex(where: matching) { return inbox.remove(at: index) }
        if let terminalError { throw terminalError }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timer = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    await self?.removeWaiter(id, error: ProviderError.networkFailure("BiP protocol response timed out. The paired phone must be online."))
                }
                waiters[id] = Waiter(matches: matching, continuation: continuation, timer: timer)
            }
        } onCancel: { Task { await self.removeWaiter(id, error: CancellationError()) } }
    }

    func close() {
        generation = UUID()
        reader?.cancel()
        reader = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        failed(CancellationError())
        inbox.removeAll()
    }

    private func received(_ stanza: BiPXML, generation: UUID) {
        guard self.generation == generation else { return }
        if stanza.name == "close" || stanza.name == "error" {
            failed(ProviderError.networkFailure("BiP closed the protocol connection."))
            return
        }
        if let id = waiters.first(where: { $0.value.matches(stanza) })?.key,
           let waiter = waiters.removeValue(forKey: id) {
            waiter.timer.cancel()
            waiter.continuation.resume(returning: stanza)
        } else {
            if inbox.count >= 256 { inbox.removeFirst() }
            inbox.append(stanza)
        }
    }

    private func removeWaiter(_ id: UUID, error: any Error) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.timer.cancel()
        waiter.continuation.resume(throwing: error)
    }

    private func failed(_ error: any Error) {
        terminalError = error
        for id in Array(waiters.keys) { removeWaiter(id, error: error) }
    }

    private func readerFailed(_ error: any Error, generation: UUID) {
        guard self.generation == generation else { return }
        // Foundation network errors can embed the authenticated socket URL. Do not propagate it
        // to UI banners or logs; the URL and its query stay in this account's credential session.
        if error is CancellationError { failed(CancellationError()) }
        else { failed(ProviderError.networkFailure("BiP protocol connection was interrupted.")) }
    }
}
