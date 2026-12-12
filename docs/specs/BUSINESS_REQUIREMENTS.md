# Business Requirements Document (BRD): Multum Chat

- **Product**: Multum Chat
- **Platforms**: macOS 15+ (Universal: Apple Silicon & Intel), iOS 18+
- **Bundle Identifier**: `enotix.MultumChat`
- **Status**: Approved / Baseline v1.0

---

## 1. Vision & Core Objectives

Multum Chat consolidates personal and work communications across major messaging platforms and email into a single, fast, privacy-respecting native Apple application. Unlike Electron-based aggregators, Multum Chat operates **locally on-device** with zero mandatory external relay servers, minimizing RAM/CPU/battery consumption and leveraging Apple Silicon's Neural Engine (ANE) for local intelligence.

---

## 2. Functional Requirements

### FR-1: Supported Platforms & OS Versions
- Native **macOS** application (macOS 15 Sequoia and newer, including macOS 26/27).
- Native **iOS** application (iOS 18 and newer, including iOS 26/27).
- Shared domain logic (`MultumCore` + `MultumProviders`) and adaptive SwiftUI multiplatform UI (`NavigationSplitView`).

### FR-2: Local-First Operation (Zero / Minimal External Server)
- All messages, conversations, account metadata, and full-text search indexes are stored locally on the user's device in encrypted/sandboxed storage (SQLite WAL + Apple Keychain).
- **Email**: Direct TLS connections to user-configured IMAP4rev1 and SMTP servers using Apple `Network.framework`.
- **Official API Messengers** (Teams, Zoom, Google Chat Workspace, Telegram Bot/MTProto): Direct OAuth2 PKCE / API transport from the client device without an intermediary Multum server.
- **Non-Commercial / Unofficial Protocol Messengers** (WhatsApp Web Multi-Device, Telegram Web, Facebook Messenger, LinkedIn Voyager, Google Chat personal): Direct client-side WebSocket/HTTP transport and isolated per-account `WKWebsiteDataStore.nonPersistent()` sessions captured locally.

### FR-3: Day-1 Supported Messengers (8 Platforms)
1. **Email** (`email`) — IMAP/SMTP
2. **Telegram** (`telegram`) — MTProto / Web / Bot transport
3. **WhatsApp** (`whatsapp`) — Multi-Device Web Companion session
4. **Facebook Messenger** (`facebook`) — Messenger Web / Lightspeed session
5. **LinkedIn** (`linkedin`) — Voyager Messaging API / Web session
6. **Microsoft Teams** (`teams`) — Microsoft Graph / Teams Web + OAuth2
7. **Zoom** (`zoom`) — Zoom Team Chat API + native meeting launch
8. **Google Chat** (`googleChat`) — Google Chat API (Workspace) + Web session (personal)

### FR-4: Audio & Video Calls
- Users can initiate **audio** and **video** calls directly from the chat detail header for any provider whose `ProviderCapabilities` includes `.audioCalls` or `.videoCalls`.
- Integrated `AVFoundation` call overlay (`CallOverlayView`) providing:
  - Live local camera preview (when camera permission & hardware are available).
  - Live microphone level metering & mute/camera/speaker controls.
  - iOS `CallKit` (`CXProvider`) integration for native system call UI.
  - Deep-link / native handoff (`tg://`, `zoommtg://`, `https://meet.google.com/...`, `teams.microsoft.com`) when the underlying platform restricts third-party WebRTC signaling for non-commercial accounts.

### FR-5: Unified Chat List & Messenger Icons (UI Layout)
- **Left Sidebar**:
  - Unified list of personal and group chats across all active accounts.
  - Search bar backed by local SQLite FTS5.
  - Quick filter chips by messenger or unread state.
  - Each chat row clearly displays:
    - Messenger icon badge (color-coded & branded SF Symbol / badge).
    - Chat title, group/personal indicator, unread badge, last message timestamp & preview.
    - Account label disambiguation pill whenever the user has multiple accounts of the same messenger (e.g., `WhatsApp · Personal` vs `WhatsApp · Work`).
- **Right Detail Pane**:
  - Clicking a chat opens its message stream to the right.
  - Standard chats render incoming/outgoing bubbles, group sender attribution, and reply quotes.

### FR-6: Email Sender Grouping & Reply-Chain Linking
- **Sender Grouping**: Emails from the same sender (normalized email address) are grouped into a single conversation row in the left sidebar rather than flooding the chat list with separate rows per subject.
- **Reply-Chain Linking**: Inside an email conversation on the right, messages belonging to the same reply chain (matched via RFC 5322 `Message-ID`, `In-Reply-To`, `References`, and fallback normalized subject `Re:`/`Fwd:`) are visually grouped into linked threads with parent-child reply connectors and an inline **"Reply to thread"** action.

### FR-7: Multi-Account Management & Per-Account Notification Toggles
- In **Settings -> Accounts**:
  - Users can add new accounts by choosing any registered messenger from a dynamic list.
  - Users can add **multiple accounts of the same messenger type** (e.g., 2+ WhatsApp accounts, 3+ Email accounts, 2+ Telegram accounts).
  - Each account row has an independent **Notifications Toggle (`Toggle`)** directly in the accounts list.
  - When `notificationsEnabled == false` for an account, `NotificationCoordinator` MUST suppress local system notifications for incoming messages on that account while keeping the messages synced in the chat list.

### FR-8: Modular Extensibility (Future Messengers e.g. Slack)
- Adding a new messenger (such as **Slack**, Discord, Signal, or iMessage bridge) must require:
  - Creating one isolated provider module conforming to `MessengerProvider`.
  - Registering it in `ProviderBootstrap`.
  - Zero modifications to `MultumCore`, `SQLiteStore`, or SwiftUI view switch statements.

---

## 3. Non-Functional Requirements

### NFR-1: Resource Efficiency
- Idle memory footprint target: < 120 MB on macOS, < 60 MB on iOS when web sessions are suspended.
- Lazy loading of `WKWebView` authentication/session bridges; background sync uses `URLSession` + `NWConnection` rather than keeping 8 headless browser tabs alive simultaneously.
- `SyncCoordinator` adapts polling/sync cadence to `ProcessInfo.processInfo.isLowPowerModeEnabled` and `ProcessInfo.processInfo.thermalState`.

### NFR-2: Apple Silicon Neural Engine (Apple AI)
- `LocalIntelligenceEngine` uses on-device Apple AI (`FoundationModels` / `SystemLanguageModel` on supported OS/hardware, falling back cleanly to Apple `NaturalLanguage` framework) to provide:
  - One-tap conversation / email thread summaries.
  - Up to 3 contextual smart-reply suggestions.
  - Zero user data leaves the device for AI inference.

### NFR-3: Security & Privacy
- All credentials, IMAP/SMTP passwords, OAuth tokens, and session cookies stored per-account in Apple Keychain (`kSecClassGenericPassword`).
- Hardened Runtime + Developer ID signing + Apple Notarization for direct macOS DMG distribution, and App Sandbox entitlements for Mac App Store / iOS distribution.

### NFR-4: Visual Identity
- App Icon: Simple, bright, catchy, unique **tripled multicolored letter M** (`Design/AppIcon/MultumChat-master.png`).
