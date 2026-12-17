import Foundation
import SwiftUI

public enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case en
    case be
    case ru
    case uk
    case pl
    case tr
    case fr
    case de
    case es
    case pt
    case zhHans = "zh-Hans"
    case ar

    public var id: String { rawValue }

    /// Native display name shown in the Config language picker.
    public var nativeDisplayName: String {
        switch self {
        case .system: return "" // Rendered via L("System Default")
        case .en: return "English"
        case .be: return "Беларуская"
        case .ru: return "Русский"
        case .uk: return "Українська"
        case .pl: return "Polski"
        case .tr: return "Türkçe"
        case .fr: return "Français"
        case .de: return "Deutsch"
        case .es: return "Español"
        case .pt: return "Português"
        case .zhHans: return "中文 (简体)"
        case .ar: return "العربية"
        }
    }

    public static let supportedCodes: [String] = [
        "en", "be", "ru", "uk", "pl", "tr", "fr", "de", "es", "pt", "zh-Hans", "ar"
    ]

    /// Maps a system preferred language identifier (e.g. `zh-CN`, `pt-BR`, `ru-RU`)
    /// to one of the 12 supported `.lproj` codes, falling back to `"en"`.
    public static func resolveSystemLanguage(preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        for raw in preferredLanguages {
            let normalized = raw.replacingOccurrences(of: "_", with: "-")
            let lower = normalized.lowercased()
            if lower.hasPrefix("zh") {
                return "zh-Hans"
            }
            if let exact = supportedCodes.first(where: { $0.lowercased() == lower }) {
                return exact
            }
            let base = lower.split(separator: "-").first.map(String.init) ?? lower
            if let prefixMatch = supportedCodes.first(where: { $0.lowercased() == base }) {
                return prefixMatch
            }
        }
        return "en"
    }
}

@Observable
@MainActor
public final class LocalizationManager {
    public static let shared = LocalizationManager()

    private static let storageKey = "multum.appLanguage"

    public var selectedLanguage: AppLanguage {
        didSet {
            UserDefaults.standard.set(selectedLanguage.rawValue, forKey: Self.storageKey)
        }
    }

    private var bundleCache: [String: Bundle] = [:]

    private init() {
        let saved = UserDefaults.standard.string(forKey: Self.storageKey) ?? AppLanguage.system.rawValue
        self.selectedLanguage = AppLanguage(rawValue: saved) ?? .system
    }

    public var effectiveLanguageCode: String {
        if selectedLanguage == .system {
            return AppLanguage.resolveSystemLanguage()
        }
        return selectedLanguage.rawValue
    }

    public var effectiveLocale: Locale {
        Locale(identifier: effectiveLanguageCode)
    }

    public var isRTL: Bool {
        effectiveLanguageCode == "ar"
    }

    private func bundle(for code: String) -> Bundle {
        if let cached = bundleCache[code] {
            return cached
        }
        if let path = Bundle.main.path(forResource: code, ofType: "lproj"),
           let b = Bundle(path: path) {
            bundleCache[code] = b
            return b
        }
        return Bundle.main
    }

    public func localized(_ key: String) -> String {
        let code = effectiveLanguageCode
        let primary = bundle(for: code).localizedString(forKey: key, value: "__MISSING__", table: nil)
        if primary != "__MISSING__" {
            return primary
        }
        if code != "en" {
            let fallback = bundle(for: "en").localizedString(forKey: key, value: "__MISSING__", table: nil)
            if fallback != "__MISSING__" {
                return fallback
            }
        }
        return key
    }

    public func localized(_ key: String, _ args: CVarArg...) -> String {
        let format = localized(key)
        return String(format: format, locale: effectiveLocale, arguments: args)
    }
}

@MainActor
public func L(_ key: String) -> String {
    LocalizationManager.shared.localized(key)
}

@MainActor
public func L(_ key: String, _ args: CVarArg...) -> String {
    let format = LocalizationManager.shared.localized(key)
    return String(format: format, locale: LocalizationManager.shared.effectiveLocale, arguments: args)
}
