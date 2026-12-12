import Foundation
import NaturalLanguage
#if canImport(FoundationModels)
import FoundationModels
#endif

public struct IntelligenceSummary: Sendable, Equatable {
    public let summaryText: String
    public let suggestedReplies: [String]
    public let engineLabel: String
    public let dominantLanguage: String?

    public init(
        summaryText: String,
        suggestedReplies: [String],
        engineLabel: String,
        dominantLanguage: String?
    ) {
        self.summaryText = summaryText
        self.suggestedReplies = suggestedReplies
        self.engineLabel = engineLabel
        self.dominantLanguage = dominantLanguage
    }
}

/// On-device AI engine utilizing Apple Foundation Models (Neural Engine) when
/// available, with a deterministic Apple NaturalLanguage fallback for older
/// OS releases or devices without Apple Intelligence enabled.
public actor LocalIntelligenceEngine {
    public init() {}

    public var engineStatus: String {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            if SystemLanguageModel.default.isAvailable {
                return "Apple Foundation Models (Neural Engine)"
            }
        }
        #endif
        return "Apple NaturalLanguage (On-Device)"
    }

    public func summarize(messages: [Message], conversationTitle: String) async -> IntelligenceSummary {
        let recent = Array(messages.suffix(15))
        guard !recent.isEmpty else {
            return IntelligenceSummary(
                summaryText: "No messages to summarize yet.",
                suggestedReplies: ["Hi! Checking in.", "Sounds good!", "Let me know when you're free."],
                engineLabel: engineStatus,
                dominantLanguage: nil
            )
        }

        let joined = recent.map { "\($0.senderName): \($0.body)" }.joined(separator: "\n")
        let detectedLang = detectLanguage(for: joined)

        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *), SystemLanguageModel.default.isAvailable {
            do {
                let session = LanguageModelSession()
                let prompt = """
                Summarize this conversation "\(conversationTitle)" in 2 concise sentences, then provide 3 short natural reply suggestions separated by "|".
                Format:
                SUMMARY: <2 sentences>
                REPLIES: <reply1> | <reply2> | <reply3>

                Messages:
                \(joined)
                """
                let response = try await session.respond(to: prompt)
                let parsed = parseFoundationModelResponse(response.content, fallbackMessages: recent, lang: detectedLang)
                return parsed
            } catch {
                // Fall back to deterministic on-device NaturalLanguage analysis
            }
        }
        #endif

        return extractiveSummary(messages: recent, conversationTitle: conversationTitle, languageCode: detectedLang)
    }

    public func quickReplies(for messages: [Message]) async -> [String] {
        guard let last = messages.last else {
            return ["Hi!", "Sounds good", "Thanks!"]
        }
        let lower = last.body.lowercased()
        if lower.contains("?") || lower.contains("when") || lower.contains("когда") {
            return ["I'm available today at 15:00.", "Give me 10 minutes to check.", "Let's hop on a quick call."]
        }
        if lower.contains("call") || lower.contains("meet") || lower.contains("zoom") || lower.contains("звон") {
            return ["Ready whenever you are.", "Joining in 2 minutes.", "Can we do audio-only?"]
        }
        if lower.contains("review") || lower.contains("pr") || lower.contains("spec") || lower.contains("approve") {
            return ["Looks great, approved!", "I'll review it shortly.", "Left a quick note — let's sync."]
        }
        return ["Got it, thanks!", "Sounds good to me.", "I'll follow up shortly."]
    }

    private func detectLanguage(for text: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        return recognizer.dominantLanguage?.rawValue
    }

    private func extractiveSummary(
        messages: [Message],
        conversationTitle: String,
        languageCode: String?
    ) -> IntelligenceSummary {
        let participants = Array(Set(messages.map(\.senderName))).prefix(3).joined(separator: ", ")
        let lastMsg = messages.last!
        let keywords = extractKeywords(from: messages.map(\.body).joined(separator: " "))
        let topicNote = keywords.isEmpty ? "" : " Key topics: \(keywords.joined(separator: ", "))."
        let preview = String(lastMsg.body.prefix(120))
        let summary = "\(messages.count) recent messages in \(conversationTitle) (\(participants)). Latest from \(lastMsg.senderName): \"\(preview)\"\(topicNote)"

        let replies: [String]
        let lower = lastMsg.body.lowercased()
        if lower.contains("?") {
            replies = ["Yes, that works for me.", "Let me check and get back to you.", "Can we discuss on a call?"]
        } else if lower.contains("thanks") || lower.contains("thank") || lower.contains("спасибо") {
            replies = ["You're welcome!", "Happy to help.", "Anytime!"]
        } else {
            replies = ["Got it, thanks!", "Sounds good!", "I'll follow up soon."]
        }

        return IntelligenceSummary(
            summaryText: summary,
            suggestedReplies: replies,
            engineLabel: "Apple NaturalLanguage (On-Device)",
            dominantLanguage: languageCode
        )
    }

    private func extractKeywords(from text: String) -> [String] {
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = text
        var counts: [String: Int] = [:]
        tagger.enumerateTags(
            in: text.startIndex..<text.endIndex,
            unit: .word,
            scheme: .lexicalClass,
            options: [.omitPunctuation, .omitWhitespace]
        ) { tag, range in
            if tag == .noun || tag == .verb {
                let token = String(text[range]).lowercased()
                if token.count >= 4 {
                    counts[token, default: 0] += 1
                }
            }
            return true
        }
        return counts.sorted { $0.value > $1.value }.prefix(4).map(\.key)
    }

    private func parseFoundationModelResponse(
        _ content: String,
        fallbackMessages: [Message],
        lang: String?
    ) -> IntelligenceSummary {
        var summary = content
        var replies: [String] = []
        for line in content.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.uppercased().hasPrefix("SUMMARY:") {
                summary = String(trimmed.dropFirst("SUMMARY:".count)).trimmingCharacters(in: .whitespaces)
            } else if trimmed.uppercased().hasPrefix("REPLIES:") {
                let raw = String(trimmed.dropFirst("REPLIES:".count))
                replies = raw.split(separator: "|")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            }
        }
        if replies.isEmpty {
            replies = ["Got it, thanks!", "Sounds good!", "Let's sync soon."]
        }
        return IntelligenceSummary(
            summaryText: summary,
            suggestedReplies: Array(replies.prefix(3)),
            engineLabel: "Apple Foundation Models (Neural Engine)",
            dominantLanguage: lang
        )
    }
}
