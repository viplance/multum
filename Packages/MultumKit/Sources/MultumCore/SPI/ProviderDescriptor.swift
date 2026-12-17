import Foundation

public enum AuthStrategy: String, Codable, Sendable {
    case imapSMTP
    case oauthPKCE
    case webSession
    case qrOrPhone
    case token
}

public struct AuthFieldDescriptor: Hashable, Codable, Sendable, Identifiable {
    public var id: String { key }
    public let key: String
    public let label: String
    public let placeholder: String
    public let isSecret: Bool
    public let isRequired: Bool
    public let defaultValue: String?
    public let isPrimaryIdentifier: Bool

    public init(
        key: String,
        label: String,
        placeholder: String = "",
        isSecret: Bool = false,
        isRequired: Bool = true,
        defaultValue: String? = nil,
        isPrimaryIdentifier: Bool = false
    ) {
        self.key = key
        self.label = label
        self.placeholder = placeholder
        self.isSecret = isSecret
        self.isRequired = isRequired
        self.defaultValue = defaultValue
        self.isPrimaryIdentifier = isPrimaryIdentifier
    }
}

public struct ProviderCapabilities: OptionSet, Hashable, Codable, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let directMessages = ProviderCapabilities(rawValue: 1 << 0)
    public static let groupChats     = ProviderCapabilities(rawValue: 1 << 1)
    public static let audioCalls     = ProviderCapabilities(rawValue: 1 << 2)
    public static let videoCalls     = ProviderCapabilities(rawValue: 1 << 3)
    public static let emailThreading = ProviderCapabilities(rawValue: 1 << 4)
    public static let reactions      = ProviderCapabilities(rawValue: 1 << 5)
    public static let attachments    = ProviderCapabilities(rawValue: 1 << 6)
}

public struct ProviderAttachmentLimits: Hashable, Codable, Sendable {
    public let maxFileSizeBytes: Int64
    public let maxImageSizeBytes: Int64
    public let maxFilesPerBatch: Int
    public let maxBatchTotalBytes: Int64

    public static let `default` = ProviderAttachmentLimits(
        maxFileSizeBytes: 25_000_000,
        maxImageSizeBytes: 25_000_000,
        maxFilesPerBatch: 10,
        maxBatchTotalBytes: 25_000_000
    )

    public init(
        maxFileSizeBytes: Int64,
        maxImageSizeBytes: Int64,
        maxFilesPerBatch: Int,
        maxBatchTotalBytes: Int64
    ) {
        self.maxFileSizeBytes = max(1, maxFileSizeBytes)
        self.maxImageSizeBytes = max(1, maxImageSizeBytes)
        self.maxFilesPerBatch = max(1, maxFilesPerBatch)
        self.maxBatchTotalBytes = max(1, maxBatchTotalBytes)
    }

    public func limitBytes(isImage: Bool) -> Int64 {
        isImage ? maxImageSizeBytes : maxFileSizeBytes
    }

    public func partitionIntoBatches<T>(_ items: [T], byteSize: (T) -> Int64) -> [[T]] {
        guard !items.isEmpty else { return [] }
        var batches: [[T]] = []
        var current: [T] = []
        var currentBytes: Int64 = 0

        for item in items {
            let size = max(0, byteSize(item))
            let wouldExceedCount = current.count >= maxFilesPerBatch
            let wouldExceedBytes = !current.isEmpty && (currentBytes + size > maxBatchTotalBytes)
            if wouldExceedCount || wouldExceedBytes {
                batches.append(current)
                current = [item]
                currentBytes = size
            } else {
                current.append(item)
                currentBytes += size
            }
        }
        if !current.isEmpty {
            batches.append(current)
        }
        return batches
    }
}

public struct ProviderDescriptor: Identifiable, Hashable, Codable, Sendable {
    public let id: ProviderID
    public let displayName: String
    public let shortName: String
    public let brandColorHex: String
    public let sfSymbolName: String
    public let assetIconName: String?
    public let authStrategy: AuthStrategy
    public let authFields: [AuthFieldDescriptor]
    public let capabilities: ProviderCapabilities
    public let unofficialProtocolNote: String?
    public let webLoginURL: URL?
    public let accountLabelPlaceholder: String
    public let identifierFieldLabel: String
    public let identifierRequired: Bool
    public let attachmentLimits: ProviderAttachmentLimits
    public let supportedReactions: [String]

    public init(
        id: ProviderID,
        displayName: String,
        shortName: String,
        brandColorHex: String,
        sfSymbolName: String,
        assetIconName: String? = nil,
        authStrategy: AuthStrategy,
        authFields: [AuthFieldDescriptor],
        capabilities: ProviderCapabilities,
        unofficialProtocolNote: String? = nil,
        webLoginURL: URL? = nil,
        accountLabelPlaceholder: String = "Account Label",
        identifierFieldLabel: String = "Account Identifier",
        identifierRequired: Bool = true,
        attachmentLimits: ProviderAttachmentLimits = .default,
        supportedReactions: [String] = []
    ) {
        self.id = id
        self.displayName = displayName
        self.shortName = shortName
        self.brandColorHex = brandColorHex
        self.sfSymbolName = sfSymbolName
        self.assetIconName = assetIconName
        self.authStrategy = authStrategy
        self.authFields = authFields
        self.capabilities = capabilities
        self.unofficialProtocolNote = unofficialProtocolNote
        self.webLoginURL = webLoginURL
        self.accountLabelPlaceholder = accountLabelPlaceholder
        self.identifierFieldLabel = identifierFieldLabel
        self.identifierRequired = identifierRequired
        self.attachmentLimits = attachmentLimits
        self.supportedReactions = supportedReactions
    }
}
