import Foundation

/// Multi-script, layout-aware, and typo-tolerant matcher for chat titles and previews.
/// Supports:
/// - Case- and diacritic-insensitive substring matching
/// - Wrong keyboard layout conversion (Latin QWERTY <-> Cyrillic ЙЦУКЕН, e.g. `"cntg"` -> `"степ"`)
/// - Bidirectional phonetic transliteration (e.g. `"step"` <-> `"степ"`, `"sharko"` <-> `"шарко"`)
/// - Apple ICU `.toLatin` script folding for Cyrillic/Chinese/Arabic/etc.
/// - 1-edit Damerau-Levenshtein typo tolerance on words of length >= 4
public struct ChatSearchMatcher: Sendable {
    public let rawQuery: String
    public let expandedQueries: [String]
    private let queryWords: [String]

    public init(query: String, preferredLanguages: [String] = Locale.preferredLanguages) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        self.rawQuery = trimmed
        let variants = Self.buildVariants(for: trimmed, preferredLanguages: preferredLanguages)
        self.expandedQueries = variants
        self.queryWords = variants
            .flatMap { Self.tokenize($0) }
            .filter { $0.count >= 4 }
    }

    public var isEmpty: Bool {
        rawQuery.isEmpty
    }

    /// Returns `true` if `text` matches the query directly, via keyboard layout swap,
    /// via cross-script transliteration, or within 1 typo on words >= 4 chars.
    public func matches(_ text: String) -> Bool {
        guard !rawQuery.isEmpty else { return true }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return false }

        let foldedText = Self.foldForComparison(trimmedText)
        let latinizedText = Self.latinize(trimmedText)

        for candidate in expandedQueries {
            let foldedCandidate = Self.foldForComparison(candidate)
            guard !foldedCandidate.isEmpty else { continue }
            if foldedText.contains(foldedCandidate) {
                return true
            }
            if !latinizedText.isEmpty && latinizedText.contains(foldedCandidate) {
                return true
            }
        }

        // Typo tolerance: 1-edit Damerau-Levenshtein against words in title/preview.
        if !queryWords.isEmpty {
            let textTokens = Self.tokenize(foldedText) + Self.tokenize(latinizedText)
            for qWord in queryWords {
                for tWord in textTokens {
                    if abs(qWord.count - tWord.count) <= 1 {
                        if Self.damerauLevenshteinAtMostOne(qWord, tWord) {
                            return true
                        }
                    } else if tWord.count > qWord.count + 1 {
                        // Also allow 1-typo prefix match (e.g. "stpe" -> "stepanov")
                        let prefix = String(tWord.prefix(qWord.count))
                        if Self.damerauLevenshteinAtMostOne(qWord, prefix) {
                            return true
                        }
                    }
                }
            }
        }

        return false
    }

    public func matches(title: String, preview: String) -> Bool {
        matches(title) || matches(preview)
    }

    // MARK: - Query Expansion

    private static func buildVariants(for query: String, preferredLanguages: [String]) -> [String] {
        guard !query.isEmpty else { return [] }
        var seen: Set<String> = []
        var result: [String] = []

        func add(_ s: String) {
            let normalized = foldForComparison(s)
            guard !normalized.isEmpty, seen.insert(normalized).inserted else { return }
            result.append(normalized)
        }

        add(query)

        // 1. Keyboard layout conversion (Latin QWERTY <-> Cyrillic ЙЦУКЕН)
        let layoutToCyr = convertLayout(query, map: qwertyToJtsuken)
        add(layoutToCyr)
        let layoutToLat = convertLayout(query, map: jtsukenToQwerty)
        add(layoutToLat)

        // 2. Phonetic transliteration (Latin <-> Cyrillic) for original and layout-converted forms
        let bases = [query, layoutToCyr, layoutToLat]
        for base in bases where !base.isEmpty {
            for cyr in latinToCyrillicVariants(base) {
                add(cyr)
            }
            let lat = cyrillicToLatin(base)
            add(lat)
            let icuLat = latinize(base)
            add(icuLat)
        }

        // 3. Language-aware extra layout/transliteration variants
        let langs = Set(preferredLanguages.map { $0.lowercased().split(separator: "-").first.map(String.init) ?? $0.lowercased() })
        if langs.contains("uk") {
            add(layoutToCyr.replacingOccurrences(of: "ы", with: "і").replacingOccurrences(of: "э", with: "є"))
        }
        if langs.contains("be") {
            add(layoutToCyr.replacingOccurrences(of: "и", with: "і").replacingOccurrences(of: "щ", with: "ў"))
        }

        return result
    }

    private static func foldForComparison(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .lowercased()
    }

    private static func latinize(_ text: String) -> String {
        guard let transformed = text.applyingTransform(.toLatin, reverse: false) else {
            return ""
        }
        return transformed
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
    }

    private static func tokenize(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    // MARK: - Keyboard Layout Maps (QWERTY <-> ЙЦУКЕН)

    private static let qwertyToJtsuken: [Character: Character] = [
        "q": "й", "w": "ц", "e": "у", "r": "к", "t": "е", "y": "н", "u": "г", "i": "ш", "o": "щ", "p": "з",
        "[": "х", "]": "ъ",
        "a": "ф", "s": "ы", "d": "в", "f": "а", "g": "п", "h": "р", "j": "о", "k": "л", "l": "д", ";": "ж", "'": "э",
        "z": "я", "x": "ч", "c": "с", "v": "м", "b": "и", "n": "т", "m": "ь", ",": "б", ".": "ю", "`": "ё"
    ]

    private static let jtsukenToQwerty: [Character: Character] = {
        var map: [Character: Character] = [:]
        for (k, v) in qwertyToJtsuken {
            map[v] = k
        }
        map["і"] = "s"
        map["ї"] = "]"
        map["є"] = "'"
        map["ў"] = "o"
        return map
    }()

    private static func convertLayout(_ input: String, map: [Character: Character]) -> String {
        var out = ""
        out.reserveCapacity(input.count)
        var changed = false
        for ch in input.lowercased() {
            if let mapped = map[ch] {
                out.append(mapped)
                changed = true
            } else {
                out.append(ch)
            }
        }
        return changed ? out : ""
    }

    // MARK: - Phonetic Transliteration

    private static func latinToCyrillicVariants(_ input: String) -> [String] {
        let lower = input.lowercased()
        guard lower.contains(where: { $0.isASCII && $0.isLetter }) else { return [] }

        let multi: [(String, String)] = [
            ("shch", "щ"), ("sch", "щ"), ("dzh", "дж"), ("dz", "дз"),
            ("zh", "ж"), ("ch", "ч"), ("sh", "ш"), ("ts", "ц"),
            ("ya", "я"), ("ja", "я"), ("yu", "ю"), ("ju", "ю"),
            ("yo", "ё"), ("jo", "ё"), ("ye", "е"), ("je", "е"),
            ("kh", "х"), ("ph", "ф"), ("th", "т"), ("ck", "к")
        ]

        let single: [Character: Character] = [
            "a": "а", "b": "б", "c": "к", "d": "д", "e": "е",
            "f": "ф", "g": "г", "h": "х", "i": "и", "j": "й",
            "k": "к", "l": "л", "m": "м", "n": "н", "o": "о",
            "p": "п", "q": "к", "r": "р", "s": "с", "t": "т",
            "u": "у", "v": "в", "w": "в", "x": "х", "y": "ы",
            "z": "з"
        ]

        func transliterate(_ str: String, eChar: Character, yChar: Character, cChar: Character) -> String {
            var res = ""
            var i = str.startIndex
            while i < str.endIndex {
                var matchedMulti = false
                for (pat, rep) in multi {
                    if str[i...].hasPrefix(pat) {
                        res.append(rep)
                        i = str.index(i, offsetBy: pat.count)
                        matchedMulti = true
                        break
                    }
                }
                if matchedMulti { continue }
                let ch = str[i]
                if ch == "e" { res.append(eChar) }
                else if ch == "y" { res.append(yChar) }
                else if ch == "c" { res.append(cChar) }
                else if ch == "x" { res.append("кс") }
                else if let mapped = single[ch] { res.append(mapped) }
                else { res.append(ch) }
                i = str.index(after: i)
            }
            return res
        }

        return [
            transliterate(lower, eChar: "е", yChar: "и", cChar: "к"),
            transliterate(lower, eChar: "е", yChar: "ы", cChar: "с"),
            transliterate(lower, eChar: "э", yChar: "й", cChar: "ц")
        ]
    }

    private static func cyrillicToLatin(_ input: String) -> String {
        let map: [Character: String] = [
            "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ё": "yo",
            "ж": "zh", "з": "z", "и": "i", "й": "y", "к": "k", "л": "l", "м": "m",
            "н": "n", "о": "o", "п": "p", "р": "r", "с": "s", "т": "t", "у": "u",
            "ф": "f", "х": "kh", "ц": "ts", "ч": "ch", "ш": "sh", "щ": "shch",
            "ъ": "", "ы": "y", "ь": "", "э": "e", "ю": "yu", "я": "ya",
            "і": "i", "ї": "yi", "є": "ye", "ґ": "g", "ў": "u"
        ]
        var res = ""
        var changed = false
        for ch in input.lowercased() {
            if let mapped = map[ch] {
                res.append(mapped)
                changed = true
            } else {
                res.append(ch)
            }
        }
        return changed ? res : ""
    }

    // MARK: - Damerau-Levenshtein (<= 1 edit)

    private static func damerauLevenshteinAtMostOne(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let ca = Array(a)
        let cb = Array(b)
        let la = ca.count
        let lb = cb.count
        if abs(la - lb) > 1 { return false }

        if la == lb {
            var diffs: [Int] = []
            for i in 0..<la where ca[i] != cb[i] {
                diffs.append(i)
                if diffs.count > 2 { return false }
            }
            if diffs.count <= 1 { return true }
            // Adjacent transposition check
            let i = diffs[0], j = diffs[1]
            return j == i + 1 && ca[i] == cb[j] && ca[j] == cb[i]
        }

        // Length differs by 1: one insertion/deletion
        let shorter = la < lb ? ca : cb
        let longer = la < lb ? cb : ca
        var i = 0, j = 0, skipped = false
        while i < shorter.count && j < longer.count {
            if shorter[i] == longer[j] {
                i += 1
                j += 1
            } else if skipped {
                return false
            } else {
                skipped = true
                j += 1
            }
        }
        return true
    }
}
