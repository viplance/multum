import Foundation
import MultumCore

public extension ProviderID {
    static let bipNative = ProviderID(rawValue: "bip-native")
}

/// Alternative companion protocol transport; QR authorizes it, then all I/O is native XMPP.
/// Like BiP Web, history and sends require the paired mobile client to be reachable.
public struct BiPNativeProvider: WebSignInSessionCapturing, OlderMessagesLoading, DirectConversationOpening, AuthoritativeConversationPreviewProviding {
    public let descriptor = ProviderDescriptor(
        id: .bipNative, displayName: "BiP Native (QR)", shortName: "BiP",
        brandColorHex: "#00B4F0", sfSymbolName: "ellipsis.message.fill", assetIconName: "BiPIcon",
        authStrategy: .webSession,
        authFields: [AuthFieldDescriptor(key: "phone", label: "Phone Number", isRequired: false, isPrimaryIdentifier: true)],
        capabilities: [.directMessages, .groupChats],
        unofficialProtocolNote: "Experimental native XMPP companion transport. QR sign-in only uses the browser. The paired phone must remain online. SMS registration is not available without an authorized BiP registration integration.",
        webLoginURL: URL(string: "https://web.bip.com/"), accountLabelPlaceholder: "BiP Native Account",
        identifierFieldLabel: "Phone Number", identifierRequired: false)

    public var signInBootstrapJavaScript: String { BiPNativeSignIn.bootstrap }
    public var signInProbeJavaScript: String { BiPNativeSignIn.probe }
    public var signInSnapshotJavaScript: String { BiPNativeSignIn.snapshot }
    public var signInSnapshotKey: String { BiPNativeSignIn.snapshotKey }

    public init() {}

    public func openDirectConversation(account: Account, participant: Message, credentials: AccountCredentials) async throws -> Conversation {
        let sender = BiPWire.bareJID(participant.senderID)
        let jid = sender.contains("@") ? sender : "\(sender)@tims.turkcell.com.tr"
        guard jid.hasSuffix("@tims.turkcell.com.tr"), !sender.isEmpty else {
            throw ProviderError.protocolError("This BiP sender is not a personal account.")
        }
        return try directConversation(account: account, participant: participant, remoteID: jid)
    }

    public func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        let session = await BiPNativeSessions.shared.session(accountID: account.id)
        let captured = try await session.connect(credentials: credentials)
        return AuthResult(isAuthenticated: true, accountIdentifier: captured.username,
            updatedSecrets: credentials.secrets, updatedCookies: credentials.cookies)
    }

    public func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        let session = await BiPNativeSessions.shared.session(accountID: account.id)
        let captured = try await session.connect(credentials: credentials)
        var result: [String: Conversation] = [:]
        var cursor: String?
        var cursors = Set<String>()
        for _ in 0..<100 {
            try Task.checkCancellation()
            let data = try await session.json(event: "getchatlist", body: cursor.map { ["timestamp": $0] } ?? [:])
            let page = try BiPNativeModels.chatPage(data, account: account, ownJID: captured.jid)
            for conversation in page.conversations where result[conversation.remoteID] == nil { result[conversation.remoteID] = conversation }
            if !page.hasMore { return result.values.sorted { $0.lastMessageAt > $1.lastMessageAt } }
            guard let next = page.cursor, cursors.insert(next).inserted else {
                throw ProviderError.protocolError("BiP repeated or omitted its chat-list cursor.")
            }
            cursor = next
        }
        throw ProviderError.protocolError("BiP chat pagination exceeded its limit; no partial inbox was applied.")
    }

    public func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] {
        try await history(account: account, conversation: conversation, before: nil, credentials: credentials)
    }

    public func loadOlderMessages(account: Account, conversation: Conversation, before oldestMessage: Message?, credentials: AccountCredentials) async throws -> [Message] {
        try await history(account: account, conversation: conversation, before: oldestMessage, credentials: credentials)
    }

    private func history(account: Account, conversation: Conversation, before oldestMessage: Message?, credentials: AccountCredentials) async throws -> [Message] {
        try validate(account: account, conversation: conversation)
        let session = await BiPNativeSessions.shared.session(accountID: account.id)
        let captured = try await session.connect(credentials: credentials)
        var body = ["jid": conversation.remoteID, "direction": "before"]
        if let oldestMessage {
            guard oldestMessage.accountID == account.id, oldestMessage.conversationID == conversation.id else {
                throw ProviderError.protocolError("BiP pagination anchor belongs to another account or chat.")
            }
            body["messageid"] = oldestMessage.remoteID
            body["sentTime"] = String(Int64(oldestMessage.timestamp.timeIntervalSince1970 * 1_000))
        }
        let data = try await session.json(event: "getchathistory", body: body)
        return try BiPNativeModels.history(data, account: account, conversation: conversation, ownJID: captured.jid)
    }

    public func sendMessage(account: Account, conversation: Conversation, body: String, replyTo: Message?, subject: String?, credentials: AccountCredentials) async throws -> Message {
        try validate(account: account, conversation: conversation)
        let session = await BiPNativeSessions.shared.session(accountID: account.id)
        let captured = try await session.connect(credentials: credentials)
        let id = UUID().uuidString
        let date = Date()
        let message = try BiPNativeModels.outgoing(id: id, ownJID: captured.jid, conversation: conversation,
            text: body, replyTo: replyTo, date: date)
        // A successful socket write is not a successful send: wait for the phone's receipt.
        _ = try await session.relay(event: "sendmessage", payload: Data(message.xml.utf8), type: "xmpp", receipt: true)
        return Message(conversationID: conversation.id, accountID: account.id, providerID: account.providerID,
            remoteID: id, senderID: captured.jid, senderName: "You", body: body, timestamp: date,
            isOutgoing: true, deliveryStatus: .sent, replyToMessageID: replyTo?.remoteID,
            replyToSenderName: replyTo?.senderName, replyToPreview: replyTo?.body)
    }

    public func markConversationRead(account: Account, conversation: Conversation, messages: [Message], credentials: AccountCredentials) async throws {
        try validate(account: account, conversation: conversation)
        let session = await BiPNativeSessions.shared.session(accountID: account.id)
        _ = try await session.connect(credentials: credentials)
        let data = try JSONSerialization.data(withJSONObject: ["jid": conversation.remoteID])
        _ = try await session.relay(event: "markasread", payload: data, receipt: true)
    }

    public func sendAttachment(account: Account, conversation: Conversation, fileURL: URL, caption: String, replyTo: Message?, subject: String?, credentials: AccountCredentials) async throws -> Message {
        throw ProviderError.unsupportedCapability("Attachments have not been implemented by the BiP native bridge.")
    }

    public func deleteMessages(account: Account, conversation: Conversation, messages: [Message], credentials: AccountCredentials) async throws {
        throw ProviderError.unsupportedCapability("Deleting messages has not been implemented by the BiP native bridge.")
    }

    public func initiateCall(account: Account, conversation: Conversation, mediaKind: CallMediaKind, credentials: AccountCredentials) async throws -> CallSession {
        throw ProviderError.unsupportedCapability("Calls have not been implemented by the BiP native bridge.")
    }

    public func disconnect(account: Account) async { await BiPNativeSessions.shared.disconnect(accountID: account.id) }

    private func validate(account: Account, conversation: Conversation) throws {
        guard account.providerID == .bipNative, conversation.accountID == account.id, conversation.providerID == account.providerID else {
            throw ProviderError.protocolError("BiP operation belongs to a different account.")
        }
    }
}
