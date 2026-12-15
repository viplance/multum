# ADR 0008: Local native Facebook Messenger client

Status: accepted for local integration.

Facebook's changing DOM and encrypted `Message not restored` placeholders made web
extraction unsuitable for reliable history sync. The Facebook provider now uses
`messagix` and `whatsmeow` embedded in `MultumProtocols.xcframework`. There is no
Matrix service, relay server, or DOM fallback for native synchronization.

Web sign-in supplies cookies. The provider resolves hybrid web/transport thread IDs
while preserving `fb:<thread-id>` identities in the existing message database.
Device/session keys and recovered history epochs are serialized from an in-memory
SQLite device store into Keychain, bound to both Multum account UUID and Meta user
ID. Old encrypted history requires the user's optional Messenger Secure Storage PIN;
connecting a new native device does not itself decrypt that history.

The initial implementation covers inbox synchronization, the latest message history,
text sending, receiving encrypted messages into the native session cache, and media
downloads. App refresh uses the existing sync coordinator. Older-history pagination,
encrypted reply metadata, reactions, and outgoing attachment uploads need further
work. Unsupported encrypted replies and uploads return errors instead of claiming
successful delivery.

Validation includes native API login against the local account (49 conversations,
including the reported chat), device-key persistence/reconnection, Swift package
checks, Go race tests, and macOS/iOS builds. Actual old-history decryption remains
unverified until the user enters a valid recovery PIN. Dependency licenses are listed
in [third-party notices](../THIRD_PARTY_NOTICES.md).
