import Testing
import Foundation
@testable import MultumCore
@testable import MultumProviders

@Suite("Google Chat Dynamite Protocol")
struct GoogleChatDynamiteTests {
    @Test("Computes SAPISIDHASH authorization header with SHA-1 digest")
    func sapisidHashFormat() {
        let header = GoogleChatDynamiteClient.sapisidHashHeader(
            sapisid: "test-sapisid-token",
            origin: "https://chat.google.com",
            timestamp: 1_734_100_000
        )
        #expect(header.hasPrefix("SAPISIDHASH 1734100000_"))
        let parts = header.split(separator: "_")
        #expect(parts.count == 2)
        #expect(parts[1].count == 40)
        #expect(parts[1].allSatisfy { $0.isHexDigit })
    }

    @Test("Strips XSSI prefix and parses get_world JSPB conversations with real timestamps and sharp avatars")
    func parsesGetWorldConversations() throws {
        let rawPayload = """
        )]}'
        [[
            [[["AAAA_SPACE_1"]], "Product Team", "1734112345678901", "Let's ship the update today", "https://lh3.googleusercontent.com/a-/avatar1=s32-c"],
            [[null, null, ["DM_TOKEN_99"]], "Alice Smith", 1734099000123456, "Hey, check Google Chat!", "https://lh3.googleusercontent.com/a-/alice=w36-h36-c", 2]
        ]]
        """
        let account = Account(
            providerID: .googleChat,
            displayName: "Google Chat",
            accountIdentifier: "me@gmail.com"
        )
        let convs = GoogleChatDynamiteClient.parseWorldConversations(
            from: Data(rawPayload.utf8),
            account: account
        )

        #expect(convs.count == 2)

        let dm = try #require(convs.first(where: { $0.remoteID == "gchat:dm/DM_TOKEN_99" }))
        #expect(dm.isGroup == false)
        #expect(dm.title == "Alice Smith")
        #expect(dm.unreadCount == 2)
        #expect(dm.avatarURL == "https://lh3.googleusercontent.com/a-/alice=s160-c")
        #expect(abs(dm.lastMessageAt.timeIntervalSince1970 - 1_734_099_000.123456) < 0.01)

        let space = try #require(convs.first(where: { $0.remoteID == "gchat:space/AAAA_SPACE_1" }))
        #expect(space.isGroup == true)
        #expect(space.title == "Product Team")
        #expect(space.avatarURL == "https://lh3.googleusercontent.com/a-/avatar1=s160-c")
        #expect(abs(space.lastMessageAt.timeIntervalSince1970 - 1_734_112_345.678901) < 0.01)
    }

    @Test("Parses list_topics JSPB messages in chronological order with microsecond timestamps")
    func parsesListTopicsMessages() {
        let rawPayload = """
        )]}'
        [
            [
                [
                    "topic_1",
                    [
                        ["msg_2", ["uid_me", "me@gmail.com"], "1734112000500000", "Reply from me"],
                        ["msg_1", ["uid_alice", "Alice Smith"], "1734111000250000", "First incoming message"]
                    ]
                ]
            ]
        ]
        """
        let account = Account(
            providerID: .googleChat,
            displayName: "Google Chat",
            accountIdentifier: "me@gmail.com"
        )
        let conversation = Conversation(
            accountID: account.id,
            providerID: .googleChat,
            remoteID: "gchat:dm/DM_TOKEN_99",
            title: "Alice Smith",
            isGroup: false
        )

        let messages = GoogleChatDynamiteClient.parseTopicMessages(
            from: Data(rawPayload.utf8),
            account: account,
            conversation: conversation
        )

        #expect(messages.count == 2)
        #expect(messages[0].remoteID == "gchat-msg_1")
        #expect(messages[0].senderName == "Alice Smith")
        #expect(messages[0].body == "First incoming message")
        #expect(messages[0].isOutgoing == false)
        #expect(abs(messages[0].timestamp.timeIntervalSince1970 - 1_734_111_000.25) < 0.01)

        #expect(messages[1].remoteID == "gchat-msg_2")
        #expect(messages[1].senderName == "You")
        #expect(messages[1].body == "Reply from me")
        #expect(messages[1].isOutgoing == true)
        #expect(abs(messages[1].timestamp.timeIntervalSince1970 - 1_734_112_000.5) < 0.01)
    }
}
