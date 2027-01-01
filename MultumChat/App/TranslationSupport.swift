import Foundation
import NaturalLanguage

/// Supported target language descriptor for on-device Apple Translation.
public struct TranslationLanguageOption: Identifiable, Hashable, Sendable {
    public let code: String
    public var id: String { code }

    public var localizedName: String {
        localizedName(in: .current)
    }

    public func localizedName(in locale: Locale) -> String {
        (locale.localizedString(forIdentifier: code)
            ?? locale.localizedString(forLanguageCode: code))?
            .localizedCapitalized(with: locale)
            ?? code.uppercased()
    }
}

/// Manages language detection, supported language lists, and Apple `Translation` framework sessions.
@MainActor
public enum MessageTranslationHelper {
    /// Common languages supported by Apple's on-device Translation framework.
    public static let supportedLanguages: [TranslationLanguageOption] = [
        "en", "ru", "es", "fr", "de", "it", "pt", "pl", "uk", "tr",
        "ar", "zh-Hans", "zh-Hant", "ja", "ko", "nl", "vi", "id", "th", "hi"
    ].map { TranslationLanguageOption(code: $0) }

    /// Defaults to Multum's current interface language (falls back to `"en"`).
    public static var defaultTargetLanguageCode: String {
        if let appLang = UserDefaults.standard.string(forKey: "appLanguage"),
           !appLang.isEmpty, appLang != "system" {
            return appLang
        }
        return Locale.preferredLanguages.first.flatMap { code in
            let locale = Locale(identifier: code)
            return locale.language.languageCode?.identifier
        } ?? "en"
    }

    /// Detects the dominant language of `text` using Apple's `NLLanguageRecognizer`.
    public static func detectLanguageCode(for text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(trimmed)
        guard let dominant = recognizer.dominantLanguage, dominant != .undetermined else {
            return nil
        }
        return dominant.rawValue
    }

    /// Returns true if `sourceCode` and `targetCode` refer to the same base language.
    public static func isSameLanguage(_ sourceCode: String?, _ targetCode: String) -> Bool {
        guard let sourceCode, !sourceCode.isEmpty else { return false }
        let s = sourceCode.lowercased().split(separator: "-").first.map(String.init) ?? sourceCode.lowercased()
        let t = targetCode.lowercased().split(separator: "-").first.map(String.init) ?? targetCode.lowercased()
        return s == t
    }
}

/// Request envelope processed by `.translationTask(configuration)` inside SwiftUI views.
struct TranslationWorkRequest: Identifiable, Sendable {
    let id = UUID()
    let messageID: UUID
    let text: String
    let sourceCode: String?
    let targetCode: String
}
