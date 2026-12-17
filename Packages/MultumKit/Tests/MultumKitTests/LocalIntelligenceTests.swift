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

    @Test("Long English history does not override recent Russian chat messages")
    func recentChatLanguageWinsOverLongMessages() async {
        let engine = LocalIntelligenceEngine(useFoundationModels: false)
        let start = Date()
        let longEnglish = String(repeating: "Please review the technical documentation and confirm the implementation details. ", count: 40)
        var messages = (0..<6).map { text(longEnglish, at: start.addingTimeInterval(Double($0))) }
        messages.append(text("Привет! Давай завтра встретимся и спокойно обсудим наши планы на следующую неделю.", at: start.addingTimeInterval(6)))
        messages.append(text("Хорошо, договорились. Вечером напишу подробнее, когда освобожусь после работы.", at: start.addingTimeInterval(7)))
        #expect(await engine.conversationLanguage(for: messages) == "ru")
        #expect(await engine.quickReplies(for: messages) == ["Понял, спасибо!", "Хорошо.", "Вернусь с ответом."])
        messages.append(text("Please send me the final document so I can review all the details tomorrow.", at: start.addingTimeInterval(8)))
        messages.append(text("Thank you for the update, I will discuss the implementation with the team.", at: start.addingTimeInterval(9)))
        #expect(await engine.conversationLanguage(for: messages) == "en")
    }

    @Test("Links, quoted English and pasted code do not change Russian suggestion language")
    func ignoresNonConversationalLanguage() async {
        let engine = LocalIntelligenceEngine(useFoundationModels: false)
        let message = text("""
        Давай завтра обсудим эту ссылку, мне интересно твоё мнение об этом предложении.
        https://example.com/english-documentation-implementation-technical-details
        > Please review the documentation and confirm the implementation details.
        ```swift
        let message = "Please review this implementation before the release"
        ```
        """)
        #expect(await engine.conversationLanguage(for: [message]) == "ru")
        #expect(await engine.quickReplies(for: [message]) == ["Понял, спасибо!", "Хорошо.", "Вернусь с ответом."])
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
        #expect(summary.summaryText.count <= 2400)
        let empty = await engine.summarize(messages: [messages[0]], conversationTitle: "Old", now: now, calendar: utc)
        #expect(empty.summaryText == "No text messages in this period.")
        let boundary = text("Included at the boundary", at: now.addingTimeInterval(-86400))
        let early = date("2026-12-17T04:00:00Z")
        let inputs = [text("included", at: early.addingTimeInterval(-86400)), text("excluded", at: early.addingTimeInterval(-86401))]
        #expect(ChatIntelligenceContext.summaryMessages(inputs, now: early, calendar: utc).map(\.body) == ["included"])
        #expect(ChatIntelligenceContext.summaryMessages([boundary], now: now, calendar: utc).isEmpty)
    }

    @Test("Summary represents every substantive participant instead of selecting only the user's final message")
    func balancedMultiParticipantSummary() async {
        let engine = LocalIntelligenceEngine(useFoundationModels: false)
        let now = date("2026-12-17T18:00:00Z")
        let conversation = UUID(), account = UUID()
        func message(_ id: String, _ sender: String, _ body: String, _ offset: TimeInterval, outgoing: Bool = false) -> Message {
            Message(conversationID: conversation, accountID: account, providerID: .telegram,
                    remoteID: id, senderID: sender, senderName: sender, body: body,
                    timestamp: now.addingTimeInterval(offset), isOutgoing: outgoing)
        }
        let lastOwnMessage = """
        Я подготовлю список задач для релиза. Проверю изменения в документации релиза.
        Напишу заметки о релизе для команды. Соберу вопросы к релизу после встречи.
        """
        let messages = [
            message("1", "Анна", "Оплата поставщику задерживается, потому что в счёте указаны неверные реквизиты.", -3600),
            message("2", "Борис", "Я запросил исправленный счёт у поставщика и проверю реквизиты перед оплатой.", -2400),
            message("3", "Вера", "Доставка согласована на пятницу к 14:00, но бюджет доставки пока не утверждён.", -1200),
            message("4", "self", lastOwnMessage, -10, outgoing: true)
        ]
        let result = await engine.summarize(messages: messages, conversationTitle: "Команда", now: now, calendar: utc)
        #expect(result.summaryText.contains("Анна:"))
        #expect(result.summaryText.contains("Борис:"))
        #expect(result.summaryText.contains("Вера:"))
        #expect(result.summaryText.contains("Вы:"))
        #expect(result.summaryText.contains("неверные реквизиты"))
        #expect(result.summaryText.contains("исправленный счёт"))
        #expect(result.summaryText.contains("14:00"))
        #expect(result.summaryText.contains("пока не утверждён"))
        #expect(result.summaryText != lastOwnMessage)
        #expect(result.summaryText.components(separatedBy: "\n").filter { $0.contains("Вы:") }.count <= 2)
    }

    @Test("A prolific participant and repeated acknowledgements do not crowd out another person's contribution")
    func summarySpeakerDiversity() {
        let account = UUID(), conversation = UUID()
        func message(_ sender: String, _ body: String, _ outgoing: Bool = false) -> Message {
            Message(conversationID: conversation, accountID: account, providerID: .teams,
                    remoteID: UUID().uuidString, senderID: sender, senderName: sender,
                    body: body, isOutgoing: outgoing)
        }
        var messages = [message("Priya", "The security audit found a blocker in the login flow, so deployment is postponed.")]
        messages += (0..<25).map { message("self", "I updated release task number \($0) and prepared the release checklist.", true) }
        messages += (0..<10).map { _ in message("Liam", "OK") }
        let result = ConversationSummaryDigest.summarize(messages: messages, languageCode: "en")
        #expect(result.contains("Priya: The security audit found a blocker"))
        #expect(result.contains("deployment is postponed"))
        #expect(!result.contains("Liam: OK"))
        #expect(result.components(separatedBy: "\n").count <= 8)
    }

    @Test("Extractive overview covers different messages and deduplicates repeated source sentences")
    func summaryMessageAndTopicDiversity() {
        let conversation = UUID(), account = UUID()
        func message(_ body: String) -> Message {
            Message(conversationID: conversation, accountID: account, providerID: .telegram,
                    remoteID: UUID().uuidString, senderID: "same", senderName: "Alex", body: body)
        }
        let messages = [
            message("The supplier invoice needs corrected bank details before payment can proceed."),
            message("The supplier invoice needs corrected bank details before payment can proceed."),
            message("The customer requested wheelchair access for the conference venue."),
            message("The team agreed to postpone the deployment until Friday after the security review."),
            message("Thanks!")
        ]
        let result = ConversationSummaryDigest.summarize(messages: messages, languageCode: "en")
        #expect(result.components(separatedBy: "corrected bank details").count == 2)
        #expect(result.contains("wheelchair access"))
        #expect(result.contains("postpone the deployment until Friday"))
        #expect(!result.contains("Thanks!"))
    }

    @Test("A lone thank-you today includes yesterday's discussion within the preceding 24 hours")
    func acknowledgementIncludesDiscussionContext() async {
        let engine = LocalIntelligenceEngine(useFoundationModels: false)
        let now = date("2026-12-17T10:15:00Z")
        var local = utc
        local.timeZone = TimeZone(secondsFromGMT: 3 * 3600)!
        let conversation = UUID(), account = UUID()
        func message(_ id: String, _ body: String, _ timestamp: String, outgoing: Bool = false) -> Message {
            Message(conversationID: conversation, accountID: account, providerID: .googleChat,
                    remoteID: id, senderID: outgoing ? "self" : "peer", senderName: outgoing ? "You" : "Dmitry",
                    body: body, timestamp: date(timestamp), isOutgoing: outgoing)
        }
        let messages = [
            message("old", "Этот более старый разговор не должен попадать в сводку.", "2026-12-16T09:15:00Z"),
            message("question", "Как прошло собеседование и какое впечатление произвёл кандидат?", "2026-12-16T11:09:22Z"),
            message("answer", "Кандидат понравился, я бы включил его в тройку сильнейших участников собеседования.", "2026-12-16T16:20:42Z", outgoing: true),
            message("details", "Кандидат хорошо говорит по-английски, но ему стоит подтянуть техническую теорию.", "2026-12-16T19:45:11Z", outgoing: true),
            message("thanks", "Спасибо!", "2026-12-17T09:02:17Z")
        ]
        let context = ChatIntelligenceContext.summaryContext(messages, now: now, calendar: local)
        #expect(context.interval.start == now.addingTimeInterval(-86400))
        #expect(context.messages.map(\.remoteID) == ["question", "answer", "details", "thanks"])
        let result = await engine.summarize(messages: messages, conversationTitle: "Discussion", now: now, calendar: local)
        #expect(result.summaryText.contains("Dmitry:"))
        #expect(result.summaryText.contains("Вы:"))
        #expect(result.summaryText.contains("техническую теорию"))
        #expect(!result.summaryText.contains("более старый разговор"))
        #expect(!result.summaryText.contains("Dmitry: Спасибо!"))
        #expect(result.period == context.interval)
    }

    @Test("Substantive messages today keep the calendar-day window")
    func doesNotExpandSubstantiveDay() {
        let now = date("2026-12-17T12:00:00Z")
        let messages = [
            text("Yesterday's unrelated discussion must not appear.", at: date("2026-12-16T22:00:00Z")),
            text("The contract is signed and the launch is confirmed for Friday.", at: date("2026-12-17T10:00:00Z")),
            text("Thanks!", at: date("2026-12-17T11:00:00Z"))
        ]
        let context = ChatIntelligenceContext.summaryContext(messages, now: now, calendar: utc)
        #expect(context.interval.start == date("2026-12-17T00:00:00Z"))
        #expect(context.messages.count == 2)
    }

    @Test("Acknowledgements without recent discussion are described honestly without fetching older days")
    func acknowledgementsWithoutContext() async {
        let now = date("2026-12-17T12:00:00Z")
        let messages = [
            text("Вчера утром обсуждали условия нового контракта и сроки поставки.", at: date("2026-12-16T10:00:00Z")),
            text("Спасибо! 👍", at: date("2026-12-17T11:00:00Z"))
        ]
        let engine = LocalIntelligenceEngine(useFoundationModels: false)
        let result = await engine.summarize(messages: messages, conversationTitle: "Chat", now: now, calendar: utc)
        #expect(result.period?.start == date("2026-12-17T00:00:00Z"))
        #expect(!result.summaryText.contains("контракта"))
        #expect(!result.summaryText.contains("Спасибо!"))
        #expect(ChatIntelligenceContext.summaryContext(messages, now: now, calendar: utc).messages.count == 1)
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
