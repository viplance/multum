import Foundation
import MultumCore

private func formatPhoneOrHandle(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if let atIndex = trimmed.firstIndex(of: "@") {
        let local = String(trimmed[..<atIndex])
        if !local.isEmpty && local.allSatisfy(\.isNumber) {
            return "+\(local)"
        }
    }
    return trimmed
}

private func makeBasicConversationInformation(
    account: Account,
    conversation: Conversation,
    typeLabel: String,
    idLabel: String
) -> ConversationInformation {
    var fields: [InformationField] = [
        InformationField("Type", conversation.isGroup ? "Group" : typeLabel),
        InformationField("Account", account.displayName)
    ]
    let cleanRemoteID = conversation.remoteID.trimmingCharacters(in: .whitespacesAndNewlines)
    if !cleanRemoteID.isEmpty {
        let formatted = formatPhoneOrHandle(cleanRemoteID)
        let label = formatted.hasPrefix("+") ? "Phone" : idLabel
        fields.append(InformationField(label, formatted))
    }
    if let sender = conversation.senderAddress?.trimmingCharacters(in: .whitespacesAndNewlines), !sender.isEmpty {
        fields.append(InformationField("Address", formatPhoneOrHandle(sender)))
    }
    if conversation.participantNames.count > 1 {
        fields.append(InformationField("Members", "\(conversation.participantNames.count)"))
    }
    let participants = conversation.participantNames.map { name in
        ContactInformation(id: name, name: name)
    }
    return ConversationInformation(
        title: conversation.title,
        avatarURL: conversation.avatarURL,
        fields: fields,
        participants: participants
    )
}

extension TelegramProvider: ConversationInformationProviding {
    public func conversationInformation(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> ConversationInformation {
        makeBasicConversationInformation(account: account, conversation: conversation, typeLabel: "Direct Chat", idLabel: "Telegram Peer")
    }
    public func contactInformation(account: Account, contact: ContactInformation, credentials: AccountCredentials) async throws -> ContactInformation { contact }
    public func contactAvatar(account: Account, contact: ContactInformation, credentials: AccountCredentials) async -> String? { contact.avatarURL }
}

extension WhatsAppProvider: ConversationInformationProviding {
    public func conversationInformation(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> ConversationInformation {
        makeBasicConversationInformation(account: account, conversation: conversation, typeLabel: "Direct Chat", idLabel: "WhatsApp JID")
    }
    public func contactInformation(account: Account, contact: ContactInformation, credentials: AccountCredentials) async throws -> ContactInformation { contact }
    public func contactAvatar(account: Account, contact: ContactInformation, credentials: AccountCredentials) async -> String? { contact.avatarURL }
}

extension GoogleChatProvider: ConversationInformationProviding {
    public func conversationInformation(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> ConversationInformation {
        makeBasicConversationInformation(account: account, conversation: conversation, typeLabel: "Direct Message", idLabel: "Space ID")
    }
    public func contactInformation(account: Account, contact: ContactInformation, credentials: AccountCredentials) async throws -> ContactInformation { contact }
    public func contactAvatar(account: Account, contact: ContactInformation, credentials: AccountCredentials) async -> String? { contact.avatarURL }
}

extension LinkedInProvider: ConversationInformationProviding {
    public func conversationInformation(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> ConversationInformation {
        makeBasicConversationInformation(account: account, conversation: conversation, typeLabel: "Direct Message", idLabel: "Thread ID")
    }
    public func contactInformation(account: Account, contact: ContactInformation, credentials: AccountCredentials) async throws -> ContactInformation { contact }
    public func contactAvatar(account: Account, contact: ContactInformation, credentials: AccountCredentials) async -> String? { contact.avatarURL }
}

extension BiPProvider: ConversationInformationProviding {
    public func conversationInformation(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> ConversationInformation {
        makeBasicConversationInformation(account: account, conversation: conversation, typeLabel: "Direct Chat", idLabel: "BiP JID")
    }
    public func contactInformation(account: Account, contact: ContactInformation, credentials: AccountCredentials) async throws -> ContactInformation { contact }
    public func contactAvatar(account: Account, contact: ContactInformation, credentials: AccountCredentials) async -> String? { contact.avatarURL }
}

extension iMessageProvider: ConversationInformationProviding {
    public func conversationInformation(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> ConversationInformation {
        makeBasicConversationInformation(account: account, conversation: conversation, typeLabel: "iMessage / SMS", idLabel: "Handle")
    }
    public func contactInformation(account: Account, contact: ContactInformation, credentials: AccountCredentials) async throws -> ContactInformation { contact }
    public func contactAvatar(account: Account, contact: ContactInformation, credentials: AccountCredentials) async -> String? { contact.avatarURL }
}

extension FacebookProvider: ConversationInformationProviding {
    public func conversationInformation(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> ConversationInformation {
        makeBasicConversationInformation(account: account, conversation: conversation, typeLabel: "Messenger Chat", idLabel: "Thread ID")
    }
    public func contactInformation(account: Account, contact: ContactInformation, credentials: AccountCredentials) async throws -> ContactInformation { contact }
    public func contactAvatar(account: Account, contact: ContactInformation, credentials: AccountCredentials) async -> String? { contact.avatarURL }
}

extension ZoomProvider: ConversationInformationProviding {
    public func conversationInformation(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> ConversationInformation {
        makeBasicConversationInformation(account: account, conversation: conversation, typeLabel: "Zoom Chat", idLabel: "Channel ID")
    }
    public func contactInformation(account: Account, contact: ContactInformation, credentials: AccountCredentials) async throws -> ContactInformation { contact }
    public func contactAvatar(account: Account, contact: ContactInformation, credentials: AccountCredentials) async -> String? { contact.avatarURL }
}
