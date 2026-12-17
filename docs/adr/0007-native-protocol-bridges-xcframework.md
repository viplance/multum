# ADR 0007: Embedded Native Go Protocol Bridges (`MultumProtocols.xcframework`)

- **Status**: Accepted (Extended by ADR 0008 and ADR 0009)
- **Date**: 2026-12-15

> **Update (2026-12-17)**: `MultumProtocols.xcframework` now also embeds `messengerbridge` (ADR 0008) and `linkedinbridge` (ADR 0009), while personal Google Chat and Microsoft Teams use direct Swift client protocols (`GoogleChatDynamiteClient` and `TeamsChatServiceClient`).

## Context
Relying solely on headless `WKWebView` scraping for high-traffic messengers such as WhatsApp Web and Telegram Web has significant drawbacks: higher memory overhead, fragile DOM selectors across web client updates, delayed background sync, and lack of real-time MTProto events (such as cross-device read state sync or P2P VoIP signaling). Running a separate companion daemon or external backend server would violate ADR 0001 (Local-First Architecture).

## Decision
Build and embed an in-process native protocol bridge binary `Packages/MultumKit/Binaries/MultumProtocols.xcframework` compiled from Go sources under `NativeBridges/MultumProtocols/` via `gomobile bind` (`pnpm run build:protocols`):
1. **WhatsApp Multi-Device (`NativeBridges/MultumProtocols/whatsmeowbridge/bridge.go`)**:
   - Uses `go.mau.fi/whatsmeow` backed by per-account local SQLite storage (`modernc.org/sqlite`), QR-code device pairing (`NativeProtocolAuthSheet`), direct group/DM message & media transport, reaction updates, read receipts, and accurate group title vs. sender attribution resolution.
2. **Telegram MTProto (`NativeBridges/MultumProtocols/telegrambridge/bridge.go`)**:
   - Uses `github.com/gotd/td` backed by per-account local session files, handling QR/phone/2FA login, real-time dialog and history sync, optimistic/media sends, reactions, archive/pin state updates, bidirectional read receipts (`OnOutboxRead` / `OnInboxRead`), and MTProto P2P call signaling (`OnIncomingCall` / `OnCallReady` / `OnCallSignalingData` / `OnCallEnded`).
3. **Swift Integration (`NativeProtocolManager` + `*NativeSession`)**:
   - `WhatsAppNativeSession` and `TelegramNativeSession` in `MultumProviders` adapt Go callbacks and commands cleanly to `MultumCore` models and `NativeProtocolManager` in `MultumChat`.
   - Web-based providers that lack mature open protocol libraries (such as personal Google Chat) continue to use isolated `WKWebsiteDataStore.nonPersistent()` DOM bridges (`WebSessionBridge`).

## Consequences
- **Positive**: Native speed and low memory usage, full real-time event streaming (including cross-device Telegram read status sync and VoIP call signaling), and zero external Multum relay servers.
- **Negative**: Requires Go (`go 1.26` + `gomobile`/`gobind`) when rebuilding `MultumProtocols.xcframework` from `NativeBridges/MultumProtocols/`, while prebuilt binary targets allow normal Swift/Xcode builds without Go installed.
