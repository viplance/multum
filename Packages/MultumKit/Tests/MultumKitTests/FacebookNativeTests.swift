import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

@Suite("Facebook native protocol integration")
struct FacebookNativeTests {
    @Test("Web sign-in uses a native transport and exposes an optional secret recovery PIN")
    func transportAndPIN() {
        let provider = FacebookProvider()
        #expect(provider is any LocalClientProvider)
        let pin = provider.descriptor.authFields.first { $0.key == "messengerPIN" }
        #expect(pin?.isSecret == true)
        #expect(pin?.isRequired == false)
        #expect(provider.descriptor.webLoginURL?.host == "www.facebook.com")
    }

    @Test("Unimplemented attachment uploads fail instead of pretending to send")
    func attachmentUploadIsExplicit() async throws {
        let account = Account(providerID: .facebook, displayName: "Personal", accountIdentifier: "me")
        let conversation = Conversation(accountID: account.id, providerID: .facebook, remoteID: "fb:999", title: "Peer")
        do {
            _ = try await FacebookProvider().sendAttachment(account: account, conversation: conversation,
                fileURL: URL(fileURLWithPath: "/tmp/photo.png"), caption: "", replyTo: nil, subject: nil, credentials: .empty)
            Issue.record("Unimplemented upload was reported as sent")
        } catch ProviderError.unsupportedCapability { }
    }

    @Test("Native conversation IDs preserve existing web history and account isolation")
    func conversationIdentity() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let account = Account(providerID: .facebook, displayName: "Personal", accountIdentifier: "me")
        try await store.upsertAccount(account)
        let original = Conversation(accountID: account.id, providerID: .facebook, remoteID: "fb:999", title: "Peer")
        try await store.upsertConversation(original)
        let json = #"[{"remoteID":"fb:999","title":"Peer","isGroup":false,"unreadCount":2,"lastMessageTimestamp":1700000000,"lastMessagePreview":"Native preview","avatarURL":"https://example.fbcdn.net/photo"}]"#
        let parsed = try FacebookNativeMapper.conversations(json: json, accountID: account.id)
        try await store.upsertConversation(try #require(parsed.first))
        let persisted = try await store.fetchConversations(accountID: account.id)
        #expect(persisted.count == 1)
        #expect(persisted.first?.id == original.id)
        #expect(persisted.first?.lastMessagePreview == "Native preview")
        #expect(persisted.first?.unreadCount == 2)
    }

    @Test("Native payloads keep media viewers and reject messages from another conversation")
    func messageMapping() throws {
        let account = Account(providerID: .facebook, displayName: "Personal", accountIdentifier: "me")
        let conversation = Conversation(accountID: account.id, providerID: .facebook, remoteID: "fb:999", title: "Peer")
        let json = #"[{"remoteID":"native-message","conversationRemoteID":"fb:999","senderID":"123","senderName":"Peer","body":"Caption","timestamp":1700000000,"isOutgoing":false,"deliveryStatus":"read","attachments":[{"filename":"Video.mp4","mimeType":"video/mp4","byteSize":1024,"remotePayload":"fbmedia:opaque-reference"}]},{"remoteID":"other","conversationRemoteID":"fb:888","body":"Other chat"}]"#
        let messages = try FacebookNativeMapper.messages(json: json, account: account, conversation: conversation)
        #expect(messages.count == 1)
        #expect(messages.first?.conversationID == conversation.id)
        #expect(messages.first?.accountID == account.id)
        #expect(messages.first?.remoteID == "native-message")
        #expect(messages.first?.attachments.first?.mimeType == "video/mp4")
        #expect(messages.first?.attachments.first?.remotePayload == "fbmedia:opaque-reference")
    }
}
