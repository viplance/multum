import Foundation
import Testing
@testable import MultumCore

@Suite("Message translation cache and edited source")
struct MessageTranslationPolicyTests {
    @Test func chatSourceNeverChangesToAnIndividualMessagesDetectedLanguage() {
        #expect(MessageTranslationPolicy.chatSourceLanguage(stored: "tr", detectedFromChat: "pl") == "tr")
        #expect(MessageTranslationPolicy.chatSourceLanguage(stored: "tr", detectedFromChat: "en") == "tr")
        #expect(MessageTranslationPolicy.chatSourceLanguage(stored: "auto", detectedFromChat: "tr") == "tr")
        #expect(MessageTranslationPolicy.chatSourceLanguage(stored: nil, detectedFromChat: "tr") == "tr")
        #expect(MessageTranslationPolicy.chatSourceLanguage(stored: nil, detectedFromChat: nil) == nil)
    }

    private func message(id: UUID = UUID(), body: String = "Merhaba") -> Message {
        Message(id: id, conversationID: UUID(), accountID: UUID(), providerID: .whatsapp,
            remoteID: "message", senderID: "peer", senderName: "Peer", body: body)
    }

    @Test func neverDisplaysAnotherTargetLanguage() {
        let cached = message().updatingTranslation("Hello", language: "en")
        #expect(MessageTranslationPolicy.cachedTranslation(for: cached, targetLanguage: "ru") == nil)
        #expect(MessageTranslationPolicy.needsTranslation(cached, targetLanguage: "ru"))
        #expect(MessageTranslationPolicy.cachedTranslation(for: cached, targetLanguage: "en") == "Hello")
        #expect(MessageTranslationPolicy.cachedTranslation(for: cached, targetLanguage: nil) == nil)
        #expect(!MessageTranslationPolicy.needsTranslation(cached, targetLanguage: "en"))
    }

    @Test func identicalOutputIsStillCompletedAndBlankBodiesAreSkipped() {
        let original = message(body: "Multum")
        let completed = original.updatingTranslation("Multum", language: "ru")
        #expect(!MessageTranslationPolicy.needsTranslation(completed, targetLanguage: "ru"))
        #expect(!MessageTranslationPolicy.needsTranslation(message(body: " \n "), targetLanguage: "ru"))
        #expect(MessageTranslationPolicy.needsTranslation(original.updatingTranslation(" \n", language: "ru"), targetLanguage: "ru"))
    }

    @Test func editedTextAndNewTargetCreateNewJobs() {
        let id = UUID()
        let first = MessageTranslationIdentity(message: message(id: id), targetLanguage: "ru")
        #expect(first != MessageTranslationIdentity(message: message(id: id, body: "Günaydın"), targetLanguage: "ru"))
        #expect(first != MessageTranslationIdentity(message: message(id: id), targetLanguage: "en"))
        #expect(first == MessageTranslationIdentity(message: message(id: id), targetLanguage: "ru"))
    }

    @Test func pendingTranslationCannotOverwriteAnEditedMessage() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let account = Account(providerID: .whatsapp, displayName: "Test", accountIdentifier: "test")
        let chat = Conversation(accountID: account.id, providerID: .whatsapp, remoteID: "chat", title: "Test")
        try await store.upsertAccount(account)
        try await store.upsertConversation(chat)
        let message = Message(conversationID: chat.id, accountID: account.id, providerID: .whatsapp,
            remoteID: "message", senderID: "peer", senderName: "Peer", body: "Günaydın")
        try await store.upsertMessages([message])
        try await store.updateMessageTranslation(id: message.id, translatedBody: "Привет", translatedLanguage: "ru", expectedBody: "Merhaba")
        #expect(try await store.fetchMessages(conversationID: chat.id).first?.translatedBody == nil)
        try await store.updateMessageTranslation(id: message.id, translatedBody: "Доброе утро", translatedLanguage: "ru", expectedBody: "Günaydın")
        #expect(try await store.fetchMessages(conversationID: chat.id).first?.translatedBody == "Доброе утро")
    }
}
