# ADR 0006: Audio & Video Calls Architecture

- **Status**: Accepted
- **Date**: 2026-12-12

## Context
Users expect audio and video calling across supported platforms (Telegram, WhatsApp, Facebook, Teams, Zoom, Google Chat), even when official third-party calling SDKs are unavailable for non-commercial accounts.

## Decision
Implement a two-layer `CallCoordinator` + `CallOverlayView`:
1. **Local Media Layer**: `AVFoundation` (`AVCaptureSession` for camera preview + `AVAudioEngine` / capture audio metering) with `#if os(iOS)` `CallKit` (`CXProvider`) integration for native iOS call screens and graceful fallback when camera/mic hardware or permissions are absent.
2. **Provider Signaling / Handoff Layer**: Each `MessengerProvider.initiateCall(...)` creates a `CallSession` that either initiates direct protocol signaling or provides an authenticated deep-link / meeting URL (`externalLaunchURL`, e.g., `zoommtg://`, `tg://`, `https://meet.google.com/...`) launchable directly from `CallOverlayView`.

## Consequences
- **Positive**: Immediate audio/video call UI across macOS & iOS without requiring proprietary server relays or breaking non-commercial messenger accounts.
- **Negative**: Closed-protocol providers (e.g., WhatsApp/Facebook proprietary E2EE media streams) hand off media transport to the official companion deep-link when full E2EE peer media cannot be negotiated directly.
