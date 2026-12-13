import Foundation

public struct AuthResult: Sendable, Equatable {
    public let isAuthenticated: Bool
    public let accountIdentifier: String
    public let updatedSecrets: [String: String]
    public let updatedCookies: [String: String]

    public init(
        isAuthenticated: Bool,
        accountIdentifier: String,
        updatedSecrets: [String: String] = [:],
        updatedCookies: [String: String] = [:]
    ) {
        self.isAuthenticated = isAuthenticated
        self.accountIdentifier = accountIdentifier
        self.updatedSecrets = updatedSecrets
        self.updatedCookies = updatedCookies
    }
}

public enum ProviderError: LocalizedError, Sendable {
    case missingCredentials(String)
    case authenticationFailed(String)
    case networkFailure(String)
    case protocolError(String)
    case unsupportedCapability(String)

    public var errorDescription: String? {
        switch self {
        case .missingCredentials(let msg): "Missing credentials: \(msg)"
        case .authenticationFailed(let msg): "Authentication failed: \(msg)"
        case .networkFailure(let msg): "Network error: \(msg)"
        case .protocolError(let msg): "Protocol error: \(msg)"
        case .unsupportedCapability(let msg): "Unsupported capability: \(msg)"
        }
    }
}

/// Service Provider Interface implemented by every messaging/email module.
public protocol MessengerProvider: Sendable {
    var descriptor: ProviderDescriptor { get }

    func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult
    func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation]
    func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message]
    func sendMessage(
        account: Account,
        conversation: Conversation,
        body: String,
        replyTo: Message?,
        subject: String?,
        credentials: AccountCredentials
    ) async throws -> Message
    func initiateCall(
        account: Account,
        conversation: Conversation,
        mediaKind: CallMediaKind,
        credentials: AccountCredentials
    ) async throws -> CallSession
    func markConversationRead(
        account: Account,
        conversation: Conversation,
        messages: [Message],
        credentials: AccountCredentials
    ) async throws
    func disconnect(account: Account) async
}

public extension MessengerProvider {
    func markConversationRead(
        account: Account,
        conversation: Conversation,
        messages: [Message],
        credentials: AccountCredentials
    ) async throws {}
}
