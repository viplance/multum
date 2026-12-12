# ADR 0001: Local-First Architecture (Zero / Minimal External Server)

- **Status**: Accepted
- **Date**: 2026-12-12

## Context
Unified messenger apps often rely on a hosted cloud bridge (e.g., Matrix homeserver + Beeper bridges) where user credentials, cookies, and message histories are proxied through a third-party server. That introduces server hosting costs, privacy exposure, latency, and a single point of failure.

## Decision
Multum Chat runs **100% locally on the user's macOS/iOS device** without any proprietary Multum backend server:
- **Email**: Direct client-to-mailserver TLS connections (`IMAPClient` + `SMTPClient` via Apple `Network.framework`).
- **Official APIs**: Direct OAuth2 PKCE / REST / WebSocket calls from the device to Microsoft Graph, Zoom, Google Chat, and Telegram.
- **Unofficial / Non-Commercial Protocols**: Direct client-side WebSocket and isolated `WKWebsiteDataStore.nonPersistent()` web sessions (WhatsApp Web, Telegram Web, Facebook Messenger, LinkedIn Voyager, Google Chat personal).
- **Minimal External Participation**: Only optional OS-level push relays if a future enterprise connector requires APNs; day-1 operation requires **zero** external Multum servers.

## Consequences
- **Positive**: Complete user data sovereignty, zero server maintenance cost, instant offline read/search via local SQLite.
- **Negative**: Background sync relies on macOS/iOS foreground/background execution windows rather than a cloud daemon always holding 8 WebSockets open; mitigated by adaptive scheduling and quick foreground delta sync.
