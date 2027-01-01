import Foundation
import Testing
@testable import MultumCore

@Suite("MediaGalleryGrouper")
struct MediaGalleryGrouperTests {
    private func makeMediaMessage(
        accountID: UUID,
        convID: UUID,
        remoteID: String,
        senderID: String = "u1",
        senderName: String = "Alice",
        isOutgoing: Bool = false,
        secondsOffset: TimeInterval,
        body: String = "",
        filename: String = "photo.jpg",
        mimeType: String = "image/jpeg"
    ) -> Message {
        Message(
            conversationID: convID,
            accountID: accountID,
            providerID: .telegram,
            remoteID: remoteID,
            senderID: senderID,
            senderName: senderName,
            body: body,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000 + secondsOffset),
            isOutgoing: isOutgoing,
            attachments: [
                MessageAttachment(filename: filename, mimeType: mimeType, byteSize: 1234)
            ]
        )
    }

    @Test("Groups consecutive uncaptioned photo and video messages from same sender at same time")
    func groupsConsecutiveMedia() {
        let accID = UUID()
        let convID = UUID()
        let m1 = makeMediaMessage(accountID: accID, convID: convID, remoteID: "1", secondsOffset: 0, filename: "a.jpg", mimeType: "image/jpeg")
        let m2 = makeMediaMessage(accountID: accID, convID: convID, remoteID: "2", secondsOffset: 2, filename: "b.mp4", mimeType: "video/mp4")
        let m3 = makeMediaMessage(accountID: accID, convID: convID, remoteID: "3", secondsOffset: 4, filename: "c.png", mimeType: "image/png")

        let groups = MediaGalleryGrouper.groupMessages([m1, m2, m3])
        #expect(groups.count == 1)
        #expect(groups[0].isGallery)
        #expect(groups[0].galleryItems.count == 3)
        #expect(groups[0].primaryMessage.body.isEmpty)
    }

    @Test("Does not group across another sender’s text message, different senders, or >5 minute gap")
    func splitsOnInterveningMessageOrSenderOrTime() {
        let accID = UUID()
        let convID = UUID()
        let m1 = makeMediaMessage(accountID: accID, convID: convID, remoteID: "1", secondsOffset: 0)
        let text = Message(
            conversationID: convID, accountID: accID, providerID: .telegram, remoteID: "t1",
            senderID: "u2", senderName: "Bob", body: "Look!", timestamp: Date(timeIntervalSince1970: 1_700_000_001), isOutgoing: false
        )
        let m2 = makeMediaMessage(accountID: accID, convID: convID, remoteID: "2", secondsOffset: 2)
        let m3 = makeMediaMessage(accountID: accID, convID: convID, remoteID: "3", senderID: "u2", senderName: "Bob", secondsOffset: 3)
        let m4 = makeMediaMessage(accountID: accID, convID: convID, remoteID: "4", senderID: "u2", senderName: "Bob", secondsOffset: 304)

        let groups = MediaGalleryGrouper.groupMessages([m1, text, m2, m3, m4])
        #expect(groups.count == 5)
        #expect(groups.allSatisfy { !$0.isGallery })
    }

    @Test("Telegram photo/video sequence with a 65-second gap forms one gallery")
    func groupsTelegramSequence() {
        let account = UUID(), conversation = UUID()
        let messages = [0.0, 22.0, 87.0, 87.0, 87.0].enumerated().map { index, offset in
            makeMediaMessage(accountID: account, convID: conversation, remoteID: String(index),
                             secondsOffset: offset, filename: index == 1 ? "clip.mp4" : "Photo.jpg",
                             mimeType: index == 1 ? "video/mp4" : "image/jpeg")
        }
        let groups = MediaGalleryGrouper.groupMessages(messages)
        #expect(groups.count == 1)
        #expect(groups[0].isGallery)
        #expect(groups[0].galleryItems.count == 5)
    }

    @Test("Captioned media stays separate from uncaptioned galleries")
    func separatesCaptionedMedia() {
        let account = UUID(), conversation = UUID()
        let photo = makeMediaMessage(accountID: account, convID: conversation, remoteID: "1", secondsOffset: 0, body: "First caption")
        let video = makeMediaMessage(accountID: account, convID: conversation, remoteID: "2", secondsOffset: 180, body: "Video caption", filename: "clip.mp4", mimeType: "video/mp4")
        let last = makeMediaMessage(accountID: account, convID: conversation, remoteID: "3", secondsOffset: 300, body: "Last caption")
        let outside = makeMediaMessage(accountID: account, convID: conversation, remoteID: "4", secondsOffset: 301)
        let groups = MediaGalleryGrouper.groupMessages([photo, video, last, outside])
        #expect(groups.count == 4)
        #expect(groups.allSatisfy { !$0.isGallery })
        #expect(groups[0].primaryMessage.body == "First caption")
        #expect(groups[1].primaryMessage.body == "Video caption")
        #expect(groups[2].primaryMessage.body == "Last caption")
        #expect(groups[3].messages.map(\.id) == [outside.id])
    }

    @Test("Same author text between media splits the gallery and stays separate")
    func preservesInterveningAndTrailingText() {
        let account = UUID(), conversation = UUID()
        let photo = makeMediaMessage(accountID: account, convID: conversation, remoteID: "1", secondsOffset: 0)
        let text = Message(conversationID: conversation, accountID: account, providerID: .telegram,
                           remoteID: "text", senderID: "u1", senderName: "Alice", body: "Details",
                           timestamp: photo.timestamp.addingTimeInterval(30), isOutgoing: false)
        let video = makeMediaMessage(accountID: account, convID: conversation, remoteID: "2", secondsOffset: 100,
                                     filename: "clip.mp4", mimeType: "video/mp4")
        let trailing = Message(conversationID: conversation, accountID: account, providerID: .telegram,
                               remoteID: "trailing", senderID: "u1", senderName: "Alice", body: "Afterward",
                               timestamp: photo.timestamp.addingTimeInterval(110), isOutgoing: false)
        let groups = MediaGalleryGrouper.groupMessages([photo, text, video, trailing])
        #expect(groups.count == 4)
        #expect(groups.allSatisfy { !$0.isGallery })
        #expect(groups[0].messages.map(\.id) == [photo.id])
        #expect(groups[1].messages.map(\.id) == [text.id])
        #expect(groups[2].messages.map(\.id) == [video.id])
        #expect(groups[3].messages.map(\.id) == [trailing.id])
    }

    @Test("Different sender IDs with identical names never merge, nor do different conversations")
    func respectsSenderAndConversationIdentity() {
        let account = UUID(), conversation = UUID()
        let first = makeMediaMessage(accountID: account, convID: conversation, remoteID: "1", secondsOffset: 0)
        let otherSender = makeMediaMessage(accountID: account, convID: conversation, remoteID: "2", senderID: "u2", secondsOffset: 1)
        let otherChat = makeMediaMessage(accountID: account, convID: UUID(), remoteID: "3", secondsOffset: 2)
        #expect(!MediaGalleryGrouper.canGroup(first, with: otherSender))
        #expect(!MediaGalleryGrouper.canGroup(first, with: otherChat))
        #expect(MediaGalleryGrouper.groupMessages([first, otherSender, first]).count == 3)
    }

    @Test("Responsive layout adjusts columns, tile size, and max visible count to chat width")
    func responsiveLayoutScalesWithChatWidth() {
        let narrow = MediaGalleryLayout(itemCount: 10, chatWidth: 360)
        let medium = MediaGalleryLayout(itemCount: 10, chatWidth: 560)
        let wide = MediaGalleryLayout(itemCount: 10, chatWidth: 820)
        let expanded = MediaGalleryLayout(itemCount: 10, chatWidth: 360, isExpanded: true)

        #expect(narrow.columns == 2)
        #expect(narrow.maxVisibleCount == 4)
        #expect(medium.columns == 3)
        #expect(medium.maxVisibleCount == 6)
        #expect(wide.columns == 4)
        #expect(wide.maxVisibleCount == 9)
        #expect(wide.galleryWidth > narrow.galleryWidth)
        #expect(expanded.maxVisibleCount == 10)
    }
}
