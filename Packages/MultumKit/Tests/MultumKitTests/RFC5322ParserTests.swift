import Testing
import Foundation
@testable import MultumProviders

@Suite("RFC 5322 Email Parser")
struct RFC5322ParserTests {

    @Test("Parses unfolded headers, sender address, Message-ID, In-Reply-To, and References")
    func parseEnvelope() {
        let headers = """
        From: "Alice Example" <Alice@Example.COM>\r
        Subject: Re: Modular\r
         Architecture\r
        Message-ID: <reply-2@example.com>\r
        In-Reply-To: <root-1@example.com>\r
        References: <root-1@example.com>\r
        Date: Sat, 12 Dec 2026 12:30:00 +0000
        """
        let body = "Sounds great, let's proceed."

        let parsed = RFC5322Parser.parse(uid: "42", rawHeaders: headers, rawBody: body)
        #expect(parsed.uid == "42")
        #expect(parsed.senderAddress == "alice@example.com")
        #expect(parsed.senderName == "Alice Example")
        #expect(parsed.subject == "Re: Modular Architecture")
        #expect(parsed.messageID == "<reply-2@example.com>")
        #expect(parsed.inReplyTo == "<root-1@example.com>")
        #expect(parsed.references == ["<root-1@example.com>"])
        #expect(parsed.bodyText == "Sounds great, let's proceed.")
    }
}
