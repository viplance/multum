# ADR 0004: Apple Silicon AI & Neural Engine Integration

- **Status**: Accepted (Updated 2026-12-15)
- **Date**: 2026-12-12

## Context
Users managing multiple messengers and email accounts benefit from quick conversation summaries, smart reply suggestions, and searchable voice-message transcripts, without sending private chat logs or audio recordings to external AI APIs.

## Decision
1. **On-Device Text Intelligence (`LocalIntelligenceEngine` in `MultumCore`)**:
   - On OS versions with Apple's `FoundationModels` (`#if canImport(FoundationModels)` and `@available(macOS 26.0, iOS 26.0, *)`), use `SystemLanguageModel.default` / `LanguageModelSession` backed by the Apple Neural Engine (ANE) when available.
   - Provide a zero-dependency deterministic fallback on Apple's on-device `NaturalLanguage` framework (`NLTagger`, `NLTokenizer`, `NLLanguageRecognizer`) for macOS 15 / iOS 18 or devices where Apple Intelligence is disabled.
   - All conversation summarization (triggered from the chat header AI Summary action) and smart-reply generation stays 100% on-device.
2. **On-Device Voice Transcription (`VoiceTranscriptionService` in `MultumChat`)**:
   - Transcribe incoming and outgoing voice messages locally using Apple `Speech` (`SFSpeechRecognizer` with on-device recognition preference) and `NaturalLanguage` language scoring across candidate user/device locales.
   - Cache transcripts locally in Application Support (`voice-transcripts.json`) so playback and inspection stay offline and instantaneous.

## Consequences
- **Positive**: Private, instantaneous AI summaries, smart replies, and voice-to-text transcription on Apple Silicon with graceful degradation on older OS/hardware and zero external cloud inference.
- **Negative**: Fallback summarization mode produces extractive rather than generative summaries, and offline speech recognition quality depends on system dictation/speech models installed on the device.
