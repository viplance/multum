import Foundation
import Testing
@testable import MultumCore

@Suite("ChatSearchMatcher")
struct ChatSearchMatcherTests {
    @Test("Matches Latin transliteration against Cyrillic chat titles")
    func latinTransliterationMatchesCyrillic() {
        let matcher = ChatSearchMatcher(query: "step", preferredLanguages: ["en", "ru"])
        #expect(matcher.matches("Святослав Степанов"))
        #expect(matcher.matches("Степан"))
        #expect(!matcher.matches("Анна Шерко"))
    }

    @Test("Matches wrong keyboard layout QWERTY <-> ЙЦУКЕН")
    func wrongKeyboardLayoutMatches() {
        let latinMistyped = ChatSearchMatcher(query: "cntg", preferredLanguages: ["en", "ru"])
        #expect(latinMistyped.matches("Святослав Степанов"))

        let cyrillicMistyped = ChatSearchMatcher(query: "ыеуз", preferredLanguages: ["en", "ru"])
        #expect(cyrillicMistyped.matches("Stepanov"))
    }

    @Test("Matches Cyrillic query against Latin chat titles")
    func cyrillicQueryMatchesLatin() {
        let matcher = ChatSearchMatcher(query: "степ", preferredLanguages: ["ru", "en"])
        #expect(matcher.matches("Sviatoslav Stepanov"))
    }

    @Test("Tolerates single-character typos on words of length >= 4")
    func typoTolerance() {
        let transposed = ChatSearchMatcher(query: "stpe", preferredLanguages: ["en"])
        #expect(transposed.matches("Stepanov"))

        let extraChar = ChatSearchMatcher(query: "steap", preferredLanguages: ["en"])
        #expect(extraChar.matches("Stepanov"))
    }

    @Test("FTS5 search matches expanded transliteration and layout queries")
    func ftsExpandedQueries() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let acc = Account(providerID: .telegram, displayName: "TG", accountIdentifier: "me")
        try await store.upsertAccount(acc)
        let conv = Conversation(accountID: acc.id, providerID: .telegram, remoteID: "c1", title: "Святослав Степанов")
        try await store.upsertConversation(conv)
        let msg = Message(
            conversationID: conv.id, accountID: acc.id, providerID: .telegram, remoteID: "m1",
            senderID: "u1", senderName: "Святослав", body: "Привет, Степан на связи", timestamp: Date(), isOutgoing: false
        )
        try await store.upsertMessages([msg])

        let byLayout = try await store.searchConversationIDs(queries: ChatSearchMatcher(query: "cntg").expandedQueries)
        #expect(byLayout.contains(conv.id))

        let byTranslit = try await store.searchConversationIDs(queries: ChatSearchMatcher(query: "step").expandedQueries)
        #expect(byTranslit.contains(conv.id))
    }
}
