import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

@Suite("Credential Persistence")
struct CredentialPersistenceTests {
    @Test("Keychain instances share updates and deletions within the same service")
    func sharedCache() throws {
        let service = "enotix.MultumChat.tests.\(UUID().uuidString)"
        let a = KeychainStore(service: service), b = KeychainStore(service: service)
        let id = UUID()
        defer { a.delete(for: id) }
        let old = AccountCredentials(secrets: ["key": "old"])
        try a.save(old, for: id)
        #expect(b.load(for: id) == old)
        try a.update(for: id) { $0.secrets["key"] = "rotated" }
        #expect(b.load(for: id).secrets["key"] == "rotated")
        b.delete(for: id)
        #expect(a.load(for: id) == .empty)
    }

    @Test("Concurrent key and cookie updates preserve each other's fields")
    func atomicUpdates() async throws {
        let store = KeychainStore(inMemoryOnly: true), id = UUID()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<50 {
                group.addTask { try store.update(for: id) { $0.secrets["key-\(i)"] = "value" } }
            }
            try await group.waitForAll()
        }
        #expect(store.load(for: id).secrets.count == 50)
    }

    @Test("Facebook cookie rotations preserve keys and reject obsolete sessions")
    func facebookRotation() throws {
        let store = KeychainStore(inMemoryOnly: true), id = UUID()
        let original = AccountCredentials(secrets: ["otherKey": "keep"], cookies: ["c_user": "123", "xs": "old", "datr": "device"])
        try store.save(original, for: id)
        let state = FacebookKeychainState(accountID: id, credentials: original, keychain: store)
        func snapshot(_ xs: String) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: ["version": 1, "accountID": id.uuidString, "userID": "123", "deviceDB": "test", "cookies": ["c_user": "123", "xs": xs, "datr": "device"]]), as: UTF8.self)
        }
        try state.save(snapshot("first"))
        try state.save(snapshot("second"))
        #expect(store.load(for: id).cookies["xs"] == "second")
        #expect(store.load(for: id).secrets["otherKey"] == "keep")
        let obsolete = FacebookKeychainState(accountID: id, credentials: original, keychain: store)
        #expect(throws: (any Error).self) { try obsolete.save(snapshot("stale")) }
        #expect(store.load(for: id).cookies["xs"] == "second")
        store.delete(for: id)
        #expect(throws: (any Error).self) { try state.save(snapshot("resurrected")) }
        #expect(store.load(for: id) == .empty)
    }
}
