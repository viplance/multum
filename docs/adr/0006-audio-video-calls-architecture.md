# ADR 0006: Audio & Video Calls Architecture

- **Status**: Accepted
- **Date**: 2026-12-12

## Context
Users expect audio and video calling across supported platforms (Telegram, WhatsApp, Facebook, Teams, Zoom, Google Chat), even when official third-party calling SDKs are unavailable for non-commercial accounts.

## Decision
Implement a layered `CallCoordinator` + `CallOverlayView` architecture:
1. **Local Media Layer**: `AVFoundation` (`AVCaptureSession` for camera preview + `AVAudioEngine` / capture audio metering) with `#if os(iOS)` `CallKit` (`CXProvider`) integration for native iOS call screens and graceful fallback when camera/mic hardware or permissions are absent.
2. **Telegram P2P VoIP Layer (`macOS arm64`)**: Direct MTProto Diffie-Hellman key exchange and WebRTC signaling relay in `NativeBridges/MultumProtocols/telegrambridge/bridge.go` bridged to `pytgcalls/ntgcalls` (`libntgcalls.dylib`, dynamically loaded via `TelegramVoIPEngine` under `#if os(macOS)` and embedded in `Contents/Frameworks/`).
3. **Provider Signaling / Handoff Layer**: Other providers (and iOS Telegram where prebuilt `ntgcalls` binaries are not published) create a `CallSession` that handles notifications, call history, or an authenticated deep-link / meeting URL (`externalLaunchURL`, e.g., `zoommtg://`, `tg://`, `https://meet.google.com/...`) launchable from `CallOverlayView`.

## Consequences
- **Positive**: Real in-app Telegram P2P voice calls on macOS `arm64` via `ntgcalls` without compiling WebRTC from source, while iOS builds stay dependency-free; unified call UI and history across all messengers.
- **Negative**: Closed-protocol providers (e.g., WhatsApp/Facebook proprietary E2EE media streams) and Telegram on iOS still hand off live media transport to the companion app deep-link when native P2P VoIP binaries are unavailable. Embedding `libntgcalls.dylib` adds ~35 MB uncompressed (~12.7 MB compressed) to the macOS bundle and requires `com.apple.security.cs.disable-library-validation`.
