import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

@Suite("LinkedIn native Voyager mapping")
struct LinkedInNativeTests {
    @Test("LinkedIn opts into local synchronization and shared attachment downloading")
    func localTransport() {
        let provider = LinkedInProvider()
        #expect(provider is any LocalClientProvider)
        #expect(provider is any NativeAttachmentDownloading)
        #expect(provider.descriptor.capabilities.contains(.reactions))
    }
    @Test("Native history preserves dates, Unicode, ownership, quotes and media in shared models")
    func richMessage() throws {
        let account = Account(providerID: .linkedin, displayName: "Test", accountIdentifier: "self")
        let chat = Conversation(accountID: account.id, providerID: .linkedin, remoteID: "li:thread", title: "Peer")
        let json = #"""
        [{"remoteID":"urn:li:msg_message:123","conversationRemoteID":"li:thread","senderID":"urn:li:fsd_profile:self","senderName":"Анна","body":"Привет 👩‍💻\nhttps://example.com","timestamp":1700000000.123,"isOutgoing":true,"deliveryStatus":"sent","replyToMessageID":"original","replyToSenderName":"Peer","replyToPreview":"Previous","attachments":[{"filename":"Image.jpg","mimeType":"image/jpeg","byteSize":0,"remotePayload":"limedia:photo"},{"filename":"Video.mp4","mimeType":"video/mp4","byteSize":456,"remotePayload":"limedia:video"},{"filename":"Voice.m4a","mimeType":"audio/mp4","byteSize":789,"remotePayload":"limedia:audio"},{"filename":"report.pdf","mimeType":"application/pdf","byteSize":345,"remotePayload":"limedia:file"}],"reactions":[{"emoji":"👍","senderID":"self","senderName":"You","isFromMe":true,"timestamp":1700000000}]}]
        """#
        let message = try #require(LinkedInNativeMapper.messages(json: json, account: account, conversation: chat).first)
        #expect(message.accountID == account.id && message.conversationID == chat.id)
        #expect(message.isOutgoing && message.senderName == "Анна")
        #expect(message.body == "Привет 👩‍💻\nhttps://example.com")
        #expect(abs(message.timestamp.timeIntervalSince1970 - 1700000000.123) < 0.001)
        #expect(message.replyToMessageID == "original" && message.replyToPreview == "Previous")
        #expect(message.attachments.count == 4 && message.attachments[1].mimeType == "video/mp4")
        #expect(message.reactions.first?.isFromMe == true)
        #expect(message.attachments.allSatisfy { $0.localPath == nil })
        let other = Conversation(accountID: account.id, providerID: .linkedin, remoteID: "li:other", title: "Other")
        #expect(throws: (any Error).self) { try LinkedInNativeMapper.messages(json: json, account: account, conversation: other) }
    }
    @Test("Group chats keep native web IDs, previews, avatars and account ownership")
    func conversationMapping() throws {
        let account = UUID()
        let json = #"[{"remoteID":"li:thread","title":"Team","isGroup":true,"unreadCount":1,"lastMessageTimestamp":1700000000,"lastMessagePreview":"Latest","avatarURL":"https://media.licdn.com/avatar"}]"#
        let chat = try #require(LinkedInNativeMapper.conversations(json: json, accountID: account).first)
        #expect(chat.accountID == account && chat.providerID == .linkedin && chat.isGroup)
        #expect(chat.remoteID == "li:thread" && chat.lastMessagePreview == "Latest")
        #expect(chat.avatarURL == "https://media.licdn.com/avatar")
    }

    @Test("LinkedIn receipt snapshots update acknowledged outgoing messages only")
    func receiptSnapshot() throws {
        let account = Account(providerID: .linkedin, displayName: "Work", accountIdentifier: "me")
        let chat = Conversation(accountID: account.id, providerID: .linkedin, remoteID: "li:thread", title: "Peer")
        let messages = [1_700_000_000.0, 1_700_000_020.0].enumerated().map { index, time in
            Message(conversationID: chat.id, accountID: account.id, providerID: .linkedin, remoteID: "m\(index)",
                    senderID: "self", senderName: "You", body: "Hello", timestamp: Date(timeIntervalSince1970: time), isOutgoing: true)
        }
        let updated = try LinkedInNativeMapper.applyingReadReceipts(json: #"{"readThrough":1700000010000,"messageIDs":[]}"#, to: messages)
        #expect(updated[0].deliveryStatus == .read)
        #expect(updated[1].deliveryStatus == .sent)
        let exact = try LinkedInNativeMapper.applyingReadReceipts(json: #"{"readThrough":0,"messageIDs":["m1"]}"#, to: messages)
        #expect(exact[0].deliveryStatus == .sent && exact[1].deliveryStatus == .read)
    }

}
