import Foundation
import MultumCore

extension SlackProvider: ConversationInformationProviding {
    public func conversationInformation(
        account: Account,
        conversation: Conversation,
        credentials: AccountCredentials
    ) async throws -> ConversationInformation {
        guard let token = credentials.secrets["token"], !token.isEmpty else {
            return ConversationInformation(
                title: conversation.title,
                avatarURL: conversation.avatarURL,
                fields: conversation.isGroup ? [InformationField("Type", "Channel / Group")] : []
            )
        }
        let cookieD = credentials.secrets["cookie_d"]
        let infoJSON = try await apiRequest(
            method: "GET",
            path: "conversations.info?channel=\(conversation.remoteID)",
            token: token,
            cookieD: cookieD
        )
        let channel = infoJSON["channel"] as? [String: Any] ?? [:]
        var fields: [InformationField] = []

        if (channel["is_im"] as? Bool) == true, let userID = channel["user"] as? String, !userID.isEmpty {
            let contact = try await contactInformation(
                account: account,
                contact: ContactInformation(id: userID, name: conversation.title, avatarURL: conversation.avatarURL),
                credentials: credentials
            )
            return ConversationInformation(
                title: contact.name,
                avatarURL: contact.avatarURL ?? conversation.avatarURL,
                fields: contact.fields,
                participants: [contact]
            )
        }

        if let topic = (channel["topic"] as? [String: Any])?["value"] as? String, !topic.isEmpty {
            fields.append(InformationField("Topic", topic))
        }
        if let purpose = (channel["purpose"] as? [String: Any])?["value"] as? String, !purpose.isEmpty {
            fields.append(InformationField("Purpose", purpose))
        }
        if let count = channel["num_members"] as? Int, count > 0 {
            fields.append(InformationField("Members", "\(count)"))
        }
        if let isPrivate = channel["is_private"] as? Bool {
            fields.append(InformationField("Visibility", isPrivate ? "Private" : "Public"))
        }

        return ConversationInformation(
            title: (channel["name"] as? String) ?? conversation.title,
            avatarURL: conversation.avatarURL,
            fields: fields
        )
    }

    public func contactInformation(
        account: Account,
        contact: ContactInformation,
        credentials: AccountCredentials
    ) async throws -> ContactInformation {
        guard let token = credentials.secrets["token"], !token.isEmpty else {
            return contact
        }
        let cookieD = credentials.secrets["cookie_d"]
        let userJSON = try await apiRequest(
            method: "GET",
            path: "users.info?user=\(contact.id)",
            token: token,
            cookieD: cookieD
        )
        let user = userJSON["user"] as? [String: Any] ?? [:]
        let profile = user["profile"] as? [String: Any] ?? [:]
        var fields: [InformationField] = []

        if let handle = user["name"] as? String, !handle.isEmpty {
            fields.append(InformationField("Handle", "@\(handle)"))
        }
        if let title = profile["title"] as? String, !title.isEmpty {
            fields.append(InformationField("Title", title))
        }
        if let email = profile["email"] as? String, !email.isEmpty {
            fields.append(InformationField("Email", email))
        }
        if let tz = user["tz_label"] as? String, !tz.isEmpty {
            fields.append(InformationField("Time Zone", tz))
        }
        if let status = profile["status_text"] as? String, !status.isEmpty {
            fields.append(InformationField("Status", status))
        }

        let name = (profile["real_name"] as? String) ?? (profile["display_name"] as? String) ?? contact.name
        let avatar = (profile["image_192"] as? String) ?? (profile["image_72"] as? String) ?? contact.avatarURL
        return ContactInformation(id: contact.id, name: name, avatarURL: avatar, fields: fields)
    }

    public func contactAvatar(
        account: Account,
        contact: ContactInformation,
        credentials: AccountCredentials
    ) async -> String? {
        contact.avatarURL
    }
}
