import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

@Suite("Teams mentions and contact information")
struct TeamsMentionTests {
    private func span(_ id: Int, _ name: String) -> String {
        "<span itemtype=\"http://schema.skype.com/Mention\" itemscope=\"\" itemid=\"\(id)\">\(name)</span>"
    }

    @Test("Everyone and personal mentions retain server identities after HTML/entity decoding")
    func nativeMentions() throws {
        let metadata: [[String: Any]] = [
            ["itemid": 0, "mri": "19:group@thread.v2", "mentionType": "everyone", "displayName": "Everyone"],
            ["itemid": 1, "mri": "8:orgid:peer", "mentionType": "person", "displayName": "Alex"]
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: metadata), as: UTF8.self)
        let html = "<p>\(span(0, "Everyone"))&nbsp;Привет &#1084;ир 👩🏽‍💻</p><p>\(span(1, "Alex"))&nbsp;проверь</p>"
        let parsed = TeamsChatServiceClient.bodyWithMentions(html, properties: ["mentions": json])
        #expect(parsed.body == TeamsChatServiceClient.stripHTML(html))
        #expect(parsed.mentions.map(\.kind) == [.everyone, .person])
        #expect(parsed.mentions[0].participantID == nil)
        #expect(parsed.mentions[1].participantID == "8:orgid:peer")
        for mention in parsed.mentions {
            #expect(mention.isValid(in: parsed.body))
            #expect((parsed.body as NSString).substring(with: NSRange(location: mention.offset, length: mention.length)) == mention.displayName)
        }
        #expect(parsed.mentions[1].offset == (parsed.body as NSString).range(of: "Alex").location)
    }

    @Test("Identical display names and nested formatting do not redirect to the wrong participant")
    func duplicateNames() {
        let html = "<p>👨‍👩‍👧‍👦 Alex <span style='color:blue'>\(span(1, "<b>Alex</b>"))</span> / \(span(2, "Alex"))</p>"
        let parsed = TeamsChatServiceClient.bodyWithMentions(html, properties: ["mentions": [
            ["itemid": 1, "mri": "8:orgid:first", "mentionType": "person"],
            ["itemid": 2, "mri": "8:orgid:second", "mentionType": "person"]
        ]])
        #expect(parsed.body == "👨‍👩‍👧‍👦 Alex **Alex** / Alex")
        #expect(parsed.mentions.map(\.participantID) == ["8:orgid:first", "8:orgid:second"])
        #expect(parsed.mentions.count == 2)
        #expect(parsed.mentions[0].offset > (parsed.body as NSString).range(of: "Alex").location)
        #expect(parsed.mentions[1].offset > parsed.mentions[0].offset)
    }

    @Test("Names without verified mention metadata stay plain text")
    func unknownMentions() {
        let html = "<p>Everyone \(span(1, "Alex"))</p>"
        for properties: [String: Any] in [[:], ["mentions": "not JSON"], ["mentions": [["itemid": 1, "mentionType": "person", "mri": "19:group"]]]] {
            let parsed = TeamsChatServiceClient.bodyWithMentions(html, properties: properties)
            #expect(parsed.body == "Everyone Alex")
            #expect(parsed.mentions.isEmpty)
        }
    }

    @Test("The native message mapper excludes mentions inside reply quotes")
    func messageMapping() throws {
        let account = Account(providerID: .teams, displayName: "Teams", accountIdentifier: "self")
        let chat = Conversation(accountID: account.id, providerID: .teams, remoteID: "19:group", title: "Group", isGroup: true)
        let html = "<blockquote itemtype=\"http://schema.skype.com/Reply\" itemid=\"old\"><p>\(span(0, "Old mention"))</p></blockquote><p>\(span(1, "Alex")) hello</p>"
        let data = try JSONSerialization.data(withJSONObject: ["messages": [[
            "id": "message", "content": html, "from": "8:orgid:sender", "imdisplayname": "Sender",
            "properties": ["mentions": [
                ["itemid": 0, "mentionType": "person", "mri": "8:orgid:quoted"],
                ["itemid": 1, "mentionType": "person", "mri": "8:orgid:alex"]
            ]]
        ]]])
        let message = try #require(TeamsChatServiceClient.parseMessagesJSON(data, conversation: chat, account: account, selfMRI: nil).first)
        #expect(message.body == "Alex hello")
        #expect(message.mentions?.count == 1)
        #expect(message.mentions?.first?.participantID == "8:orgid:alex")
    }

    @Test("Mentions survive storage, reaction changes and partial updates; an edit removes stale ranges")
    func storage() async throws {
        let store = try SQLiteStore()
        let account = Account(providerID: .teams, displayName: "Teams", accountIdentifier: "self")
        let chat = Conversation(accountID: account.id, providerID: .teams, remoteID: "19:group", title: "Group", isGroup: true)
        try await store.upsertAccount(account)
        try await store.upsertConversation(chat)
        let mention = MessageMention(kind: .person, participantID: "8:orgid:alex", displayName: "Alex", offset: 0, length: 4)
        let message = Message(conversationID: chat.id, accountID: account.id, providerID: .teams,
                              remoteID: "m", senderID: "sender", senderName: "Sender", body: "Alex hello", mentions: [mention])
        try await store.upsertMessages([message])
        let loaded = try #require(await store.fetchMessages(conversationID: chat.id).first)
        #expect(loaded.mentions == [mention])
        #expect(loaded.updatingReactions([]).mentions == [mention])
        #expect(loaded.updatingAttachments([]).mentions == [mention])
        #expect(loaded.updatingDeliveryStatus(.read).mentions == [mention])
        let partial = Message(conversationID: chat.id, accountID: account.id, providerID: .teams,
                              remoteID: "m", senderID: "sender", senderName: "Sender", body: "Alex hello")
        try await store.upsertMessages([partial])
        #expect(try await store.fetchMessages(conversationID: chat.id).first?.mentions == [mention])
        try await store.upsertMessages([loaded.updatingBody("Changed")])
        #expect(try await store.fetchMessages(conversationID: chat.id).first?.mentions?.isEmpty != false)
    }

    @Test("Legacy messages decode without mention metadata and invalid UTF-16 ranges are rejected")
    func compatibility() throws {
        let message = Message(conversationID: UUID(), accountID: UUID(), providerID: .teams,
                              remoteID: "m", senderID: "s", senderName: "Sender", body: "👀 Alex")
        let encoded = try JSONEncoder().encode(message)
        let decoded = try JSONDecoder().decode(Message.self, from: encoded)
        #expect(decoded.mentions == nil)
        #expect(!MessageMention(kind: .person, displayName: "bad", offset: 1, length: 1).isValid(in: message.body))
        #expect(!MessageMention(kind: .person, displayName: "bad", offset: Int.max, length: 4).isValid(in: message.body))
    }

    @Test("Contact fields include available directory information and omit null or internal values")
    func profiles() {
        let rows: [[String: Any]] = [["mri": "8:orgid:alex", "displayName": "Alex", "email": "alex@example.com",
            "givenName": "Alex", "department": "Engineering", "jobTitle": "Engineer", "tenantName": "Company",
            "isShortProfile": false, "officeLocation": NSNull(), "phones": [["type": "mobile", "number": "+123"]],
            "smtpAddresses": ["SMTP:alex@example.com"], "accountEnabled": true]]
        let contact = TeamsChatServiceClient.contactProfiles(rows, selfMRI: "8:orgid:alex")["8:orgid:alex"]
        #expect(contact?.isSelf == true)
        #expect(contact?.name == "Alex")
        #expect(contact?.fields.contains(InformationField("Department", "Engineering")) == true)
        #expect(contact?.fields.contains(InformationField("Mobile", "+123")) == true)
        #expect(contact?.fields.filter { $0.label == "Email" }.count == 1)
        #expect(contact?.fields.contains(where: { $0.value == "<null>" || $0.label == "isShortProfile" }) == false)
    }
}
