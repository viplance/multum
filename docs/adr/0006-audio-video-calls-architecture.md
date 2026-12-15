# ADR 0006: Audio & Video Calls Architecture

- **Status**: Accepted (Updated 2026-12-15)
- **Date**: 2026-12-12

## Context
Users expect reliable, low-latency audio and video calling across supported platforms (Telegram, WhatsApp, Facebook, Teams, Zoom, Google Chat) with acoustic echo cancellation, noise suppression, proper mobile rotation handling, and the ability to keep browsing chats while on a call.

## Decision
Implement a layered `CallCoordinator` + `TelegramVoIPEngine` + `CallOverlayView` / `CallWindowController` architecture:
1. **Local Media & Call State Layer (`CallCoordinator`)**:
   - Uses `AVFoundation` (`AVCaptureSession` configured at 16:9 `1280x720` when supported for camera preview/capture) and `#if os(iOS)` `CallKit` (`CXProvider`) for native iOS call integration, with graceful fallback when camera/microphone hardware or permissions are absent.
   - Tracks independent mute states (`isMuted` microphone-only, `isCameraEnabled`, `isSpeakerEnabled`, and app-level `isCallAllMuted`), elapsed call duration, and microphone metering.
2. **Telegram P2P VoIP Layer (`macOS arm64`)**:
   - **Signaling & Timeouts**: Direct MTProto Diffie-Hellman key exchange and WebRTC signaling relay in `NativeBridges/MultumProtocols/telegrambridge/bridge.go` (`gotd/td`), enforcing outgoing unreachable/unanswered timeouts (`20s` waiting/receive timeout, `60s` ringing timeout) and surfacing peer termination states cleanly.
   - **Media Transport (`ntgcalls`)**: Dynamically loads `libntgcalls.dylib` via `TelegramVoIPEngine` (`#if os(macOS)`), embedded in `Contents/Frameworks/`, using external audio frames for full-duplex control.
   - **Full-Duplex Audio & Echo/Noise Suppression**: Captures and plays back 48 kHz mono PCM via a single full-duplex `AVAudioEngine` with Apple `VoiceProcessingIO` enabled (`isVoiceProcessingBypassed = false`, `isVoiceProcessingAGCEnabled = true`, and `AVAudioVoiceProcessingOtherAudioDuckingConfiguration`), feeding hardware-AEC audio through `VoiceNoiseAndEchoSuppressor` (an 80 Hz 2nd-order Butterworth high-pass filter, adaptive stationary noise suppressor, and far-end NLP residual echo suppressor) and framing strictly at `10 ms` (`480` samples / `960` bytes) to `ntg_send_external_frame`.
   - **Real-Time Voice Effect (Joke Mode)**: Optional real-time `OctavePitchShifter` applied cleanly on outgoing PCM without altering speech duration or cadence.
   - **Two-Way Video**: Captures local camera frames to `ntgcalls`, re-attaches camera input reliably upon `NTG_CONNECTION_STATE_CONNECTED`, and decodes incoming peer I420 frames to `CGImage` (`BGRA8888`) respecting `ntg_video_rotation` (`0` / `90` / `180` / `270` degrees) so mobile peers render in the correct orientation without stretching.
3. **Call Presentation & Controls (`CallOverlayView` + `CallWindowController`)**:
   - On **macOS**, both audio and video calls open in a standalone, resizable `NSWindow` managed by `CallWindowController` (preserving user window geometry when resized and keeping the main chat workspace usable during calls).
   - On **iOS**, active calls present via `.sheet` alongside `CallKit` system integration.
   - Controls split microphone mute (`Mute`), camera toggle (`Camera On/Off`), audio output (`Speaker`), combined pause (`Mute All` / `Resume`), Joke voice toggle, and `End Call`.
4. **Provider Signaling / Handoff Layer**:
   - Providers without native third-party VoIP media binaries (or Telegram on iOS) create a `CallSession` that records history, manages UI state, and exposes an authenticated deep-link / meeting URL (`externalLaunchURL`, e.g., `zoommtg://`, `tg://`, `https://meet.google.com/...`) launchable from `CallOverlayView`.

## Consequences
- **Positive**: Real two-way Telegram P2P audio and video calls on macOS `arm64` with echo/noise suppression comparable to native Telegram, non-blocking multitasking via a dedicated macOS call window, and unified call history across all messengers.
- **Negative**: Closed-protocol providers and iOS Telegram still fall back to deep-link handoff when native WebRTC media binaries are unavailable. Embedding `libntgcalls.dylib` adds ~35 MB uncompressed (~12.7 MB compressed) to the macOS bundle and requires `com.apple.security.cs.disable-library-validation`.
