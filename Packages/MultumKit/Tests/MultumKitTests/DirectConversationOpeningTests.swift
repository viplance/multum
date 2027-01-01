import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

@Suite("Personal conversations from group participants")
struct DirectConversationOpeningTests {
    @Test("Every messenger with direct conversation opening can open a personal conversation")
    func allMessengers() async throws {
        let registry = ProviderRegistry()
        ProviderBootstrap.registerAll(into: registry)
        let openers = registry.allProviders()
            .filter { $0.descriptor.capabilities.contains(.groupChats) }
            .compactMap { $0 as? any DirectConversationOpening }
        #expect(openers.count == 10)
        for opener in openers {
            let account = Account(providerID: opener.descriptor.id, displayName: "Test", accountIdentifier: "self", isDemo: true)
            let participant = Message(conversationID: UUID(), accountID: account.id, providerID: account.providerID,
                                      remoteID: "message", senderID: "peer", senderName: "Participant", body: "Group message")
            if opener.descriptor.id == .slack || opener.descriptor.id == .discord {
                await #expect(throws: ProviderError.self) {
                    try await opener.openDirectConversation(account: account, participant: participant, credentials: .empty)
                }
                continue
            }
            let destination = try await opener.openDirectConversation(account: account, participant: participant, credentials: .empty)
            #expect(destination.accountID == account.id)
            #expect(destination.providerID == account.providerID)
            #expect(destination.title == "Participant")
            #expect(!destination.isGroup)
            #expect(!destination.remoteID.isEmpty)
            #expect(destination.lastMessagePreview.isEmpty)
        }
    }

    @Test("Telegram and WhatsApp use routable participant identities without sending")
    func nativeAddresses() async throws {
        for (provider, peer) in [(TelegramProvider() as any MessengerProvider, "tg-peer:123"),
                                 (WhatsAppProvider() as any MessengerProvider, "123@lid"),
                                 (WhatsAppProvider() as any MessengerProvider, "123@s.whatsapp.net")] {
            let account = Account(providerID: provider.descriptor.id, displayName: "Account", accountIdentifier: "self")
            let message = Message(conversationID: UUID(), accountID: account.id, providerID: account.providerID,
                                  remoteID: "m", senderID: peer, senderName: "Peer", body: "Group message")
            let opener = try #require(provider as? any DirectConversationOpening)
            let chat = try await opener.openDirectConversation(account: account, participant: message, credentials: .empty)
            #expect(chat.remoteID == peer)
        }
    }

    @Test("Teams creation accepts Location headers and rejects missing identities")
    func teamsThreadIdentity() throws {
        let expected = "19:one_two@unq.gbl.spaces"
        #expect(try TeamsChatServiceClient.createdThreadID(data: Data(),
            location: "/v1/threads/19%3Aone_two%40unq.gbl.spaces?view=msnp24Equivalent") == expected)
        #expect(try TeamsChatServiceClient.createdThreadID(data: Data(#"{"id":"19:real@thread.v2"}"#.utf8), location: nil) == "19:real@thread.v2")
        #expect(throws: ProviderError.self) { try TeamsChatServiceClient.createdThreadID(data: Data(), location: nil) }
    }

    @Test("Opening preserves account isolation and reuses the server thread")
    func persistedIdentity() async throws {
        let store = try SQLiteStore()
        let first = Account(providerID: .telegram, displayName: "First", accountIdentifier: "first")
        let second = Account(providerID: .telegram, displayName: "Second", accountIdentifier: "second")
        for account in [first, second] {
            try await store.upsertAccount(account)
            for _ in 0..<2 {
                let participant = Message(conversationID: UUID(), accountID: account.id, providerID: .telegram,
                    remoteID: "group-message", senderID: "tg-peer:123", senderName: "Peer", body: "Group message")
                let conversation = try await TelegramProvider().openDirectConversation(account: account, participant: participant, credentials: .empty)
                try await store.upsertConversation(conversation)
            }
            let saved = try await store.fetchConversations(accountID: account.id, directParticipantID: "tg-peer:123")
            #expect(saved.count == 1)
        }
        let conversations = try await store.fetchConversations()
        #expect(conversations.count == 2)
        #expect(Set(conversations.map(\.accountID)).count == 2)
    }
}
