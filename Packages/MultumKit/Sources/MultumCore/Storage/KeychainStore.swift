import Foundation
import Security

/// Per-account isolated secret storage backed by Apple Keychain, with an
/// in-memory ephemeral mode for headless unit tests and `--self-test` runs.
public final class KeychainStore: @unchecked Sendable {
    public static let shared = KeychainStore()

    private let service: String
    private let inMemoryOnly: Bool
    private let lock = NSLock()
    private var memoryVault: [UUID: AccountCredentials] = [:]

    public init(service: String = "enotix.MultumChat.accounts", inMemoryOnly: Bool = false) {
        self.service = service
        self.inMemoryOnly = inMemoryOnly
    }

    public func save(_ credentials: AccountCredentials, for accountID: UUID) throws {
        lock.lock()
        memoryVault[accountID] = credentials
        lock.unlock()
        if inMemoryOnly {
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

        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var newItem = query
            newItem[kSecValueData as String] = data
            newItem[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(newItem as CFDictionary, nil)
        }
    }

    public func load(for accountID: UUID) -> AccountCredentials {
        lock.lock()
        if let cached = memoryVault[accountID] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        if inMemoryOnly {
            return .empty
        }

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
        lock.lock()
        memoryVault[accountID] = resolved
        lock.unlock()
        return resolved
    }

    public func delete(for accountID: UUID) {
        lock.lock()
        memoryVault.removeValue(forKey: accountID)
        lock.unlock()
        if inMemoryOnly {
            return
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountID.uuidString
        ]
        SecItemDelete(query as CFDictionary)
    }
}
