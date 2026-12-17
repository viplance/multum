# ADR 0001: Local-First Architecture (Zero / Minimal External Server)

- **Status**: Accepted (Updated 2026-12-17)
- **Date**: 2026-12-12

> **Update (2026-12-17)**: Facebook Messenger (`messengerbridge`, ADR 0008), LinkedIn (`linkedinbridge`, ADR 0009), Microsoft Teams (`TeamsChatServiceClient`), and personal Google Chat (`GoogleChatDynamiteClient`) now all use direct client protocols. Isolated `WKWebsiteDataStore.nonPersistent()` sessions are used for web sign-in cookie capture and fallback only.

## Context
Unified messenger apps often rely on a hosted cloud bridge (e.g., Matrix homeserver + Beeper bridges) where user credentials, cookies, and message histories are proxied through a third-party server. That introduces server hosting costs, privacy exposure, latency, and a single point of failure.

## Decision
Multum Chat runs **100% locally on the user's macOS/iOS device** without any proprietary Multum backend server:
- **Email**: Direct client-to-mailserver TLS connections (`IMAPClient` + `SMTPClient` via Apple `Network.framework`).
- **Native Protocol Bridges (`MultumProtocols.xcframework`)**: Direct on-device Go-to-Swift bridges embedded inside `MultumKit` for **WhatsApp Multi-Device** (`whatsmeow`) and **Telegram MTProto** (`gotd/td`), persisting device/session state locally under Application Support (`whatsapp-*.db`, `telegram-*.session`).
- **Official APIs**: Direct OAuth2 PKCE / REST / WebSocket calls from the device to Microsoft Graph, Zoom, and Google Chat Workspace (`GoogleChatDynamiteClient` / API).
- **Web-Session Protocols**: Isolated per-account `WKWebsiteDataStore.nonPersistent()` browser sessions hydrated from Apple Keychain (`WebSessionBridge`) for web-authenticated messengers such as **Google Chat** personal (DOM extraction + send bridge), **Facebook Messenger**, and **LinkedIn**.
- **Minimal External Participation**: Only optional OS-level push relays if a future enterprise connector requires APNs; day-1 operation requires **zero** external Multum servers.

## Consequences
- **Positive**: Complete user data sovereignty, zero server maintenance cost, real-time native socket sync for WhatsApp and Telegram, and instant offline read/search via local SQLite.
- **Negative**: Background sync for non-socket web/REST providers relies on macOS/iOS execution windows rather than a cloud daemon always holding sessions open; mitigated by adaptive `SyncCoordinator` scheduling and quick foreground delta sync.
