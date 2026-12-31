import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

@Suite("Teams ChatService Protocol")
struct TeamsChatServiceTests {
    @Test("Regional presence 301 preserves POST, bearer token, and the queried peers", arguments: ["", "?", "?route=regional"])
    func preservesRegionalPresenceQuery(query: String) throws {
        let source = URL(string: "https://presence.teams.microsoft.com/v1/presence/getpresence/")!
        var original = URLRequest(url: source)
        original.httpMethod = "POST"
        original.httpBody = Data("[{\"mri\":\"8:orgid:peer\"}]".utf8)
        original.setValue("Bearer test-token", forHTTPHeaderField: "Authorization")
        original.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let response = HTTPURLResponse(url: source, statusCode: 301, httpVersion: nil, headerFields: nil)!
        // This is the GET without credentials/body that URLSession proposes for 301.
        let proposed = URLRequest(url: URL(string: "https://noam.presence.teams.microsoft.com/v1/presence/getpresence/\(query)")!)
        let redirected = try #require(TeamsPresenceRedirectDelegate.redirectedRequest(
            original: original, response: response, proposed: proposed
        ))
        #expect(redirected.url == proposed.url)
        #expect(redirected.httpMethod == "POST")
        #expect(redirected.httpBody == original.httpBody)
        #expect(redirected.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
        #expect(redirected.value(forHTTPHeaderField: "Content-Type") == "application/json")
    }

    @Test("Presence redirects cannot forward account credentials outside the original service")
    func rejectsUnsafePresenceRedirects() {
        let source = URL(string: "https://presence.teams.microsoft.com/v1/presence/getpresence/")!
        let original = URLRequest(url: source)
        let response = HTTPURLResponse(url: source, statusCode: 301, httpVersion: nil, headerFields: nil)!
        for target in [
            "https://example.com/v1/presence/getpresence/",
            "https://presence.teams.microsoft.com.example.com/v1/presence/getpresence/",
            "http://noam.presence.teams.microsoft.com/v1/presence/getpresence/",
            "https://noam.presence.teams.live.com/v1/presence/getpresence/",
            "https://noam.presence.teams.microsoft.com:8443/v1/presence/getpresence/",
            "https://user@noam.presence.teams.microsoft.com/v1/presence/getpresence/",
            "https://noam.presence.teams.microsoft.com/other"
        ] {
            #expect(TeamsPresenceRedirectDelegate.redirectedRequest(
                original: original, response: response, proposed: URLRequest(url: URL(string: target)!)
            ) == nil)
        }
    }

    @Test("Normalizes the retired ASM avatar port only on Skype media hosts")
    func normalizesAvatarPort() {
        #expect(TeamsChatServiceClient.normalizePictureURL("URL@https://us-distr.asm.skype.com:444/v1/objects/photo/views/avatar_fullsize")
            == "https://us-distr.asm.skype.com/v1/objects/photo/views/avatar_fullsize")
        #expect(TeamsChatServiceClient.normalizePictureURL("https://example.com:444/photo") == "https://example.com:444/photo")
        #expect(TeamsChatServiceClient.normalizePictureURL("http://example.com/photo") == nil)
    }

    @Test("Personal avatar route includes the signed-in user and the peer MRI")
    func buildsPersonalAvatarRoute() throws {
        let url = try #require(TeamsChatServiceClient.profilePictureURL(
            selfMRI: "8:orgid:self-id", peerMRI: "8:orgid:peer-id",
            mtBaseURL: "https://teams.cloud.microsoft/api/mt/part/amer-03", title: "Name & Other"
        ))
        #expect(url.path == "/api/mt/part/amer-03/beta/users/self-id/profilepicturev2/8:orgid:peer-id")
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        #expect(query?.first(where: { $0.name == "displayname" })?.value == "Name & Other")
        #expect(TeamsChatServiceClient.profilePictureURL(selfMRI: nil, peerMRI: "8:orgid:peer", mtBaseURL: nil, title: "Name") == nil)
    }

    @Test("Middle-tier photos prefer cookie authentication without a conflicting bearer")
    func prefersAvatarCookie() throws {
        let variants = TeamsChatServiceClient.middleTierHeaderVariants(mtToken: "bearer-token", cookieHeader: "authtoken=cookie-token")
        let first = try #require(variants.first)
        #expect(first.1.contains(where: { $0.0 == "Cookie" && $0.1 == "authtoken=cookie-token" }))
        #expect(!first.1.contains(where: { $0.0 == "Authorization" }))
        #expect(variants.count == 2)
        #expect(TeamsChatServiceClient.middleTierHeaderVariants(mtToken: nil, cookieHeader: nil).isEmpty)
    }

    @Test("Teams media preserves MIME types, download URLs and string sizes")
    func parsesMediaFiles() {
        let files: [[String: Any]] = [
            ["fileName": "photo.png", "type": "file", "fileType": "png", "fileSize": "1024", "objectUrl": "https://example.com/photo"],
            ["fileName": "clip.mp4", "type": "video/mp4", "fileSize": "2048", "objectUrl": "https://example.com/video"],
            ["fileName": "unknown.mp4", "type": "file"]
        ]
        let attachments = TeamsChatServiceClient.parseFilesProperty(from: ["files": files])
        #expect(attachments.map(\.mimeType) == ["image/png", "video/mp4", "video/mp4"])
        #expect(attachments.map(\.byteSize) == [1024, 2048, 0])
        #expect(attachments[0].remotePayload == "https://example.com/photo")
        #expect(attachments[1].remotePayload == "https://example.com/video")
    }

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
        // Without self/sender MRIs, the sender may be us; retain the unresolved title.
        #expect(convs[1].title == "19:userA_userB@unq.gbl.spaces")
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

    @Test("Decodes numeric and hex HTML entities in Teams messages")
    func decodesNumericAndHexHTMLEntities() {
        let html = "<p>Привет! Как дела?<br/>Я создал &#1084;ит на среду для подготовки по софт скилла&#1084;. Тебе удобно в это вре&#x043C;я?</p>"
        let cleaned = TeamsChatServiceClient.stripHTML(html)
        #expect(cleaned == "Привет! Как дела?\nЯ создал мит на среду для подготовки по софт скиллам. Тебе удобно в это время?")
    }

    @Test("Maps Teams named and hex-prefixed reaction emotion keys to Unicode emojis")
    func mapsAllTeamsEmotionKeys() {
        let account = Account(providerID: .teams, displayName: "Work", accountIdentifier: "me@company.com")
        let conv = Conversation(accountID: account.id, providerID: .teams, remoteID: "19:team@thread.v2", title: "Dev")
        let payload: [String: Any] = [
            "messages": [
                [
                    "id": "1734250500000",
                    "messagetype": "Text",
                    "from": "https://amer.ng.msg.teams.microsoft.com/v1/users/ME/contacts/8:orgid:other-1",
                    "imdisplayname": "Anvar",
                    "content": "Great job",
                    "originalarrivaltime": "2026-12-15T12:00:00.000Z",
                    "properties": [
                        "emotions": [
                            ["key": "1faf_hundredpointssymbol", "users": [["mri": "8:orgid:u1", "time": 1734250510000.0]]],
                            ["key": "praying", "users": [["mri": "8:orgid:u2", "time": 1734250520000.0]]],
                            ["key": "1f525_fire", "users": [["mri": "8:orgid:u3", "time": 1734250530000.0]]],
                            ["key": "1f680_unknowncustom", "users": [["mri": "8:orgid:u4", "time": 1734250540000.0]]],
                            ["key": "support", "users": [["mri": "8:orgid:u5", "time": 1734250550000.0]]],
                            ["key": "womanridingbike", "users": [["mri": "8:orgid:u6", "time": 1734250560000.0]]],
                            ["key": "starMSER", "users": [["mri": "8:orgid:u7", "time": 1734250570000.0]]],
                            ["key": "pepe_happy;0-eus-d18-b1770967b80bb4618bbec35c005127c4", "users": [["mri": "8:orgid:u8", "time": 1734250580000.0]]]
                        ]
                    ]
                ]
            ]
        ]
        let data = try! JSONSerialization.data(withJSONObject: payload)
        let msgs = TeamsChatServiceClient.parseMessagesJSON(data, conversation: conv, account: account, selfMRI: nil)

        #expect(msgs.count == 1)
        let emojis = msgs[0].reactions.map(\.emoji)
        #expect(emojis == ["💯", "🙏", "🔥", "🚀", "🫂", "🚴‍♀️", "⭐", ":pepe_happy:"])
        #expect(msgs[0].reactions.last?.imageURL == "https://eu-api.asm.skype.com/v1/objects/0-eus-d18-b1770967b80bb4618bbec35c005127c4/views/imgpsh_fullsize_anim")
    }

    @Test("Resolves Teams channel titles from spaceThreadTopic and topicThreadTopic when topic is absent")
    func resolvesSpaceAndTopicThreadTitles() {
        let account = Account(providerID: .teams, displayName: "Work", accountIdentifier: "me@company.com")
        let payload: [String: Any] = [
            "conversations": [
                [
                    "id": "19:abc@thread.tacv2",
                    "threadProperties": [
                        "threadType": "space",
                        "spaceThreadTopic": "[EDU]",
                        "topicThreadTopic": "★ General"
                    ],
                    "lastMessage": [
                        "imdisplayname": "Darya Shut",
                        "content": "Welcome!",
                        "originalarrivaltime": "2026-12-16T12:00:00.000Z"
                    ]
                ],
                [
                    "id": "19:def@thread.tacv2",
                    "threadProperties": [
                        "threadType": "space",
                        "spaceThreadTopic": "[EDU] AI Hub"
                    ],
                    "lastMessage": [
                        "imdisplayname": "Darya Shut",
                        "content": "Update",
                        "originalarrivaltime": "2026-12-16T11:00:00.000Z"
                    ]
                ]
            ]
        ]
        let data = try! JSONSerialization.data(withJSONObject: payload)
        let convs = TeamsChatServiceClient.parseConversationsJSON(data, accountID: account.id, selfMRI: nil)
        #expect(convs.count == 2)
        #expect(convs[0].title == "[EDU] — ★ General")
        #expect(convs[1].title == "[EDU] AI Hub")
    }

    @Test("Normalizes Teams URL@-prefixed group picture URLs")
    func normalizesTeamsPictureURLs() {
        #expect(TeamsChatServiceClient.normalizePictureURL("URL@https://eu-prod.asyncgw.teams.microsoft.com/v1/objects/abc/views/imgt1")
            == "https://eu-prod.asyncgw.teams.microsoft.com/v1/objects/abc/views/imgt1")
        #expect(TeamsChatServiceClient.normalizePictureURL("https://teams.cloud.microsoft/pic.jpg")
            == "https://teams.cloud.microsoft/pic.jpg")
        #expect(TeamsChatServiceClient.normalizePictureURL("") == nil)
    }

    @Test("Detects unread status via consumptionhorizon vs lastMessage id and ignores self messages")
    func detectsUnreadViaConsumptionHorizon() {
        let incomingNew: [String: Any] = [
            "id": "1734275000000",
            "from": "https://amer.ng.msg.teams.microsoft.com/v1/users/ME/contacts/8:orgid:other-1"
        ]
        let incomingOld: [String: Any] = [
            "id": "1734270000000",
            "from": "https://amer.ng.msg.teams.microsoft.com/v1/users/ME/contacts/8:orgid:other-1"
        ]
        let fromSelf: [String: Any] = [
            "id": "1734279000000",
            "from": "https://amer.ng.msg.teams.microsoft.com/v1/users/ME/contacts/8:orgid:self-123"
        ]
        let props: [String: Any] = ["consumptionhorizon": "1734270000000;1734270001000;1734270000000"]

        #expect(TeamsChatServiceClient.isConversationUnread(lastMessage: incomingNew, properties: props, selfMRI: "8:orgid:self-123") == true)
        #expect(TeamsChatServiceClient.isConversationUnread(lastMessage: incomingOld, properties: props, selfMRI: "8:orgid:self-123") == false)
        #expect(TeamsChatServiceClient.isConversationUnread(lastMessage: fromSelf, properties: props, selfMRI: "8:orgid:self-123") == false)
    }

    @Test("Does not stamp empty channels with Date() so active chats stay sorted on top")
    func doesNotStampEmptyChannelsWithNow() {
        let json: [String: Any] = [
            "conversations": [
                [
                    "id": "19:empty-channel@thread.tacv2",
                    "threadProperties": ["topic": "Empty Channel", "threadType": "topic"]
                ],
                [
                    "id": "19:active-chat@unq.gbl.spaces",
                    "lastMessage": [
                        "id": "1734275000000",
                        "content": "Hi there",
                        "imdisplayname": "Javokhir",
                        "originalarrivaltime": "2026-12-15T14:56:48Z"
                    ]
                ]
            ]
        ]
        let data = try! JSONSerialization.data(withJSONObject: json)
        let convs = TeamsChatServiceClient.parseConversationsJSON(data, accountID: UUID())

        #expect(convs.count == 2)
        #expect(convs[0].remoteID == "19:active-chat@unq.gbl.spaces")
        #expect(convs[1].title == "Empty Channel")
        #expect(convs[1].lastMessageAt == Date(timeIntervalSince1970: 0))
    }

    @Test("Teams group titles never come from the last message sender")
    func groupNamesIgnoreSenders() throws {
        for sender in ["Alex", "Microsoft Teams", "Me"] {
            let payload: [String: Any] = ["conversations": [[
                "id": "19:group@thread.v2",
                "threadProperties": ["threadType": "topic"],
                "lastMessage": ["imdisplayname": sender, "content": "Hello"]
            ]]]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let chat = try #require(TeamsChatServiceClient.parseConversationsJSON(data, accountID: UUID()).first)
            #expect(chat.title == chat.remoteID)
        }
    }

    @Test("Teams outgoing messages cannot rename a direct chat to our own name")
    func directNameIgnoresSelf() throws {
        let payload: [String: Any] = ["conversations": [[
            "id": "19:self_peer@unq.gbl.spaces",
            "threadProperties": ["threadType": "chat"],
            "members": [["mri": "8:orgid:self", "displayName": "My Name"],
                        ["mri": "8:orgid:peer", "displayName": "Contact Name"]],
            "lastMessage": ["imdisplayname": "My Name", "from": "8:orgid:self", "content": "Hello"]
        ]]]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let chat = try #require(TeamsChatServiceClient.parseConversationsJSON(data, accountID: UUID(), selfMRI: "8:orgid:self").first)
        #expect(chat.title == "Contact Name")
    }

    @Test("Maps Teams presence availability payloads to UserPresence")
    func mapsTeamsPresencePayloads() throws {
        let payload: [[String: Any]] = [
            ["mri": "8:orgid:1", "presence": ["availability": "Available"]],
            ["mri": "8:orgid:2", "presence": ["availability": "Away"]],
            ["mri": "8:orgid:3", "presence": ["availability": "BeRightBack"]],
            ["mri": "8:orgid:4", "presence": ["availability": "InACall"]],
            ["mri": "8:orgid:5", "presence": ["availability": "DoNotDisturb"]],
            ["mri": "8:orgid:6", "presence": ["availability": "Offline"]]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let parsed = TeamsChatServiceClient.parsePresenceJSON(data)
        #expect(parsed["8:orgid:1"] == .online)
        #expect(parsed["8:orgid:2"] == .away)
        #expect(parsed["8:orgid:3"] == .away)
        #expect(parsed["8:orgid:4"] == .busy)
        #expect(parsed["8:orgid:5"] == .busy)
        #expect(parsed["8:orgid:6"] == .offline)
    }

    @Test("extractInlineImages ignores inline custom emoji imgs but keeps real images and stickers")
    func extractInlineImagesIgnoresEmojis() {
        let html = """
        <p>Правки в 71, 80 и 94 внесены <img itemtype="http://schema.skype.com/Emoji" src="https://us-prod.asyncgw.teams.microsoft.com/v1/objects/0-eus-d19-5849b5d3bf713f4ef9b7b07716a12361/views/imgt2_anim" alt="check" /></p>
        <p><img class="emoji" src="https://us-prod.asyncgw.teams.microsoft.com/v1/objects/0-eus-d19-11111111111111111111111111111111/views/imgt2_anim" /></p>
        <p><img src="https://us-prod.asyncgw.teams.microsoft.com/v1/objects/0-eus-d19-22222222222222222222222222222222/views/imgt2" /></p>
        """
        let extracted = TeamsChatServiceClient.extractInlineImages(from: html)
        #expect(extracted.count == 1)
        #expect(extracted.first?.remotePayload == "https://us-prod.asyncgw.teams.microsoft.com/v1/objects/0-eus-d19-22222222222222222222222222222222/views/imgt2")
    }

    @Test("stripHTML preserves headings, list items, line breaks, and inline markdown formatting")
    func stripHTMLPreservesFormatting() {
        let html = "<h3>Регистрация ипотеки перед выплатой</h3><p>Нужно ли <strong>дожидаться</strong> официальной <em>регистрации</em>?</p><ul><li>Пункт 1</li><li>Пункт 2</li></ul>"
        let stripped = TeamsChatServiceClient.stripHTML(html)
        #expect(stripped.contains("Регистрация ипотеки перед выплатой\n"))
        #expect(stripped.contains("**дожидаться**"))
        #expect(stripped.contains("*регистрации*"))
        #expect(stripped.contains("• Пункт 1\n• Пункт 2"))
    }

}
