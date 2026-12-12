import Foundation
import MultumCore

/// Central registration point for all modular messenger & email providers.
///
/// To add a new platform (such as Slack), implement `MessengerProvider` in its
/// own folder under `MultumProviders` and register it here.
public enum ProviderBootstrap {
    public static func registerAll(into registry: ProviderRegistry = .shared) {
        registry.register(EmailProvider())
        registry.register(TelegramProvider())
        registry.register(WhatsAppProvider())
        registry.register(FacebookProvider())
        registry.register(LinkedInProvider())
        registry.register(TeamsProvider())
        registry.register(ZoomProvider())
        registry.register(GoogleChatProvider())
    }
}
