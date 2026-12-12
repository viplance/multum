import Foundation

/// Extensible identifier for messaging and email providers.
///
/// Intentionally implemented as a `struct` rather than a closed `enum` so
/// third-party or future providers (e.g. Slack, Discord, Signal) can be added
/// in `MultumProviders` without modifying `MultumCore` or SwiftUI views.
public struct ProviderID: Hashable, Codable, Sendable, RawRepresentable, ExpressibleByStringLiteral {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(stringLiteral value: String) {
        self.rawValue = value
    }

    public static let email = ProviderID(rawValue: "email")
    public static let telegram = ProviderID(rawValue: "telegram")
    public static let whatsapp = ProviderID(rawValue: "whatsapp")
    public static let facebook = ProviderID(rawValue: "facebook")
    public static let linkedin = ProviderID(rawValue: "linkedin")
    public static let teams = ProviderID(rawValue: "teams")
    public static let zoom = ProviderID(rawValue: "zoom")
    public static let googleChat = ProviderID(rawValue: "googleChat")
}
