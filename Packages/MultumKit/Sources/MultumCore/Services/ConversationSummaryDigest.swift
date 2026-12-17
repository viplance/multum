import Foundation
import NaturalLanguage

/// A balanced, attributed extractive digest for devices without a generative model.
/// Every sentence remains traceable to a source message; this does not invent paraphrases.
enum ConversationSummaryDigest {
    private struct Candidate {
        let index: Int
        let messageIndex: Int
        let messageID: UUID
        let author: String
        let authorName: String
        let text: String
        let words: Set<String>
        let informative: Bool
    }

    static func summarize(messages: [Message], languageCode: String?) -> String {
        var candidates: [Candidate] = []
        var seen: Set<String> = []
        for (messageIndex, message) in messages.enumerated() {
            let author = message.isOutgoing ? "self" : "peer:" + (
                message.senderID.isEmpty ? (message.senderAddress ?? message.senderName) : message.senderID
            )
            let name = message.isOutgoing ? ownNames[languageCode ?? "en"] ?? "You"
                : (message.senderName.isEmpty ? message.senderID : message.senderName)
            let body = message.body.trimmingCharacters(in: .whitespacesAndNewlines)
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = body
            tokenizer.enumerateTokens(in: body.startIndex..<body.endIndex) { range, _ in
                let text = String(body[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                let normalized = text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
                guard !normalized.isEmpty, seen.insert(author + "\n" + normalized).inserted else { return true }
                let words = wordSet(text)
                let informative = !acknowledgements.contains(normalized)
                    && (words.count >= 3 || text.filter(\.isLetter).count >= 25
                        || text.rangeOfCharacter(from: .decimalDigits) != nil)
                candidates.append(Candidate(
                    index: candidates.count, messageIndex: messageIndex, messageID: message.id,
                    author: author, authorName: name, text: text, words: words, informative: informative
                ))
                return true
            }
        }
        guard !candidates.isEmpty else { return "" }
        let substantive = candidates.filter(\.informative)
        let pool = substantive.isEmpty ? candidates : substantive
        var frequency: [String: Int] = [:]
        for candidate in pool {
            for word in candidate.words { frequency[word, default: 0] += 1 }
        }
        func salience(_ candidate: Candidate) -> Double {
            let centrality = candidate.words.reduce(0.0) { $0 + log(1 + Double(frequency[$1, default: 0])) }
            return centrality / sqrt(Double(max(1, candidate.words.count)))
                + min(1, Double(candidate.text.count) / 160)
        }
        func similarity(_ lhs: Candidate, _ rhs: Candidate) -> Double {
            let union = lhs.words.union(rhs.words).count
            guard union > 0 else { return lhs.text == rhs.text ? 1 : 0 }
            return Double(lhs.words.intersection(rhs.words).count) / Double(union)
        }
        var selected: [Candidate] = []
        let byAuthor = Dictionary(grouping: pool, by: \.author)
        let representatives = byAuthor.values.compactMap { entries in
            entries.sorted { lhs, rhs in
                let left = salience(lhs), right = salience(rhs)
                return left == right ? lhs.index < rhs.index : left > right
            }.first
        }.sorted { lhs, rhs in
            let left = salience(lhs), right = salience(rhs)
            return left == right ? lhs.index < rhs.index : left > right
        }
        let target = min(8, max(4, byAuthor.count + 2))
        // Give each substantive speaker a voice before selecting additional sentences.
        selected.append(contentsOf: representatives.prefix(target))
        let sectionSize = max(1, (messages.count + 2) / 3)
        while selected.count < target {
            let selectedIndices = Set(selected.map(\.index))
            let coveredSections = Set(selected.map { $0.messageIndex / sectionSize })
            let eligible = pool.filter { candidate in
                !selectedIndices.contains(candidate.index)
                    && selected.filter { $0.messageID == candidate.messageID }.count < 2
                    && !selected.contains { similarity(candidate, $0) > 0.85 }
            }
            guard !eligible.isEmpty else { break }
            func score(_ candidate: Candidate) -> Double {
                let redundancy = selected.map { similarity(candidate, $0) }.max() ?? 0
                let authorCount = selected.filter { $0.author == candidate.author }.count
                let sameMessage = selected.contains { $0.messageID == candidate.messageID }
                let newSection = !coveredSections.contains(candidate.messageIndex / sectionSize)
                return salience(candidate) - redundancy * 2 - Double(authorCount) * 0.4
                    - (sameMessage ? 1 : 0) + (newSection ? 0.75 : 0)
            }
            let next = eligible.sorted { lhs, rhs in
                let left = score(lhs), right = score(rhs)
                return left == right ? lhs.index < rhs.index : left > right
            }[0]
            selected.append(next)
        }
        return selected.sorted { $0.index < $1.index }.map { candidate in
            let name = String(candidate.authorName.prefix(48))
            let excerpt = clipped(candidate.text, limit: 240)
            return name.isEmpty ? "• \(excerpt)" : "• \(name): \(excerpt)"
        }.joined(separator: "\n")
    }

    private static func clipped(_ text: String, limit: Int) -> String {
        let singleLine = text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        guard singleLine.count > limit else { return singleLine }
        let prefix = singleLine.prefix(limit - 1)
        if let space = prefix.lastIndex(of: " "), prefix.distance(from: prefix.startIndex, to: space) >= limit / 2 {
            return String(prefix[..<space]) + "…"
        }
        return String(prefix) + "…"
    }

    private static func wordSet(_ text: String) -> Set<String> {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var result: Set<String> = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let word = String(text[range]).lowercased()
            if word.count >= 2, word.contains(where: \.isLetter), !stopwords.contains(word) { result.insert(word) }
            return true
        }
        return result
    }

    private static let stopwords: Set<String> = [
        "the", "and", "for", "that", "this", "with", "from", "have", "has", "was", "were", "are", "will", "you", "your", "our", "they", "their", "can", "could", "would", "should", "let", "not", "but", "about", "please", "into", "then", "than", "what", "when", "how", "its", "it's", "is", "to", "of", "at", "on", "in", "it", "we", "me", "my", "be", "do", "so", "an", "as", "by", "or", "if", "no", "yes",
        "это", "как", "что", "для", "или", "так", "его", "она", "они", "мне", "тебе", "нас", "вас", "тут", "там", "было", "был", "будет", "есть", "уже", "ещё", "еще", "тоже", "только", "вот", "при", "все", "всё", "этот", "этого", "да", "нет", "мы", "вы", "он", "не", "на", "по", "из", "за", "от", "до", "но", "то", "же", "бы", "со", "во"
    ]
    private static let acknowledgements: Set<String> = [
        "ok", "okay", "yes", "no", "thanks", "thank you", "got it", "sure", "fine", "great", "да", "нет", "ок", "окей", "ага", "угу", "понял", "поняла", "понятно", "хорошо", "спасибо", "пожалуйста", "ладно", "договорились", "tamam", "evet", "hayır", "teşekkürler", "merci", "danke", "gracias"
    ]
    private static let ownNames = [
        "en": "You", "ru": "Вы", "uk": "Ви", "be": "Вы", "tr": "Siz", "de": "Sie",
        "es": "Tú", "fr": "Vous", "pt": "Você", "pl": "Ty", "zh": "你", "ar": "أنت"
    ]
}
