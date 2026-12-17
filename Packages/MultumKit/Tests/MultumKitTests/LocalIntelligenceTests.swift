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

    private func text(_ body: String, at timestamp: Date = Date(), outgoing: Bool = false) -> Message {
        Message(conversationID: UUID(), accountID: UUID(), providerID: .telegram,
                remoteID: UUID().uuidString, senderID: "peer", senderName: "English Display Name",
                body: body, timestamp: timestamp, isOutgoing: outgoing)
    }

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }

    @Test("Replies use incoming chat language, independently of sender names and outgoing English")
    func localizedReplies() async {
        let engine = LocalIntelligenceEngine(useFoundationModels: false)
        let russian = [
            text("Привет! Давай завтра встретимся и обсудим наши планы на следующую неделю. Во сколько тебе удобно?"),
            text("Sure, I will get back to you with the details shortly.", outgoing: true)
        ]
        #expect(await engine.conversationLanguage(for: russian) == "ru")
        #expect(await engine.quickReplies(for: russian) == ["Понял, спасибо!", "Хорошо.", "Вернусь с ответом."])
        let turkish = [text("Merhaba, yarın toplantıya katılabilir misin? Projenin ayrıntılarını birlikte konuşmak istiyorum.")]
        #expect(await engine.conversationLanguage(for: turkish) == "tr")
        #expect(await engine.quickReplies(for: turkish) == ["Bir kontrol edeyim.", "Açıklar mısın?", "Bunu konuşalım."])
        let english = [text("Could you please confirm whether you can attend our meeting tomorrow afternoon?")]
        #expect(await engine.quickReplies(for: english) == ["Let me check.", "Could you clarify?", "Let's discuss it."])
        #expect(await engine.quickReplies(for: [text("[Photo]")]).isEmpty)
    }

    @Test("Summary uses today after 6am and the preceding 24 hours before 6am in local time")
    func summaryTimeWindow() {
        let noon = date("2026-12-17T12:00:00Z")
        #expect(ChatIntelligenceContext.summaryInterval(now: noon, calendar: utc).start == date("2026-12-17T00:00:00Z"))
        let early = date("2026-12-17T05:59:59Z")
        #expect(ChatIntelligenceContext.summaryInterval(now: early, calendar: utc).start == early.addingTimeInterval(-86400))
        let morning = date("2026-12-17T06:00:00Z")
        #expect(ChatIntelligenceContext.summaryInterval(now: morning, calendar: utc).start == date("2026-12-17T00:00:00Z"))
        var local = utc
        local.timeZone = TimeZone(secondsFromGMT: 3 * 3600)!
        #expect(ChatIntelligenceContext.summaryInterval(now: noon, calendar: local).start == date("2026-12-16T21:00:00Z"))
    }

    @Test("Summary selects only period text and includes important messages before the last 15")
    func summaryContent() async {
        let engine = LocalIntelligenceEngine(useFoundationModels: false)
        let now = date("2026-12-17T12:00:00Z")
        var messages = [
            text("This obsolete discussion must not appear.", at: date("2026-12-16T23:59:59Z")),
            text("The release is scheduled for Friday and the client approved the final budget.", at: date("2026-12-17T01:00:00Z")),
            text("[Photo]", at: now), text("Incoming video call", at: now),
            text("Future information must not appear.", at: now.addingTimeInterval(1))
        ]
        messages += (0..<20).map { text("OK", at: now.addingTimeInterval(Double($0 - 21))) }
        let summary = await engine.summarize(messages: messages, conversationTitle: "Project", now: now, calendar: utc)
        #expect(summary.summaryText.contains("release is scheduled for Friday"))
        #expect(!summary.summaryText.contains("obsolete"))
        #expect(!summary.summaryText.contains("Future"))
        #expect(!summary.summaryText.contains("Incoming video call"))
        #expect(!summary.summaryText.contains("recent messages"))
        #expect(!summary.summaryText.contains("Key topics"))
        #expect(summary.summaryText.count <= 421)
        let empty = await engine.summarize(messages: [messages[0]], conversationTitle: "Old", now: now, calendar: utc)
        #expect(empty.summaryText == "No text messages in this period.")
        let boundary = text("Included at the boundary", at: now.addingTimeInterval(-86400))
        let early = date("2026-12-17T04:00:00Z")
        let inputs = [text("included", at: early.addingTimeInterval(-86400)), text("excluded", at: early.addingTimeInterval(-86401))]
        #expect(ChatIntelligenceContext.summaryMessages(inputs, now: early, calendar: utc).map(\.body) == ["included"])
        #expect(ChatIntelligenceContext.summaryMessages([boundary], now: now, calendar: utc).isEmpty)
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
