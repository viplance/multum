import Foundation

@MainActor
public final class ReactionUsageStore {
    public static let shared = ReactionUsageStore()
    public static let storageKey = "multum.reactionUsageCounts"

    public static let defaultReactions: [String] = [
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
        self.counts = (defaults.dictionary(forKey: Self.storageKey) as? [String: Int]) ?? [:]
    }

    public static func normalizedEmoji(_ raw: String) -> String {
        raw == "\u{2764}" ? "\u{2764}\u{FE0F}" : raw
    }

    public func recordUsage(of emoji: String) {
        let normalized = Self.normalizedEmoji(emoji)
        guard !normalized.isEmpty else { return }
        counts[normalized, default: 0] += 1
        defaults.set(counts, forKey: Self.storageKey)
    }

    public func usageCount(for emoji: String) -> Int {
        counts[Self.normalizedEmoji(emoji), default: 0]
    }

    public func orderedAllReactions() -> [String] {
        var defaultIndexByEmoji: [String: Int] = [:]
        for (idx, emoji) in Self.defaultReactions.enumerated() {
            defaultIndexByEmoji[emoji] = idx
        }

        var combined = Self.defaultReactions
        for emoji in counts.keys where defaultIndexByEmoji[emoji] == nil {
            combined.append(emoji)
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

    public func topReactions(limit: Int = 6) -> [String] {
        Array(orderedAllReactions().prefix(max(0, limit)))
    }
}
