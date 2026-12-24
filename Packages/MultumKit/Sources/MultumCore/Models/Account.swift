import Foundation

public enum AccountStatus: String, Codable, Sendable, CaseIterable {
    case connected
    case syncing
    case needsAuth
    case error
    case disconnected
}

public struct Account: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let providerID: ProviderID
    public var displayName: String
    public var accountIdentifier: String
    public var notificationsEnabled: Bool
    public var status: AccountStatus
    public var isDemo: Bool
    public var config: [String: String]
    public var createdAt: Date

    /// Whether the account is temporarily active. Disabling keeps Keychain auth intact.
    public var isActive: Bool {
        get { config["isActive"] != "false" }
        set { config["isActive"] = newValue ? "true" : "false" }
    }

    public init(
        id: UUID = UUID(),
        providerID: ProviderID,
        displayName: String,
        accountIdentifier: String,
        notificationsEnabled: Bool = true,
        status: AccountStatus = .connected,
        isDemo: Bool = false,
        config: [String: String] = [:],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.providerID = providerID
        self.displayName = displayName
        self.accountIdentifier = accountIdentifier
        self.notificationsEnabled = notificationsEnabled
        self.status = status
        self.isDemo = isDemo
        self.config = config
        self.createdAt = createdAt
    }
}

public struct AccountCredentials: Sendable, Codable, Equatable {
    public var secrets: [String: String]
    public var cookies: [String: String]

    public init(secrets: [String: String] = [:], cookies: [String: String] = [:]) {
        self.secrets = secrets
        self.cookies = cookies
    }

    public static let empty = AccountCredentials()
}
