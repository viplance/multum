import Foundation

public struct MessageAttachment: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let filename: String
    public let mimeType: String
    public let byteSize: Int64
    public let localPath: String?

    public init(
        id: UUID = UUID(),
        filename: String,
        mimeType: String = "application/octet-stream",
        byteSize: Int64 = 0,
        localPath: String? = nil
    ) {
        self.id = id
        self.filename = filename
        self.mimeType = mimeType
        self.byteSize = byteSize
        self.localPath = localPath
    }
}

public struct Message: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let conversationID: UUID
    public let accountID: UUID
    public let providerID: ProviderID
    public let remoteID: String
    public let senderID: String
    public let senderName: String
    public let senderAddress: String?
    public let body: String
    public let subject: String?
    public let timestamp: Date
    public let isOutgoing: Bool
    public let replyToMessageID: String?
    public let emailMessageID: String?
    public let inReplyToHeader: String?
    public let referencesHeader: [String]
    public let threadID: String?
    public let attachments: [MessageAttachment]

    public init(
        id: UUID = UUID(),
        conversationID: UUID,
        accountID: UUID,
        providerID: ProviderID,
        remoteID: String,
        senderID: String,
        senderName: String,
        senderAddress: String? = nil,
        body: String,
        subject: String? = nil,
        timestamp: Date = Date(),
        isOutgoing: Bool = false,
        replyToMessageID: String? = nil,
        emailMessageID: String? = nil,
        inReplyToHeader: String? = nil,
        referencesHeader: [String] = [],
        threadID: String? = nil,
        attachments: [MessageAttachment] = []
    ) {
        self.id = id
        self.conversationID = conversationID
        self.accountID = accountID
        self.providerID = providerID
        self.remoteID = remoteID
        self.senderID = senderID
        self.senderName = senderName
        self.senderAddress = senderAddress
        self.body = body
        self.subject = subject
        self.timestamp = timestamp
        self.isOutgoing = isOutgoing
        self.replyToMessageID = replyToMessageID
        self.emailMessageID = emailMessageID
        self.inReplyToHeader = inReplyToHeader
        self.referencesHeader = referencesHeader
        self.threadID = threadID
        self.attachments = attachments
    }
}
