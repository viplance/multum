import Foundation
import MultumCore

extension EmailProvider: ConversationInformationProviding {
    public func conversationInformation(
        account: Account,
        conversation: Conversation,
        credentials: AccountCredentials
    ) async throws -> ConversationInformation {
        var fields: [InformationField] = []
        let address = (conversation.senderAddress ?? conversation.remoteID.replacingOccurrences(of: "sender:", with: "")).trimmingCharacters(in: .whitespacesAndNewlines)
        if !address.isEmpty {
            fields.append(InformationField("Email", address))
            if let domain = address.split(separator: "@").last, !domain.isEmpty {
                fields.append(InformationField("Domain", String(domain)))
            }
        }
        if let subtitle = conversation.subtitle, !subtitle.isEmpty {
            fields.append(InformationField("Threads", subtitle))
        }
        fields.append(InformationField("Mailbox", account.accountIdentifier))
        return ConversationInformation(
            title: conversation.title,
            avatarURL: conversation.avatarURL,
            fields: fields
        )
    }

    public func contactInformation(
        account: Account,
        contact: ContactInformation,
        credentials: AccountCredentials
    ) async throws -> ContactInformation {
        contact
    }

    public func contactAvatar(
        account: Account,
        contact: ContactInformation,
        credentials: AccountCredentials
    ) async -> String? {
        contact.avatarURL
    }
}
