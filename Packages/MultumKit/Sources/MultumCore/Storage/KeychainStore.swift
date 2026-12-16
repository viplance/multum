import Foundation
import Security

/// Per-account isolated secret storage backed by Apple Keychain, with an
/// in-memory ephemeral mode for headless unit tests and `--self-test` runs.
public final class KeychainStore: @unchecked Sendable {
    public static let shared = KeychainStore()

    private let service: String
    private let inMemoryOnly: Bool
    private final class SharedState: @unchecked Sendable {
        let lock = NSRecursiveLock()
        var vaults: [String: [UUID: AccountCredentials]] = [:]
    }
    private static let state = SharedState()
    private var memoryVault: [UUID: AccountCredentials] = [:]

    public init(service: String = "enotix.MultumChat.accounts", inMemoryOnly: Bool = false) {
        self.service = service
        self.inMemoryOnly = inMemoryOnly
    }

    public func save(_ credentials: AccountCredentials, for accountID: UUID) throws {
        Self.state.lock.lock()
        defer { Self.state.lock.unlock() }
        if inMemoryOnly {
            memoryVault[accountID] = credentials
            return
        }

        let data = try JSONEncoder().encode(credentials)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountID.uuidString
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]

        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var newItem = query
            newItem[kSecValueData as String] = data
            newItem[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(newItem as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Could not save account credentials in Keychain (\(status))."])
        }
        Self.state.vaults[service, default: [:]][accountID] = credentials
    }

    /// Atomic within this process: preserve concurrently updated cookies and device keys.
    @discardableResult
    public func update(for accountID: UUID, _ transform: (inout AccountCredentials) throws -> Void) throws -> AccountCredentials {
        Self.state.lock.lock()
        defer { Self.state.lock.unlock() }
        var credentials = load(for: accountID)
        try transform(&credentials)
        try save(credentials, for: accountID)
        return credentials
    }

    public func load(for accountID: UUID) -> AccountCredentials {
        Self.state.lock.lock()
        defer { Self.state.lock.unlock() }
        if inMemoryOnly { return memoryVault[accountID] ?? .empty }
        if let cached = Self.state.vaults[service]?[accountID] { return cached }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        let resolved: AccountCredentials
        if status == errSecSuccess,
           let data = item as? Data,
           let decoded = try? JSONDecoder().decode(AccountCredentials.self, from: data) {
            resolved = decoded
        } else {
            resolved = .empty
        }
        // Do not cache a transient Keychain failure as an empty account.
        if status == errSecSuccess { Self.state.vaults[service, default: [:]][accountID] = resolved }
        return resolved
    }

    public func delete(for accountID: UUID) {
        Self.state.lock.lock()
        defer { Self.state.lock.unlock() }
        if inMemoryOnly {
            memoryVault.removeValue(forKey: accountID)
            return
        }
        Self.state.vaults[service]?[accountID] = nil

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountID.uuidString
        ]
        SecItemDelete(query as CFDictionary)
    }
}
