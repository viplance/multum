import Foundation
import MultumCore

/// Central registration point for all modular messenger & email providers.
///
/// To add a new platform (such as Slack), implement `MessengerProvider` in its
/// own folder under `MultumProviders` and register it here.
public enum ProviderBootstrap {
    public static func registerAll(into registry: ProviderRegistry = .shared, keychain: KeychainStore? = nil) {
        registry.register(EmailProvider(keychain: keychain))
        registry.register(TelegramProvider())
        registry.register(WhatsAppProvider())
        registry.register(FacebookProvider())
        registry.register(LinkedInProvider())
        if let keychain {
            registry.register(TeamsProvider(credentialResolver: { account, credentials, force in
                try await TeamsSessionRenewal.shared.credentials(account: account, supplied: credentials, force: force, keychain: keychain)
            }))
        } else {
            registry.register(TeamsProvider())
        }
        registry.register(ZoomProvider(keychain: keychain))
        registry.register(GoogleChatProvider(keychain: keychain))
        registry.register(SlackProvider())
        registry.register(DiscordProvider())
        registry.register(iMessageProvider())
        registry.register(BiPProvider())
        registry.register(BiPNativeProvider())
    }
}
