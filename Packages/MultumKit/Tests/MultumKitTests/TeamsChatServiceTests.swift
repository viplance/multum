import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

@Suite("Teams ChatService Protocol")
struct TeamsChatServiceTests {
    @Test("Detects native skypetoken from cookies or secrets")
    func detectsNativeToken() {
        let withCookie = AccountCredentials(cookies: ["_teams_skypetoken": "eyJ.abc.def"])
        let withSecret = AccountCredentials(secrets: ["skypeToken": "tok-123"])
        let empty = AccountCredentials(cookies: ["_session_verified": "1"])

        #expect(TeamsChatServiceClient.hasNativeToken(withCookie))
        #expect(TeamsChatServiceClient.hasNativeToken(withSecret))
        #expect(!TeamsChatServiceClient.hasNativeToken(empty))
    }

    @Test("Parses chatsvc conversations payload with group and 1:1 chats")
    func parsesConversations() {
        let json: [String: Any] = [
            "conversations": [
                [
                    "id": "19:project-alpha@thread.v2",
                    "threadProperties": [
                        "topic": "Project Alpha",
                        "threadType": "topic"
                    ],
                    "properties": [
                        "isread": "false"
                    ],
                    "lastMessage": [
                        "content": "<p>Build passed &amp; deployed</p>",
                        "imdisplayname": "Elena",
                        "originalarrivaltime": "2026-12-15T10:30:00.000Z"
                    ]
                ],
                [
                    "id": "19:userA_userB@unq.gbl.spaces",
                    "threadProperties": [
                        "threadType": "chat"
                    ],
                    "properties": [
                        "isread": "true"
                    ],
                    "lastMessage": [
                        "content": "See you at 3pm",
                        "imdisplayname": "Alex",
                        "originalarrivaltime": "2026-12-15T09:15:00Z"
                    ]
                ]
            ]
        ]
        let data = try! JSONSerialization.data(withJSONObject: json)
        let convs = TeamsChatServiceClient.parseConversationsJSON(data, accountID: UUID())

        #expect(convs.count == 2)
        #expect(convs[0].remoteID == "19:project-alpha@thread.v2")
        #expect(convs[0].title == "Project Alpha")
        #expect(convs[0].lastMessagePreview == "Build passed & deployed")
        #expect(convs[0].isGroup == true)
        #expect(convs[0].unreadCount == 1)

        #expect(convs[1].remoteID == "19:userA_userB@unq.gbl.spaces")
        #expect(convs[1].title == "Alex")
        #expect(convs[1].isGroup == false)
        #expect(convs[1].unreadCount == 0)
    }

    @Test("Parses chatsvc messages with HTML stripping, self MRI, and reactions")
    func parsesMessages() {
        let account = Account(
            providerID: .teams,
            displayName: "Work Teams",
            accountIdentifier: "me@company.com"
        )
        let conv = Conversation(
            accountID: account.id,
            providerID: .teams,
            remoteID: "19:project-alpha@thread.v2",
            title: "Project Alpha"
        )
        let json: [String: Any] = [
            "messages": [
                [
                    "id": "1734250000000",
                    "messagetype": "ThreadActivity/AddMember",
                    "content": "<addmember>...</addmember>"
                ],
                [
                    "id": "1734250100000",
                    "messagetype": "RichText/Html",
                    "from": "https://amer.ng.msg.teams.microsoft.com/v1/users/ME/contacts/8:orgid:other-1",
                    "imdisplayname": "Elena",
                    "content": "<div>Hello<br/>Team</div>",
                    "originalarrivaltime": "2026-12-15T10:00:00.000Z",
                    "properties": [
                        "emotions": [
                            [
                                "key": "heart",
                                "users": [
                                    ["mri": "8:orgid:self-123", "time": 1734250150000.0]
                                ]
                            ]
                        ]
                    ]
                ],
                [
                    "id": "1734250200000",
                    "messagetype": "Text",
                    "from": "https://amer.ng.msg.teams.microsoft.com/v1/users/ME/contacts/8:orgid:self-123",
                    "imdisplayname": "Me",
                    "content": "Ack!",
                    "originalarrivaltime": "2026-12-15T10:05:00.000Z"
                ]
            ]
        ]
        let data = try! JSONSerialization.data(withJSONObject: json)
        let msgs = TeamsChatServiceClient.parseMessagesJSON(
            data,
            conversation: conv,
            account: account,
            selfMRI: "8:orgid:self-123"
        )

        #expect(msgs.count == 2)
        #expect(msgs[0].remoteID == "1734250100000")
        #expect(msgs[0].body == "Hello\nTeam")
        #expect(msgs[0].isOutgoing == false)
        #expect(msgs[0].senderName == "Elena")
        #expect(msgs[0].reactions.count == 1)
        #expect(msgs[0].reactions[0].emoji == "❤️")
        #expect(msgs[0].reactions[0].isFromMe == true)

        #expect(msgs[1].remoteID == "1734250200000")
        #expect(msgs[1].isOutgoing == true)
        #expect(msgs[1].senderName == "You")
    }

    @Test("Parses Event/Call XML into clean human-readable call summary without leaking XML tokens")
    func parsesCallEventsCleanly() {
        let account = Account(providerID: .teams, displayName: "Work", accountIdentifier: "me@company.com")
        let conv = Conversation(accountID: account.id, providerID: .teams, remoteID: "19:call@thread.v2", title: "Standup")

        let callXML = """
        <partlist type="ended" alt="">
          <part identity="8:orgid:e6ee2c8b-6009-4615-9e70-3cce7beeaf70"><name>Dzmitry Sharko</name><duration>2156</duration></part>
          <part identity="8:orgid:a31f3b36-74b5-4149-aed9-de76cfdb3942"><name>Maxim Hainatski</name><duration>2156</duration></part>
          <callEnded>11/23/2026 10:26:34</callEnded>
          <url>https://api.flightproxy.teams.microsoft.com/api/v2/ep/conv-swce-04</url>
        </partlist>
        """
        let payload: [String: Any] = [
            "messages": [
                [
                    "id": "1734250300000",
                    "messagetype": "Event/Call",
                    "from": "https://amer.ng.msg.teams.microsoft.com/v1/users/ME/contacts/8:orgid:other-1",
                    "imdisplayname": "Maxim Hainatski",
                    "content": callXML,
                    "originalarrivaltime": "2026-12-15T10:30:00.000Z"
                ]
            ]
        ]
        let data = try! JSONSerialization.data(withJSONObject: payload)
        let msgs = TeamsChatServiceClient.parseMessagesJSON(data, conversation: conv, account: account, selfMRI: nil)

        #expect(msgs.count == 1)
        #expect(msgs[0].body == "📞 Call ended (35m 56s)")
        #expect(!msgs[0].body.contains("flightproxy"))
        #expect(!msgs[0].body.contains("8:orgid"))
    }

    @Test("Extracts Teams blockquote reply metadata and files property attachments")
    func parsesReplyQuoteAndAttachments() {
        let account = Account(providerID: .teams, displayName: "Work", accountIdentifier: "me@company.com")
        let conv = Conversation(accountID: account.id, providerID: .teams, remoteID: "19:team@thread.v2", title: "Dev")

        let replyHTML = """
        <blockquote itemtype="http://schema.skype.com/Reply" itemid="1734250100000">
        <strong itemprop="mri" itemid="8:orgid:other-1">Elena</strong>
        <span itemprop="time" time="1734250100000"></span>
        <p itemprop="preview">Can you share the report?</p>
        </blockquote><div><p>Here is the PDF report.</p></div>
        """
        let filesJSON = """
        [{"fileName":"report.pdf","type":"pdf","objectUrl":"https://contoso.sharepoint.com/report.pdf","fileSize":102400}]
        """
        let payload: [String: Any] = [
            "messages": [
                [
                    "id": "1734250400000",
                    "messagetype": "RichText/Html",
                    "from": "https://amer.ng.msg.teams.microsoft.com/v1/users/ME/contacts/8:orgid:self-123",
                    "imdisplayname": "Me",
                    "content": replyHTML,
                    "originalarrivaltime": "2026-12-15T11:00:00.000Z",
                    "properties": [
                        "files": filesJSON
                    ]
                ]
            ]
        ]
        let data = try! JSONSerialization.data(withJSONObject: payload)
        let msgs = TeamsChatServiceClient.parseMessagesJSON(
            data,
            conversation: conv,
            account: account,
            selfMRI: "8:orgid:self-123"
        )

        #expect(msgs.count == 1)
        #expect(msgs[0].body == "Here is the PDF report.")
        #expect(msgs[0].replyToMessageID == "1734250100000")
        #expect(msgs[0].replyToSenderName == "Elena")
        #expect(msgs[0].replyToPreview == "Can you share the report?")
        #expect(msgs[0].attachments.count == 1)
        #expect(msgs[0].attachments[0].filename == "report.pdf")
        #expect(msgs[0].attachments[0].mimeType == "com.adobe.pdf" || msgs[0].attachments[0].mimeType == "application/pdf")
        #expect(msgs[0].attachments[0].byteSize == 102400)
        #expect(msgs[0].attachments[0].remotePayload == "https://contoso.sharepoint.com/report.pdf")
    }
}
