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

    @Test("Groups consecutive photo and video messages from same sender at same time")
    func groupsConsecutiveMedia() {
        let accID = UUID()
        let convID = UUID()
        let m1 = makeMediaMessage(accountID: accID, convID: convID, remoteID: "1", secondsOffset: 0, filename: "a.jpg", mimeType: "image/jpeg")
        let m2 = makeMediaMessage(accountID: accID, convID: convID, remoteID: "2", secondsOffset: 2, filename: "b.mp4", mimeType: "video/mp4")
        let m3 = makeMediaMessage(accountID: accID, convID: convID, remoteID: "3", secondsOffset: 4, body: "Trip photos", filename: "c.png", mimeType: "image/png")

        let groups = MediaGalleryGrouper.groupMessages([m1, m2, m3])
        #expect(groups.count == 1)
        #expect(groups[0].isGallery)
        #expect(groups[0].galleryItems.count == 3)
        #expect(groups[0].primaryMessage.body == "Trip photos")
    }

    @Test("Does not group across intervening text message or different senders or >60s gap")
    func splitsOnInterveningMessageOrSenderOrTime() {
        let accID = UUID()
        let convID = UUID()
        let m1 = makeMediaMessage(accountID: accID, convID: convID, remoteID: "1", secondsOffset: 0)
        let text = Message(
            conversationID: convID, accountID: accID, providerID: .telegram, remoteID: "t1",
            senderID: "u1", senderName: "Alice", body: "Look!", timestamp: Date(timeIntervalSince1970: 1_700_000_001), isOutgoing: false
        )
        let m2 = makeMediaMessage(accountID: accID, convID: convID, remoteID: "2", secondsOffset: 2)
        let m3 = makeMediaMessage(accountID: accID, convID: convID, remoteID: "3", senderID: "u2", senderName: "Bob", secondsOffset: 3)
        let m4 = makeMediaMessage(accountID: accID, convID: convID, remoteID: "4", senderID: "u2", senderName: "Bob", secondsOffset: 120)

        let groups = MediaGalleryGrouper.groupMessages([m1, text, m2, m3, m4])
        #expect(groups.count == 5)
        #expect(groups.allSatisfy { !$0.isGallery })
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
