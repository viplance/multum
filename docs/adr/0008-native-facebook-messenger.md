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
ID. Old encrypted history requires recovery confirmed through Meta's official web
flow. Connecting a new native device does not itself decrypt that history.

The account's Restore encrypted history action opens its isolated Facebook session.
The user completes Meta's recovery prompt (including phone/code confirmation when
offered). Only confirmed backup device and epoch records are read through Meta's
local database API; PIN inputs and recovery codes are never intercepted. The native
client validates the account, key lengths and X25519 key pair, then must fetch and
decrypt archived messages before persisting the imported keys in Keychain. Cookies
or a successful web login alone cannot mark recovery complete. Closing the window
removes the recovery script and message handler.

The initial implementation covers inbox synchronization, the latest message history,
text sending, receiving encrypted messages into the native session cache, and media
downloads. App refresh uses the existing sync coordinator. Older-history pagination,
encrypted reply metadata, reactions, and outgoing attachment uploads need further
work. Unsupported encrypted replies and uploads return errors instead of claiming
successful delivery.

Validation includes native API login against the local account (49 conversations,
including the reported chat), device-key persistence/reconnection, Swift package
checks, Go race tests, and macOS/iOS builds. Actual old-history decryption remains
unverified until the user completes Meta recovery.
Recovery-script tests cover account isolation, confirmed versus draft state, epoch
filtering, and rejection of unrelated web origins. Dependency licenses are listed
in [third-party notices](../THIRD_PARTY_NOTICES.md).

The native PIN recovery path and its account field have been removed. Recovery
through Meta remains unverified on the connected account: its web flow reports
that it could not send a one-time code. Multum must surface this limitation rather
than promise that opening recovery will restore history.
