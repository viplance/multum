import Foundation

public struct Conversation: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let accountID: UUID
    public let providerID: ProviderID
    public let remoteID: String
    public var title: String
    public var subtitle: String?
    public var senderAddress: String?
    public var isGroup: Bool
    public var participantNames: [String]
    public var unreadCount: Int
    public var lastMessageAt: Date
    public var lastMessagePreview: String
    public var isPinned: Bool
    public var isArchived: Bool

    public init(
        id: UUID = UUID(),
        accountID: UUID,
        providerID: ProviderID,
        remoteID: String,
        title: String,
        subtitle: String? = nil,
        senderAddress: String? = nil,
        isGroup: Bool = false,
        participantNames: [String] = [],
        unreadCount: Int = 0,
        lastMessageAt: Date = Date(),
        lastMessagePreview: String = "",
        isPinned: Bool = false,
        isArchived: Bool = false
    ) {
        self.id = id
        self.accountID = accountID
        self.providerID = providerID
        self.remoteID = remoteID
        self.title = title
        self.subtitle = subtitle
        self.senderAddress = senderAddress
        self.isGroup = isGroup
        self.participantNames = participantNames
        self.unreadCount = unreadCount
        self.lastMessageAt = lastMessageAt
        self.lastMessagePreview = lastMessagePreview
        self.isPinned = isPinned
        self.isArchived = isArchived
    }
}
