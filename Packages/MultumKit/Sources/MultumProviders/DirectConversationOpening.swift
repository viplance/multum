import Foundation
import MultumCore

/// A provider resolves a participant to a sendable personal conversation without
/// sending a message. Some networks create the remote thread on the first send.
public protocol DirectConversationOpening: MessengerProvider {
    func openDirectConversation(account: Account, participant: Message, credentials: AccountCredentials) async throws -> Conversation
}

/// A provider may allocate the remote thread only when the first message is sent.
public protocol DirectConversationCanonicalizing: MessengerProvider {
    func canonicalDirectConversationRemoteID(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> String?
}

func directConversation(account: Account, participant: Message, remoteID: String) throws -> Conversation {
    guard participant.accountID == account.id, participant.providerID == account.providerID,
          !participant.isOutgoing, !participant.senderID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          !remoteID.isEmpty else {
        throw ProviderError.protocolError("Invalid personal chat participant.")
    }
    let name = participant.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
    return Conversation(accountID: account.id, providerID: account.providerID, remoteID: remoteID,
                        title: name.isEmpty ? participant.senderID : name,
                        subtitle: "", participantNames: [name.isEmpty ? participant.senderID : name],
                        lastMessageAt: Date(), lastMessagePreview: "")
}

extension TelegramProvider: DirectConversationOpening {
    public func openDirectConversation(account: Account, participant: Message, credentials: AccountCredentials) async throws -> Conversation {
        let id = participant.senderID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard account.isDemo || (id.hasPrefix("tg-peer:") && Int64(id.dropFirst(8)).map { $0 > 0 } == true)
            || (Int64(id).map { $0 > 0 } == true && credentials.secrets["botToken"] != nil) else {
            throw ProviderError.protocolError("This Telegram sender is not a personal account.")
        }
        return try directConversation(account: account, participant: participant, remoteID: id)
    }
}

extension WhatsAppProvider: DirectConversationOpening {
    public func openDirectConversation(account: Account, participant: Message, credentials: AccountCredentials) async throws -> Conversation {
        let id = participant.senderID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard account.isDemo || id.hasSuffix("@s.whatsapp.net") || id.hasSuffix("@lid") else {
            throw ProviderError.protocolError("This WhatsApp sender is not a personal account.")
        }
        return try directConversation(account: account, participant: participant, remoteID: id)
    }
}

extension ZoomProvider: DirectConversationOpening {
    public func openDirectConversation(account: Account, participant: Message, credentials: AccountCredentials) async throws -> Conversation {
        try directConversation(account: account, participant: participant, remoteID: participant.senderID)
    }
}

extension TeamsProvider: DirectConversationOpening {}
extension GoogleChatProvider: DirectConversationOpening {}
extension FacebookProvider: DirectConversationOpening {}
extension LinkedInProvider: DirectConversationOpening, DirectConversationCanonicalizing {}
