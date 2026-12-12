import Testing
import Foundation
@testable import MultumCore

@Suite("Local Intelligence & Notification Gating")
struct LocalIntelligenceTests {

    @Test("Generates on-device summary and smart replies")
    func localSummary() async {
        let engine = LocalIntelligenceEngine()
        let convID = UUID()
        let accID = UUID()
        let msgs = [
            Message(conversationID: convID, accountID: accID, providerID: .teams, remoteID: "1", senderID: "p1", senderName: "Priya", body: "Can we review the release checklist today?"),
            Message(conversationID: convID, accountID: accID, providerID: .teams, remoteID: "2", senderID: "p2", senderName: "Liam", body: "Yes, let's sync on a quick call at 4pm.")
        ]

        let summary = await engine.summarize(messages: msgs, conversationTitle: "Platform Standup")
        #expect(!summary.summaryText.isEmpty)
        #expect(summary.suggestedReplies.count == 3)
        #expect(!summary.engineLabel.isEmpty)
    }

    @Test("Suppresses notifications when account notificationsEnabled is false")
    func notificationToggleGating() async {
        let coordinator = NotificationCoordinator(allowSystemCenter: false)
        let mutedAccount = Account(providerID: .whatsapp, displayName: "WhatsApp Work", accountIdentifier: "+1999", notificationsEnabled: false)
        let activeAccount = Account(providerID: .whatsapp, displayName: "WhatsApp Personal", accountIdentifier: "+1888", notificationsEnabled: true)

        let mutedConv = Conversation(accountID: mutedAccount.id, providerID: .whatsapp, remoteID: "c1", title: "Ops")
        let activeConv = Conversation(accountID: activeAccount.id, providerID: .whatsapp, remoteID: "c2", title: "Sofia")

        let m1 = Message(conversationID: mutedConv.id, accountID: mutedAccount.id, providerID: .whatsapp, remoteID: "m1", senderID: "ops", senderName: "Ops", body: "Ping")
        let m2 = Message(conversationID: activeConv.id, accountID: activeAccount.id, providerID: .whatsapp, remoteID: "m2", senderID: "sofia", senderName: "Sofia", body: "Hey!")

        let r1 = await coordinator.notifyIfAllowed(account: mutedAccount, conversation: mutedConv, message: m1, providerName: "WhatsApp")
        let r2 = await coordinator.notifyIfAllowed(account: activeAccount, conversation: activeConv, message: m2, providerName: "WhatsApp")

        #expect(r1.delivered == false)
        #expect(r2.delivered == true)
        #expect(await coordinator.suppressedCount == 1)
        #expect(await coordinator.deliveredCount == 1)
    }
}
