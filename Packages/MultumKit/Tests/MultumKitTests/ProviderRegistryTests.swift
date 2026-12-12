import Testing
import Foundation
@testable import MultumCore
@testable import MultumProviders

private extension ProviderID {
    static let slackMock = ProviderID(rawValue: "slack_mock")
}

private struct MockSlackProvider: MessengerProvider {
    let descriptor = ProviderDescriptor(
        id: .slackMock,
        displayName: "Slack",
        shortName: "SL",
        brandColorHex: "#4A154B",
        sfSymbolName: "number.square.fill",
        authStrategy: .oauthPKCE,
        authFields: [],
        capabilities: [.directMessages, .groupChats, .audioCalls, .videoCalls]
    )

    func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        AuthResult(isAuthenticated: true, accountIdentifier: account.accountIdentifier)
    }
    func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] { [] }
    func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] { [] }
    func sendMessage(account: Account, conversation: Conversation, body: String, replyTo: Message?, subject: String?, credentials: AccountCredentials) async throws -> Message {
        Message(conversationID: conversation.id, accountID: account.id, providerID: .slackMock, remoteID: "1", senderID: "me", senderName: "You", body: body, isOutgoing: true)
    }
    func initiateCall(account: Account, conversation: Conversation, mediaKind: CallMediaKind, credentials: AccountCredentials) async throws -> CallSession {
        CallSession(accountID: account.id, providerID: .slackMock, conversationID: conversation.id, peerName: conversation.title, mediaKind: mediaKind)
    }
    func disconnect(account: Account) async {}
}

@Suite("Provider Registry & Modular Extensibility")
struct ProviderRegistryTests {

    @Test("Registers all 8 built-in providers and supports adding Slack cleanly")
    func bootstrapAndExtensibility() {
        let registry = ProviderRegistry()
        ProviderBootstrap.registerAll(into: registry)

        let expected: [ProviderID] = [.email, .telegram, .whatsapp, .facebook, .linkedin, .teams, .zoom, .googleChat]
        for id in expected {
            #expect(registry.provider(for: id) != nil)
        }
        #expect(registry.allDescriptors().count == 8)

        // Plug in Slack without modifying MultumCore
        registry.register(MockSlackProvider())
        #expect(registry.allDescriptors().count == 9)
        #expect(registry.descriptor(for: .slackMock)?.displayName == "Slack")
    }

    @Test("All 8 built-in providers expose tailored account label and identifier prompts")
    func serviceSpecificIdentityPrompts() {
        let registry = ProviderRegistry()
        ProviderBootstrap.registerAll(into: registry)

        let descriptors = registry.allDescriptors()
        for desc in descriptors {
            #expect(desc.accountLabelPlaceholder != "Account Label")
            #expect(desc.identifierFieldLabel != "Account Identifier")
            let hasPrimary = desc.authFields.contains { $0.isPrimaryIdentifier }
            #expect(hasPrimary)
        }

        let uniqueIdentifierLabels = Set(descriptors.map(\.identifierFieldLabel))
        #expect(uniqueIdentifierLabels.count == 8)

        #expect(registry.descriptor(for: .email)?.identifierRequired == true)
        let autoDetectedProviders: [ProviderID] = [
            .telegram, .whatsapp, .facebook, .linkedin, .teams, .zoom, .googleChat
        ]
        for providerID in autoDetectedProviders {
            #expect(registry.descriptor(for: providerID)?.identifierRequired == false)
        }
    }
}
