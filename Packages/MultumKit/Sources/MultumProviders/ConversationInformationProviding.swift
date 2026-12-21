import Foundation
import MultumCore

public struct ContactInformation: Identifiable, Hashable, Sendable {
    public let id: String
    public var name: String
    public var avatarURL: String?
    public var fields: [InformationField]
    public var isSelf: Bool

    public init(id: String, name: String, avatarURL: String? = nil, fields: [InformationField] = [], isSelf: Bool = false) {
        self.id = id; self.name = name; self.avatarURL = avatarURL; self.fields = fields; self.isSelf = isSelf
    }
}

public struct InformationField: Identifiable, Hashable, Sendable {
    public var id: String { label + "\n" + value }
    public let label: String
    public let value: String
    public init(_ label: String, _ value: String) { self.label = label; self.value = value }
}

public struct ConversationInformation: Sendable {
    public var title: String
    public var avatarURL: String?
    public var fields: [InformationField]
    public var participants: [ContactInformation]
    public var warning: String?
    public init(title: String, avatarURL: String? = nil, fields: [InformationField] = [],
                participants: [ContactInformation] = [], warning: String? = nil) {
        self.title = title; self.avatarURL = avatarURL; self.fields = fields
        self.participants = participants; self.warning = warning
    }
}

/// Optional provider hooks keep directory/profile APIs out of shared views.
public protocol ConversationInformationProviding: MessengerProvider {
    func conversationInformation(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> ConversationInformation
    func contactInformation(account: Account, contact: ContactInformation, credentials: AccountCredentials) async throws -> ContactInformation
    func contactAvatar(account: Account, contact: ContactInformation, credentials: AccountCredentials) async -> String?
}
