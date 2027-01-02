import Foundation

/// Shared input rules for on-device replies and summaries.
public enum ChatIntelligenceContext {
    public static func summaryInterval(now: Date = Date(), calendar: Calendar = .current) -> DateInterval {
        let start = calendar.component(.hour, from: now) < 6
            ? now.addingTimeInterval(-24 * 60 * 60)
            : calendar.startOfDay(for: now)
        return DateInterval(start: start, end: now)
    }

    public static func textMessages(_ messages: [Message]) -> [Message] {
        let placeholders: Set<String> = [
            "photo", "video", "audio", "voice message", "sticker", "media", "attachment",
            "[photo]", "[video]", "[audio]", "[voice message]", "[sticker]", "[media]", "[attachment]",
            "📷 photo", "🖼️ photo", "🎥 video", "🎬 video", "🖼️ sticker", "🎤 voice message"
        ]
        return messages.filter { message in
            let body = message.body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard body.contains(where: { $0.isLetter || $0.isNumber }),
                  !placeholders.contains(body.lowercased()) else { return false }
            if message.attachments.contains(where: { body == "📎 \($0.filename)" }) { return false }
            let callPattern = #"^(?:[^\p{L}\p{N}]*)?(?:(?:incoming|outgoing|outcoming|missed)\s+(?:(?:video|audio|voice)\s+)?call|call(?: started| ended)?)(?:\s*\([^)]*\))?$"#
            return body.range(of: callPattern, options: [.regularExpression, .caseInsensitive]) == nil
        }
    }

    public struct SummaryContext: Sendable {
        public let messages: [Message]
        public let interval: DateInterval
    }

    /// If today's only text is a thank-you or acknowledgement, include the discussion it responds to.
    public static func summaryContext(_ messages: [Message], now: Date = Date(), calendar: Calendar = .current) -> SummaryContext {
        let interval = summaryInterval(now: now, calendar: calendar)
        let texts = textMessages(messages).filter { $0.timestamp <= now }.sorted { $0.timestamp < $1.timestamp }
        let selected = texts.filter { $0.timestamp >= interval.start }
        let rollingStart = now.addingTimeInterval(-24 * 60 * 60)
        if interval.start > rollingStart, !selected.isEmpty,
           selected.allSatisfy({ !hasSubstantiveText($0.body) }) {
            let expanded = texts.filter { $0.timestamp >= rollingStart }
            if expanded.contains(where: { $0.timestamp < interval.start && hasSubstantiveText($0.body) }) {
                return SummaryContext(messages: expanded, interval: DateInterval(start: rollingStart, end: now))
            }
        }
        return SummaryContext(messages: selected, interval: interval)
    }

    public static func summaryMessages(_ messages: [Message], now: Date = Date(), calendar: Calendar = .current) -> [Message] {
        summaryContext(messages, now: now, calendar: calendar).messages
    }

    public static func hasSubstantiveText(_ body: String) -> Bool {
        let normalized = body.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        return !normalized.isEmpty && !acknowledgements.contains(normalized)
    }

    private static let acknowledgements: Set<String> = [
        "ok", "okay", "yes", "no", "thanks", "thank you", "got it", "sure", "fine", "great", "you re welcome",
        "да", "нет", "ок", "окей", "ага", "угу", "понял", "поняла", "понятно", "хорошо", "спасибо", "пожалуйста", "ладно", "договорились", "всё хорошо", "все хорошо", "спасибо получил", "спасибо получила",
        "дякую", "будь ласка", "добре", "дзякуй", "калі ласка", "добра", "tamam", "evet", "hayır", "teşekkürler", "teşekkür ederim", "rica ederim",
        "merci", "de rien", "danke", "bitte", "gracias", "de nada", "obrigado", "obrigada", "dziękuję", "dzięki", "谢谢", "不客气", "شكرا", "شكراً"
    ]
}
