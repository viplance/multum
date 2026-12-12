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

public struct ProviderDescriptor: Identifiable, Hashable, Codable, Sendable {
    public let id: ProviderID
    public let displayName: String
    public let shortName: String
    public let brandColorHex: String
    public let sfSymbolName: String
    public let authStrategy: AuthStrategy
    public let authFields: [AuthFieldDescriptor]
    public let capabilities: ProviderCapabilities
    public let unofficialProtocolNote: String?
    public let webLoginURL: URL?
    public let accountLabelPlaceholder: String
    public let identifierFieldLabel: String
    public let identifierRequired: Bool

    public init(
        id: ProviderID,
        displayName: String,
        shortName: String,
        brandColorHex: String,
        sfSymbolName: String,
        authStrategy: AuthStrategy,
        authFields: [AuthFieldDescriptor],
        capabilities: ProviderCapabilities,
        unofficialProtocolNote: String? = nil,
        webLoginURL: URL? = nil,
        accountLabelPlaceholder: String = "Account Label",
        identifierFieldLabel: String = "Account Identifier",
        identifierRequired: Bool = true
    ) {
        self.id = id
        self.displayName = displayName
        self.shortName = shortName
        self.brandColorHex = brandColorHex
        self.sfSymbolName = sfSymbolName
        self.authStrategy = authStrategy
        self.authFields = authFields
        self.capabilities = capabilities
        self.unofficialProtocolNote = unofficialProtocolNote
        self.webLoginURL = webLoginURL
        self.accountLabelPlaceholder = accountLabelPlaceholder
        self.identifierFieldLabel = identifierFieldLabel
        self.identifierRequired = identifierRequired
    }
}
