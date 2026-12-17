import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

@Suite("Cross-provider group metadata")
struct GroupMetadataTests {
    @Test("Every provider presents Group and an authoritative count without counting partial names")
    func groupSubtitles() {
        for provider in [ProviderID.telegram, .whatsapp, .facebook, .linkedin, .teams, .googleChat, ProviderID(rawValue: "custom")] {
            let group = Conversation(accountID: UUID(), providerID: provider, remoteID: "group", title: "Team",
                                     subtitle: "Account", isGroup: true, participantNames: ["Team"], participantCount: 24)
            #expect(group.displaySubtitle == "Group (24) · Account")
            var unknown = group
            unknown.participantCount = nil
            #expect(unknown.displaySubtitle == "Group · Account")
            unknown.subtitle = "Group · Telegram"
            #expect(unknown.displaySubtitle == "Group · Telegram")
            unknown.participantCount = 7
            #expect(unknown.displaySubtitle == "Group (7) · Telegram")
            unknown.isGroup = false
            #expect(unknown.displaySubtitle == unknown.subtitle)
        }
    }

    @Test("Group counts survive storage, partial live updates, and decreases when members leave")
    func persistsCounts() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let account = Account(providerID: .whatsapp, displayName: "WA", accountIdentifier: "test")
        try await store.upsertAccount(account)
        var group = Conversation(accountID: account.id, providerID: .whatsapp, remoteID: "group@g.us",
                                 title: "Team", isGroup: true, participantCount: 12)
        try await store.upsertConversation(group)
        group.participantCount = nil
        try await store.upsertConversation(group)
        #expect(try await store.fetchConversations(accountID: account.id).first?.participantCount == 12)
        group.participantCount = 10
        try await store.upsertConversation(group)
        #expect(try await store.fetchConversations(accountID: account.id).first?.participantCount == 10)
    }

    @Test("Old conversation snapshots without counts still decode")
    func backwardCompatibleCodable() throws {
        let group = Conversation(accountID: UUID(), providerID: .telegram, remoteID: "g", title: "Team", isGroup: true)
        let data = try JSONEncoder().encode(group)
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "participantCount")
        let decoded = try JSONDecoder().decode(Conversation.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.participantCount == nil)
        #expect(decoded.displaySubtitle == "Group")
    }

    @Test("Native protocol and JSON providers preserve member counts")
    func providerMappers() throws {
        let json = #"{"remoteID":"g","title":"Team","isGroup":true,"unreadCount":0,"lastMessageTimestamp":0,"lastMessagePreview":"","avatarURL":"","participantCount":6}"#
        let account = UUID()
        #expect(NativePayloadDecoder.decodeConversation(accountID: account, json: json)?.participantCount == 6)
        #expect(try FacebookNativeMapper.conversations(json: "[" + json + "]", accountID: account).first?.participantCount == 6)
        #expect(try LinkedInNativeMapper.conversations(json: "[" + json + "]", accountID: account).first?.participantCount == 6)
    }

    @Test("Teams uses explicit totals and rejects incomplete roster pages")
    func teamsRosterCounts() {
        let preview: [[String: Any]] = [["id": "a"], ["id": "b"]]
        #expect(TeamsChatServiceClient.participantCount(from: ["memberCount": "42", "members": preview]) == 42)
        #expect(TeamsChatServiceClient.participantCount(from: ["members": preview, "members@odata.nextLink": "next"]) == nil)
        #expect(TeamsChatServiceClient.participantCount(from: ["members": preview + [["id": "a"]]]) == 2)
        #expect(TeamsChatServiceClient.participantCount(from: ["members": [["displayName": "Preview only"]]]) == nil)
    }

    @Test("Google Chat ignores preview names and incomplete membership lists")
    func completeRosterOnly() {
        let partial: [Any] = [["a"], ["b"]]
        var item = Array<Any>(repeating: NSNull(), count: 20)
        item[5] = [partial, [], 0]
        item[19] = [partial, true, "Team"]
        #expect(GoogleChatNativeAPI.completeParticipantCount(item) == nil)
        item[5] = [partial, [], 1]
        #expect(GoogleChatNativeAPI.completeParticipantCount(item) == 2)
    }

    @Test("Google Chat member counts exclude invited users and deduplicate joined users")
    func joinedRosterIDs() {
        func membership(_ id: String, state: Int) -> [Any] { [[[[id]]], 0, state] }
        let root: [Any] = [[membership("self", state: 2), membership("peer", state: 2), membership("peer", state: 2), membership("invite", state: 1)]]
        #expect(GoogleChatNativeAPI.joinedMemberIDs(root) == ["self", "peer"])
    }
}
