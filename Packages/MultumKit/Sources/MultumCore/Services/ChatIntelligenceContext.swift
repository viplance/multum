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

    public static func summaryMessages(_ messages: [Message], now: Date = Date(), calendar: Calendar = .current) -> [Message] {
        let interval = summaryInterval(now: now, calendar: calendar)
        return textMessages(messages)
            .filter { $0.timestamp >= interval.start && $0.timestamp <= interval.end }
            .sorted { $0.timestamp < $1.timestamp }
    }
}
