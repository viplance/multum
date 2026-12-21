import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

@Suite("Round video attachments")
struct RoundVideoTests {
    @Test("Legacy attachments stay ordinary videos; round metadata survives caching and encoding")
    func attachmentCompatibility() throws {
        let legacy = try JSONDecoder().decode(MessageAttachment.self, from: Data(#"{"filename":"square.mp4","mimeType":"video/mp4"}"#.utf8))
        #expect(!legacy.isRoundVideo)
        let round = MessageAttachment(filename: "video.mp4", mimeType: "video/mp4", isRoundVideo: true)
        let downloaded = round.updatingLocalPath("/tmp/round.mp4")
        #expect(downloaded.id == round.id)
        #expect(downloaded.isRoundVideo)
        #expect(try JSONDecoder().decode(MessageAttachment.self, from: JSONEncoder().encode(downloaded)).isRoundVideo)
    }

    @Test("Native Telegram payload carries round presentation into the shared model")
    func bridgeMapping() {
        let account = UUID(), conversation = UUID()
        let json = #"[{"remoteID":"tg-123","conversationRemoteID":"tg-peer:42","senderID":"tg-peer:42","body":"","attachments":[{"filename":"video.mp4","mimeType":"video/mp4","isRoundVideo":true}]}]"#
        let payloads = NativePayloadDecoder.decodeMessages(json: json)
        let messages = NativeProtocolMapper.toMessages(payloads, accountID: account, conversationID: conversation, providerID: .telegram)
        #expect(messages.count == 1)
        #expect(messages.first?.attachments.first?.isRoundVideo == true)
    }

    @Test("Round messages remain individual circles instead of becoming a rectangular media gallery")
    func galleryExclusion() {
        let round = MessageAttachment(filename: "video.mp4", mimeType: "video/mp4", isRoundVideo: true)
        let regular = MessageAttachment(filename: "square.mp4", mimeType: "video/mp4")
        #expect(!MediaGalleryGrouper.isPhotoOrVideo(round))
        #expect(MediaGalleryGrouper.isPhotoOrVideo(regular))
        #expect(MediaGalleryGrouper.isVideo(round))
        let account = UUID(), conversation = UUID()
        let messages = [round, round].enumerated().map { index, attachment in
            Message(conversationID: conversation, accountID: account, providerID: .telegram,
                remoteID: "tg-\(index)", senderID: "peer", senderName: "Peer", body: "", attachments: [attachment])
        }
        let groups = MediaGalleryGrouper.groupMessages(messages)
        #expect(groups.count == 2)
        #expect(groups.allSatisfy { !$0.isGallery })
    }

    @Test("SQLite preserves round metadata while a video is downloaded or refreshed")
    func storage() async throws {
        let store = try SQLiteStore()
        let account = Account(providerID: .telegram, displayName: "Telegram", accountIdentifier: "me")
        let conversation = Conversation(accountID: account.id, providerID: .telegram, remoteID: "tg-peer:42", title: "Peer")
        try await store.upsertAccount(account)
        try await store.upsertConversation(conversation)
        let attachment = MessageAttachment(filename: "video.mp4", mimeType: "video/mp4", remotePayload: "video", isRoundVideo: true)
        let message = Message(conversationID: conversation.id, accountID: account.id, providerID: .telegram,
            remoteID: "tg-123", senderID: "peer", senderName: "Peer", body: "", attachments: [attachment])
        try await store.upsertMessages([message])
        let loaded = try #require(await store.fetchMessages(conversationID: conversation.id).first)
        #expect(loaded.attachments.first?.isRoundVideo == true)
        try await store.updateMessageAttachments(messageID: loaded.id, attachments: [attachment.updatingLocalPath("/tmp/video.mp4")])
        #expect(try await store.fetchMessages(conversationID: conversation.id).first?.attachments.first?.isRoundVideo == true)
    }
}
