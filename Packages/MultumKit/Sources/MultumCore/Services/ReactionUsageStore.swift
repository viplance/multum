import Foundation

@MainActor
public final class ReactionUsageStore {
    public static let shared = ReactionUsageStore()
    public static let storageKey = "multum.reactionUsageCounts"

    public nonisolated static let defaultReactions: [String] = [
        "👍", "❤️", "😂", "😮", "😢", "🙏",
        "🔥", "🎉", "👏", "💯", "👎", "😍", "🥰", "😁", "🤣", "🥳",
        "🤔", "🤯", "😱", "🤬", "😡", "🤩", "🤮", "💩", "👌", "🕊",
        "🤡", "🥱", "🥴", "🐳", "❤️‍🔥", "🌚", "🌭", "⚡️", "🍌", "🏆",
        "💔", "🤨", "😐", "🍓", "🍾", "💋", "🖕", "😈", "😴", "😭",
        "🤓", "👻", "👨‍💻", "👀", "🎃", "🙈", "😇", "😨", "🤝", "✍️",
        "🤗", "🫡", "🎅", "🎄", "☃️", "💅", "🤪", "🗿", "🆒", "💘",
        "🙉", "🦄", "😘", "💊", "🙊", "😎", "👾", "🤷‍♂️", "🤷", "🤷‍♀️"
    ]

    private let defaults: UserDefaults
    private var counts: [String: Int]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let rawCounts = (defaults.dictionary(forKey: Self.storageKey) as? [String: Int]) ?? [:]
        var sanitized: [String: Int] = [:]
        for (rawKey, count) in rawCounts where count > 0 {
            let normalized = Self.normalizedEmoji(rawKey)
            guard Self.isDisplayableEmoji(normalized) else { continue }
            sanitized[normalized, default: 0] += count
        }
        self.counts = sanitized
        if sanitized != rawCounts {
            defaults.set(sanitized, forKey: Self.storageKey)
        }
    }

    private static let textReactionMap: [String: String] = [
        "praying": "🙏",
        "pray": "🙏",
        "like": "👍",
        "heart": "❤️",
        "laugh": "😂",
        "surprised": "😮",
        "sad": "😢",
        "angry": "😡",
        "clap": "👏",
        "fire": "🔥",
        "party": "🎉",
        "hundred": "💯",
        "hundredpointssymbol": "💯"
    ]

    public static func isDisplayableEmoji(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let hasASCIILetterOrUnderscore = trimmed.unicodeScalars.contains { scalar in
            scalar == "_" || (scalar.isASCII && ((scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122)))
        }
        guard !hasASCIILetterOrUnderscore else { return false }
        return trimmed.unicodeScalars.contains { scalar in
            scalar.properties.isEmojiPresentation || (scalar.properties.isEmoji && !scalar.isASCII)
        }
    }

    public static func normalizedEmoji(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "\u{2764}" { return "\u{2764}\u{FE0F}" }
        if let mapped = textReactionMap[trimmed.lowercased()] {
            return mapped
        }
        if let underscoreIdx = trimmed.firstIndex(of: "_") {
            let prefix = String(trimmed[..<underscoreIdx])
            if (4...6).contains(prefix.count),
               let code = UInt32(prefix, radix: 16),
               let scalar = UnicodeScalar(code) {
                let candidate = String(scalar)
                if isDisplayableEmoji(candidate) {
                    return candidate
                }
            }
        }
        return trimmed
    }

    public func recordUsage(of emoji: String) {
        let normalized = Self.normalizedEmoji(emoji)
        guard Self.isDisplayableEmoji(normalized) else { return }
        counts[normalized, default: 0] += 1
        defaults.set(counts, forKey: Self.storageKey)
    }

    public func usageCount(for emoji: String) -> Int {
        counts[Self.normalizedEmoji(emoji), default: 0]
    }

    public func orderedAllReactions(allowed: [String]? = nil) -> [String] {
        let baseList: [String]
        if let allowed {
            var seen: Set<String> = []
            baseList = allowed.compactMap { raw in
                let normalized = Self.normalizedEmoji(raw)
                guard Self.isDisplayableEmoji(normalized), seen.insert(normalized).inserted else { return nil }
                return normalized
            }
        } else {
            baseList = Self.defaultReactions
        }

        var defaultIndexByEmoji: [String: Int] = [:]
        for (idx, emoji) in baseList.enumerated() {
            defaultIndexByEmoji[emoji] = idx
        }

        var combined = baseList
        if allowed == nil {
            for emoji in counts.keys where defaultIndexByEmoji[emoji] == nil {
                combined.append(emoji)
            }
        }

        return combined.sorted { lhs, rhs in
            let lCount = counts[lhs, default: 0]
            let rCount = counts[rhs, default: 0]
            if lCount != rCount {
                return lCount > rCount
            }
            let lIdx = defaultIndexByEmoji[lhs] ?? Int.max
            let rIdx = defaultIndexByEmoji[rhs] ?? Int.max
            if lIdx != rIdx {
                return lIdx < rIdx
            }
            return lhs < rhs
        }
    }

    public func topReactions(limit: Int = 6, allowed: [String]? = nil) -> [String] {
        Array(orderedAllReactions(allowed: allowed).prefix(max(0, limit)))
    }
}
