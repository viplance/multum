import Testing
import Foundation
@testable import MultumCore

@Suite("Email Sender Grouping & Reply Threading")
struct EmailThreadingTests {

    @Test("Groups sender addresses canonically")
    func canonicalSenderGrouping() {
        #expect(EmailThreadingEngine.canonicalSenderKey(from: "Elena Vance <Elena.Vance@Acme.IO>") == "elena.vance@acme.io")
        #expect(EmailThreadingEngine.canonicalSenderKey(from: "  bob@example.com ") == "bob@example.com")
        #expect(EmailThreadingEngine.displayName(from: "\"Elena Vance\" <elena@acme.io>") == "Elena Vance")
    }

    @Test("Links reply chain by Message-ID, In-Reply-To, and References")
    func replyChainLinking() {
        let convID = UUID()
        let accID = UUID()
        let t0 = Date(timeIntervalSince1970: 1000)

        let m1 = Message(
            conversationID: convID, accountID: accID, providerID: .email, remoteID: "1",
            senderID: "elena@acme.io", senderName: "Elena", senderAddress: "elena@acme.io",
            body: "Initial question", subject: "Q4 Plan", timestamp: t0, isOutgoing: false,
            emailMessageID: "<1@acme.io>"
        )
        let m2 = Message(
            conversationID: convID, accountID: accID, providerID: .email, remoteID: "2",
            senderID: "me@multum.app", senderName: "You", senderAddress: "elena@acme.io",
            body: "First reply", subject: "Re: Q4 Plan", timestamp: t0.addingTimeInterval(60), isOutgoing: true,
            emailMessageID: "<2@multum.app>", inReplyToHeader: "<1@acme.io>", referencesHeader: ["<1@acme.io>"]
        )
        let m3 = Message(
            conversationID: convID, accountID: accID, providerID: .email, remoteID: "3",
            senderID: "elena@acme.io", senderName: "Elena", senderAddress: "elena@acme.io",
            body: "Follow up reply", subject: "Re: Q4 Plan", timestamp: t0.addingTimeInterval(120), isOutgoing: false,
            emailMessageID: "<3@acme.io>", inReplyToHeader: "<2@multum.app>", referencesHeader: ["<1@acme.io>", "<2@multum.app>"]
        )
        let m4 = Message(
            conversationID: convID, accountID: accID, providerID: .email, remoteID: "4",
            senderID: "elena@acme.io", senderName: "Elena", senderAddress: "elena@acme.io",
            body: "Unrelated topic", subject: "Coffee tomorrow", timestamp: t0.addingTimeInterval(90), isOutgoing: false,
            emailMessageID: "<4@acme.io>"
        )

        let threads = EmailThreadingEngine.buildThreads(from: [m1, m2, m3, m4])
        #expect(threads.count == 2)
        #expect(threads[0].subject == "Q4 Plan")
        #expect(threads[0].nodes.count == 3)
        #expect(threads[0].nodes[0].replyDepth == 0)
        #expect(threads[0].nodes[1].replyDepth == 1)
        #expect(threads[0].nodes[2].replyDepth == 2)
        #expect(threads[1].subject == "Coffee tomorrow")
        #expect(threads[1].nodes.count == 1)
    }
}
