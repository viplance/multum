import Foundation
import Testing
@testable import MultumProviders

@Suite("Email read acknowledgement cache")
struct EmailInboxCacheTests {
    private func unread() -> ParsedEmailEnvelope {
        var envelope = RFC5322Parser.parse(uid: "42", rawHeaders: "From: sender@example.com\r\nSubject: Test", rawBody: "Body")
        envelope.isUnread = true
        return envelope
    }

    @Test("Acknowledged reads immediately update cached inbox flags and preserve other mailboxes")
    func acknowledgedRead() async throws {
        let cache = EmailInboxCache()
        let account = UUID(), other = UUID()
        let envelope = unread()
        _ = try await cache.fetchOAuth(accountID: account) { [envelope] }
        _ = try await cache.fetchOAuth(accountID: other) { [envelope] }
        await cache.markSeen(accountID: account, uids: ["42"])
        let read = try await cache.fetchOAuth(accountID: account) { Issue.record("Should use cache"); return [] }
        let unchanged = try await cache.fetchOAuth(accountID: other) { [] }
        #expect(read.first?.isUnread == false)
        #expect(unchanged.first?.isUnread == true)
        // A later authoritative fetch must still accept an external mark-unread.
        await cache.invalidate(accountID: account)
        let refreshed = try await cache.fetchOAuth(accountID: account) { [envelope] }
        #expect(refreshed.first?.isUnread == true)
    }

    @Test("An inbox fetch started before a read acknowledgement cannot resurrect its unread flag")
    func overlappingFetch() async throws {
        let cache = EmailInboxCache()
        let account = UUID()
        let envelope = unread()
        let result = try await cache.fetchOAuth(accountID: account) {
            await cache.markSeen(accountID: account, uids: ["42"])
            return [envelope]
        }
        #expect(result.first?.isUnread == false)
    }
}
