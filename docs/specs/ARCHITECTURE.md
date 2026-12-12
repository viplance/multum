# Architecture Specification: Multum Chat

## 1. High-Level Module Graph

```text
+-----------------------------------------------------------------------+
|                       MultumChat (SwiftUI App)                        |
|   RootSplitView | ChatSidebarView | ChatDetailView | EmailThreadView  |
|   SettingsView  | AddAccountSheet | CallOverlayView | WebAuthSheet    |
+-----------------------------------+-----------------------------------+
                                    |
          +-------------------------+-------------------------+
          v                                                   v
+--------------------+                             +--------------------+
|  MultumProviders   |   depends on SPI & models   |     MultumCore     |
|  - Email (IMAP/SMTP) --------------------------->|  - Models          |
|  - Telegram        |                             |  - SPI (Provider)  |
|  - WhatsApp        |                             |  - SQLiteStore WAL |
|  - Facebook        |                             |  - KeychainStore   |
|  - LinkedIn        |                             |  - SyncCoordinator |
|  - Teams           |                             |  - CallCoordinator |
|  - Zoom            |                             |  - LocalIntel (AI) |
|  - GoogleChat      |                             |  - NotificationCrd |
|  - [Future: Slack] |                             |  - DemoDataSeeder  |
+--------------------+                             +--------------------+
```

## 2. Package & Target Structure

`Packages/MultumKit` is a local Swift Package with two library products:
1. **`MultumCore`**: Pure Swift 6 domain layer. Zero provider-specific imports, zero UI framework imports (`SwiftUI`/`AppKit`/`UIKit` are excluded except `Foundation`, `SQLite3`, `Security`, `UserNotifications`, `AVFoundation`, `NaturalLanguage`, `FoundationModels` guarded by `#if canImport(...)`, and `CallKit` guarded by `#if os(iOS)`).
2. **`MultumProviders`**: Houses each messenger integration in its own subdirectory. Only `ProviderBootstrap.swift` knows the list of built-in providers.

## 3. Provider SPI (`MultumCore/SPI`)

Every messenger implements `MessengerProvider`:

```swift
public protocol MessengerProvider: Sendable {
    var descriptor: ProviderDescriptor { get }
    func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult
    func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation]
    func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message]
    func sendMessage(account: Account, conversation: Conversation, body: String, replyTo: Message?, subject: String?, credentials: AccountCredentials) async throws -> Message
    func initiateCall(account: Account, conversation: Conversation, mediaKind: CallMediaKind, credentials: AccountCredentials) async throws -> CallSession
    func disconnect(account: Account) async
}
```

### Extensibility Guarantee
- `ProviderID` is a `struct` (`RawRepresentable<String>`), not an `enum`.
- `ProviderRegistry.shared` holds registered providers in an `NSLock`-protected dictionary `[ProviderID: any MessengerProvider]`.
- The UI reads `ProviderRegistry.shared.allDescriptors()` to render the "Add Account" messenger picker, filter chips, icon badges, and auth form fields dynamically.

## 4. Local Persistence (`SQLiteStore`)

Stored at `~/Library/Application Support/MultumChat/multum.sqlite` (macOS) or App Sandbox `Application Support/multum.sqlite` (iOS), configured with:
- `PRAGMA journal_mode = WAL;`
- `PRAGMA synchronous = NORMAL;`
- `PRAGMA foreign_keys = ON;`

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
   - `is_group INTEGER NOT NULL`
   - `participants_json TEXT NOT NULL`
   - `unread_count INTEGER NOT NULL`
   - `last_message_at REAL NOT NULL`
   - `last_message_preview TEXT NOT NULL`
   - `is_pinned INTEGER NOT NULL DEFAULT 0`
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
   - `is_outgoing INTEGER NOT NULL`
   - `reply_to_message_id TEXT`
   - `email_message_id TEXT`
   - `in_reply_to_header TEXT`
   - `references_json TEXT NOT NULL`
   - `thread_id TEXT`
   - `attachments_json TEXT NOT NULL`
   - `UNIQUE(account_id, remote_id)`
4. `messages_fts`:
   - `CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(message_id UNINDEXED, conversation_id UNINDEXED, sender_name, subject, body);`

## 5. Multi-Account Isolation

Each account gets:
- A unique `Account.id: UUID`
- Dedicated Keychain entry keyed by `account.id.uuidString`
- Dedicated non-persistent `WKWebsiteDataStore` (hydrated from Keychain cookies on auth/sync) for web-session messengers, allowing 2+ WhatsApp or 2+ Telegram accounts simultaneously without cookie collisions.

## 6. Adaptive Sync & Thermal Policy

`SyncCoordinator` computes sync interval dynamically:
- Normal power & `.nominal` thermal state: `15s`
- `isLowPowerModeEnabled == true` or `.fair` thermal state: `60s`
- `.serious` or `.critical` thermal state: `180s`
- Manual refresh (`syncNow`) triggers immediately regardless of cadence.
