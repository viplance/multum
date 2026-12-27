import Foundation
import MultumCore

public extension ProviderID {
    static let bip = ProviderID(rawValue: "bip")
}

/// BiP Messenger provider via isolated `WKWebsiteDataStore` web session (`https://web.bip.com/`).
public struct BiPProvider: MessengerProvider {
    public let descriptor = ProviderDescriptor(
        id: .bip,
        displayName: "BiP",
        shortName: "BiP",
        brandColorHex: "#00B4F0",
        sfSymbolName: "ellipsis.message.fill",
        assetIconName: "BiPIcon",
        authStrategy: .webSession,
        authFields: [],
        capabilities: [.directMessages, .groupChats, .attachments],
        unofficialProtocolNote: "Uses an isolated BiP Web session (QR code sign-in via the BiP mobile app).",
        webLoginURL: URL(string: "https://web.bip.com/"),
        accountLabelPlaceholder: "BiP Account",
        identifierFieldLabel: "Phone Number",
        identifierRequired: false
    )

    public init() {}

    public func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        guard !credentials.cookies.isEmpty || !credentials.secrets.isEmpty else {
            throw ProviderError.authenticationFailed("Sign in to BiP Web using the QR code from the BiP mobile app.")
        }
        return AuthResult(
            isAuthenticated: true,
            accountIdentifier: account.accountIdentifier.isEmpty ? "bip-web" : account.accountIdentifier,
            updatedSecrets: credentials.secrets,
            updatedCookies: credentials.cookies
        )
    }

    public func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        return []
    }

    public func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] {
        return []
    }

    public func sendMessage(
        account: Account,
        conversation: Conversation,
        body: String,
        replyTo: Message?,
        subject: String?,
        credentials: AccountCredentials
    ) async throws -> Message {
        throw NSError(domain: "BiPProvider", code: -1, userInfo: [NSLocalizedDescriptionKey: "BiP message sending requires an active BiP Web bridge session."])
    }

    public func initiateCall(
        account: Account,
        conversation: Conversation,
        mediaKind: CallMediaKind,
        credentials: AccountCredentials
    ) async throws -> CallSession {
        throw NSError(domain: "BiPProvider", code: -1, userInfo: [NSLocalizedDescriptionKey: "BiP calls are not supported yet."])
    }

    public func disconnect(account: Account) async {}
}
