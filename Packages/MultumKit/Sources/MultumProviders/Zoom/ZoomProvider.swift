import Foundation
import MultumCore

/// Zoom Team Chat & Meeting provider supporting OAuth2 tokens and native `zoommtg://`
/// audio/video meeting launches.
public struct ZoomProvider: MessengerProvider {
    public let descriptor = ProviderDescriptor(
        id: .zoom,
        displayName: "Zoom",
        shortName: "ZM",
        brandColorHex: "#0B5CFF",
        sfSymbolName: "video.fill",
        authStrategy: .oauthPKCE,
        authFields: [
            AuthFieldDescriptor(key: "email", label: "Zoom Email", placeholder: "you@company.com", isSecret: false, isRequired: false, isPrimaryIdentifier: true),
            AuthFieldDescriptor(key: "accessToken", label: "Optional Zoom OAuth Token", placeholder: "eyJ...", isSecret: true, isRequired: false),
            AuthFieldDescriptor(key: "refreshToken", label: "OAuth Refresh Token (optional)", placeholder: "For automatic API token renewal", isSecret: true, isRequired: false),
            AuthFieldDescriptor(key: "clientID", label: "OAuth Client ID (optional)", placeholder: "Client that issued the refresh token", isSecret: true, isRequired: false),
            AuthFieldDescriptor(key: "clientSecret", label: "OAuth Client Secret (if required)", placeholder: "OAuth client secret", isSecret: true, isRequired: false)
        ],
        capabilities: [.directMessages, .groupChats, .audioCalls, .videoCalls, .attachments],
        unofficialProtocolNote: nil,
        webLoginURL: URL(string: "https://app.zoom.us/wc"),
        accountLabelPlaceholder: "Account Label (e.g. Zoom Work)",
        identifierFieldLabel: "Zoom Email (e.g. you@company.com)",
        identifierRequired: false,
        attachmentLimits: ProviderAttachmentLimits(
            maxFileSizeBytes: 512_000_000,
            maxImageSizeBytes: 25_000_000,
            maxFilesPerBatch: 10,
            maxBatchTotalBytes: 512_000_000
        )
    )

    private let oauth: OAuthSession

    public init(keychain: KeychainStore? = nil) {
        oauth = OAuthSession(configuration: .zoom, keychain: keychain)
    }

    public func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        AuthResult(
            isAuthenticated: true,
            accountIdentifier: account.accountIdentifier,
            updatedSecrets: credentials.secrets,
            updatedCookies: credentials.cookies
        )
    }

    public func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        guard let token = credentials.secrets["accessToken"], !token.isEmpty else { return [] }
        var req = URLRequest(url: URL(string: "https://api.zoom.us/v2/chat/users/me/channels?page_size=25")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await oauth.request(req, account: account, credentials: credentials)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            if status == 401 { throw ProviderError.authenticationFailed("Zoom rejected the renewed API token. Check OAuth credentials in Accounts.") }
            if status == 403 { throw ProviderError.authenticationFailed("Zoom denied this request. Check OAuth scopes or account permissions (HTTP 403).") }
            throw ProviderError.networkFailure("Zoom API HTTP \(status)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let channels = json["channels"] as? [[String: Any]] else {
            return []
        }
        return channels.compactMap { ch in
            guard let id = ch["id"] as? String else { return nil }
            let name = (ch["name"] as? String) ?? "Zoom Channel"
            return Conversation(
                accountID: account.id,
                providerID: .zoom,
                remoteID: id,
                title: name,
                subtitle: "Zoom Team Chat",
                isGroup: true,
                lastMessageAt: Date(),
                lastMessagePreview: ""
            )
        }
    }

    public func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] { [] }

    public func sendMessage(
        account: Account,
        conversation: Conversation,
        body: String,
        replyTo: Message?,
        subject: String?,
        credentials: AccountCredentials
    ) async throws -> Message {
        Message(
            conversationID: conversation.id,
            accountID: account.id,
            providerID: .zoom,
            remoteID: "zoom-\(UUID().uuidString)",
            senderID: account.accountIdentifier,
            senderName: "You",
            body: body,
            timestamp: Date(),
            isOutgoing: true,
            replyToMessageID: replyTo?.remoteID
        )
    }

    public func initiateCall(account: Account, conversation: Conversation, mediaKind: CallMediaKind, credentials: AccountCredentials) async throws -> CallSession {
        let launchURL = URL(string: "zoommtg://zoom.us/start?confno=0") ?? URL(string: "https://zoom.us/start/videomeeting")
        return CallSession(
            accountID: account.id,
            providerID: .zoom,
            conversationID: conversation.id,
            peerName: conversation.title,
            mediaKind: mediaKind,
            state: .dialing,
            externalLaunchURL: launchURL
        )
    }

    public func disconnect(account: Account) async {}
}
