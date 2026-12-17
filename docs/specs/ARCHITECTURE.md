# Architecture Specification: Multum Chat

## 1. High-Level Module Graph

```text
+-----------------------------------------------------------------------------+
|                           MultumChat (SwiftUI App)                          |
|  RootSplitView | ChatSidebarView | ChatDetailView | EmailThreadView         |
|  MessageBubbleView | AttachmentPreviewSheet (AttachmentPreviewWindowCtrl)   |
|  SettingsView | AddAccountSheet | NativeProtocolAuthSheet | WebAuthSheet    |
|  CallOverlayView (CallWindowController)                                     |
|  Services: AppState | NativeProtocolManager | WebSessionBridge              |
|            VoiceMessagePlayer | VoiceTranscriptionService                   |
+--------------------------------------+--------------------------------------+
                                       |
           +---------------------------+---------------------------+
           v                                                       v
+-----------------------+                               +---------------------+
|    MultumProviders    |   depends on SPI & models     |     MultumCore      |
|  - Email (IMAP/SMTP) -------------------------------->|  - Models           |
|  - Telegram (+VoIP)   |                               |  - SPI (Provider)   |
|  - WhatsApp           |                               |  - SQLiteStore WAL  |
|  - Facebook           |                               |  - KeychainStore    |
|  - LinkedIn           |                               |  - SyncCoordinator  |
|  - Teams              |                               |  - CallCoordinator  |
|  - Zoom               |                               |  - LocalIntel (AI)  |
|  - GoogleChat         |                               |  - NotificationCrd  |
|  - [Future: Slack]    |                               |  - MessageTimestamp |
+-----------+-----------+                               |  - ReactionUsageStr |
            |                                           |  - DemoDataSeeder   |
            | links binaryTarget                        +---------------------+
            v
+-----------------------------------------------------------------------------+
|            MultumProtocols.xcframework (NativeBridges/MultumProtocols)      |
|  - whatsmeowbridge/bridge.go (go.mau.fi/whatsmeow + modernc.org/sqlite)     |
|  - telegrambridge/bridge.go  (github.com/gotd/td + MTProto VoIP signaling)  |
|  - messengerbridge/bridge.go (go.mau.fi/mautrix-meta messagix + whatsmeow)  |
|  - linkedinbridge/bridge.go  (go.mau.fi/mautrix-linkedin linkedingo)       |
|  - libntgcalls.dylib         (loaded dynamically on macOS arm64)            |
+-----------------------------------------------------------------------------+
```

## 2. Package & Target Structure

`Packages/MultumKit` is a local Swift Package with two library products and one binary target:
1. **`MultumCore`**: Pure Swift 6 domain layer. Zero provider-specific imports and zero UI framework imports (`SwiftUI`/`AppKit`/`UIKit` are excluded; relies on `Foundation`, `SQLite3`, `Security`, `UserNotifications`, `AVFoundation`, `NaturalLanguage`, `UniformTypeIdentifiers`, `FoundationModels` guarded by `#if canImport(...)`, and `CallKit` guarded by `#if os(iOS)`). Includes `MessageTimestampFormatter` and `ReactionUsageStore`.
2. **`MultumProviders`**: Houses each messenger integration in its own subdirectory (`Email`, `Telegram`, `WhatsApp`, `Facebook`, `LinkedIn`, `Teams`, `Zoom`, `GoogleChat`). Includes `TelegramVoIPEngine` (plus `VoiceNoiseAndEchoSuppressor` and `OctavePitchShifter` on macOS), `TelegramNativeSession`, `WhatsAppNativeSession`, `FacebookNativeService`, `LinkedInNativeService`, `TeamsChatServiceClient`, and `GoogleChatDynamiteClient`. Only `ProviderBootstrap.swift` knows the list of built-in providers.
   - LinkedIn conforms to `LocalClientProvider` and `NativeAttachmentDownloading`. `linkedingo` validates the current profile, pages through conversations and message history, and maps plain attributed text, senders, subjects, replies, media, reaction summaries and special-message notices into shared models. API cookies stay in per-account Keychain and native cookie jars. Media references are stable opaque message/index identifiers; signed URLs remain in the native session and refresh without changing attachment identity. No DOM sync or remote proxy is used. Reaction summaries without individual reactor data preserve counts with explicitly anonymous member entries. Cursor loops and unsupported responses produce errors instead of silently truncating history.

3. **`MultumProtocols`**: Binary XCFramework target (`Packages/MultumKit/Binaries/MultumProtocols.xcframework`) built from `NativeBridges/MultumProtocols/` via `gomobile bind`.
   - Messenger uses the embedded `messengerbridge` package (`messagix` + `whatsmeow`) for native inbox sync, plaintext and encrypted message history, text sending and attachment downloads. WebView supplies sign-in cookies only. `LocalClientProvider` opts out of DOM sync without a messenger-specific UI/Core switch.
   - Messenger's device SQLite database runs in memory and serializes to per-account Keychain together with secure-history epochs. Recovery uses a provider-owned `WebAccountRecoverySession`. Web recovery reads only confirmed Meta backup-device/epoch records, validates the account and key pair, and verifies native archive decryption before saving. The generic account UI exposes this through `WebAccountRecoveryProviding`; message synchronization continues over the native transport. State is bound to both `Account.id` and Meta `c_user`; cross-account snapshots are rejected. SQLite attachment rows contain opaque media references instead of decryption keys.


### Key App-Layer Services & Window Controllers (`MultumChat`)
- **`NativeProtocolManager`**: Coordinates live `WhatsAppNativeSession` and `TelegramNativeSession` instances, real-time events (`onConversationUpdate`, `onMessagesReceived`, `onReactionReceived`, `onMessageReactionsReplaced`, `onMessageDeleted`, `onReceiptReceived`, `onOutboxRead`, `onInboxRead`, `onArchiveStateChanged`, `onPinStateChanged`, `onIncomingCall`, `onCallReady`, `onCallSignalingData`, `onCallEnded`), and account connection states.
- **`WebSessionBridge`**: Isolated per-account `WKWebView` / `WKWebsiteDataStore.nonPersistent()` bridge for web-session providers such as personal Google Chat.
- **`VoiceMessagePlayer` & `VoiceTranscriptionService`**: Local audio playback/waveform state and on-device speech-to-text transcription using Apple `Speech` (`SFSpeechRecognizer`) + `NaturalLanguage`.
- **`CallWindowController`** (macOS): Standalone, resizable `NSWindow` hosting `CallOverlayView` for both audio and video calls so the chat workspace remains interactive during calls (iOS presents via `.sheet`).
- **`AttachmentPreviewWindowController`** (macOS): Standalone gallery preview window in `AttachmentPreviewSheet.swift` supporting keyboard arrow navigation, video playback, and localized size + timestamp metadata.

## 3. Provider SPI (`MultumCore/SPI`)

Every messenger implements `MessengerProvider` (`Packages/MultumKit/Sources/MultumCore/SPI/MessengerProvider.swift`):

```swift
public protocol MessengerProvider: Sendable {
    var descriptor: ProviderDescriptor { get }
    func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult
    func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation]
    func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message]
    func sendMessage(account: Account, conversation: Conversation, body: String, replyTo: Message?, subject: String?, credentials: AccountCredentials) async throws -> Message
    func initiateCall(account: Account, conversation: Conversation, mediaKind: CallMediaKind, credentials: AccountCredentials) async throws -> CallSession
    func markConversationRead(account: Account, conversation: Conversation, messages: [Message], credentials: AccountCredentials) async throws
    func sendAttachment(account: Account, conversation: Conversation, fileURL: URL, caption: String, replyTo: Message?, subject: String?, credentials: AccountCredentials) async throws -> Message
    func deleteMessages(account: Account, conversation: Conversation, messages: [Message], credentials: AccountCredentials) async throws
    func pinMessage(account: Account, conversation: Conversation, message: Message, isPinned: Bool, credentials: AccountCredentials) async throws
    func toggleReaction(account: Account, conversation: Conversation, message: Message, emoji: String, credentials: AccountCredentials) async throws
    func editMessage(account: Account, conversation: Conversation, message: Message, newBody: String, credentials: AccountCredentials) async throws
    func disconnect(account: Account) async
}
```

Default protocol extension implementations are provided for `markConversationRead(...)`, `deleteMessages(...)`, `pinMessage(...)`, `toggleReaction(...)`, `editMessage(...)`, and `sendAttachment(...)`, so minimal providers only need to override them when custom transport is required. `ProviderDescriptor` supports `assetIconName: String?` (for custom vector brand icons such as `TeamsIcon`) and `supportedReactions: [String]`.

### Extensibility Guarantee
- `ProviderID` is a `struct` (`RawRepresentable<String>`), not an `enum`.
- `ProviderRegistry.shared` holds registered providers in an `NSLock`-protected dictionary `[ProviderID: any MessengerProvider]`.
- The UI reads `ProviderRegistry.shared.allDescriptors()` to render the "Add Account" messenger picker, filter chips, icon badges, and auth form fields dynamically.

## 4. Local Persistence (`SQLiteStore`)

Stored at `~/Library/Application Support/MultumChat/multum.sqlite` (macOS, or `multum-demo.sqlite` in `--demo` mode) or App Sandbox `Application Support/multum.sqlite` (iOS), configured with:
- `PRAGMA journal_mode = WAL;`
- `PRAGMA synchronous = NORMAL;`
- `PRAGMA foreign_keys = ON;`
- `PRAGMA temp_store = MEMORY;`

### Core Tables
1. `accounts`:
   - `id TEXT PRIMARY KEY` (UUID)
   - `provider_id TEXT NOT NULL`
   - `display_name TEXT NOT NULL`
   - `account_identifier TEXT NOT NULL`
   - `notifications_enabled INTEGER NOT NULL DEFAULT 1`
   - `status TEXT NOT NULL`
   - `is_demo INTEGER NOT NULL DEFAULT 0`
   - `config_json TEXT NOT NULL`
   - `created_at REAL NOT NULL`
2. `conversations`:
   - `id TEXT PRIMARY KEY`
   - `account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE`
   - `provider_id TEXT NOT NULL`
   - `remote_id TEXT NOT NULL`
   - `title TEXT NOT NULL`
   - `subtitle TEXT`
   - `sender_address TEXT` (normalized lowercase email for Email sender grouping)
   - `is_group INTEGER NOT NULL DEFAULT 0`
   - `participants_json TEXT NOT NULL`
   - `unread_count INTEGER NOT NULL DEFAULT 0`
   - `last_message_at REAL NOT NULL`
   - `last_message_preview TEXT NOT NULL`
   - `is_pinned INTEGER NOT NULL DEFAULT 0`
   - `is_archived INTEGER NOT NULL DEFAULT 0`
   - `avatar_url TEXT`
   - `parent_remote_id TEXT`
   - `has_subchats INTEGER NOT NULL DEFAULT 0`
   - `presence TEXT NOT NULL DEFAULT 'unknown'`
   - `UNIQUE(account_id, remote_id)`
3. `messages`:
   - `id TEXT PRIMARY KEY`
   - `conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE`
   - `account_id TEXT NOT NULL`
   - `provider_id TEXT NOT NULL`
   - `remote_id TEXT NOT NULL`
   - `sender_id TEXT NOT NULL`
   - `sender_name TEXT NOT NULL`
   - `sender_address TEXT`
   - `body TEXT NOT NULL`
   - `subject TEXT`
   - `timestamp REAL NOT NULL`
   - `is_outgoing INTEGER NOT NULL DEFAULT 0`
   - `delivery_status TEXT NOT NULL DEFAULT 'sent'`
   - `reply_to_message_id TEXT`
   - `reply_to_sender TEXT`
   - `reply_to_preview TEXT`
   - `email_message_id TEXT`
   - `in_reply_to_header TEXT`
   - `references_json TEXT NOT NULL`
   - `thread_id TEXT`
   - `attachments_json TEXT NOT NULL`
   - `reactions_json TEXT NOT NULL DEFAULT '[]'`
   - `is_pinned INTEGER NOT NULL DEFAULT 0`
   - `is_edited INTEGER NOT NULL DEFAULT 0`
   - `UNIQUE(account_id, remote_id)`
4. `messages_fts`:
   - `CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(message_id UNINDEXED, conversation_id UNINDEXED, sender_name, subject, body);`

## 5. Multi-Account Isolation

Each account gets:
- A unique `Account.id: UUID`
- Dedicated Keychain entry keyed by `account.id.uuidString`
- Isolated native session storage (`whatsapp-<id>.db` or `telegram-<id>.session`) for native bridge providers, or a dedicated non-persistent `WKWebsiteDataStore` (hydrated from Keychain cookies on auth/sync) for web-session messengers, allowing multiple accounts of the same provider simultaneously without collisions.

## 6. Adaptive Sync & Thermal Policy

`SyncCoordinator` computes sync interval dynamically:
- Normal power & `.nominal` thermal state: `15s`
- `isLowPowerModeEnabled == true` or `.fair` thermal state: `60s`
- `.serious` or `.critical` thermal state: `180s`
- Manual refresh (`syncNow`) triggers immediately regardless of cadence.
