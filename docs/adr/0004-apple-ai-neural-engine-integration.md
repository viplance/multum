# ADR 0004: Apple Silicon AI & Neural Engine Integration

- **Status**: Accepted
- **Date**: 2026-12-12

## Context
Users managing 8+ messengers and email accounts benefit from quick conversation summaries and smart reply suggestions, without sending private chat logs to external AI APIs.

## Decision
Implement `LocalIntelligenceEngine` in `MultumCore`:
- On OS versions with Apple's `FoundationModels` (`#if canImport(FoundationModels)` and `@available(macOS 26.0, iOS 26.0, *)`), use `SystemLanguageModel.default` / `LanguageModelSession` backed by the Apple Neural Engine (ANE) when available.
- Provide a zero-dependency deterministic fallback on Apple's on-device `NaturalLanguage` framework (`NLTagger`, `NLTokenizer`, `NLLanguageRecognizer`) for macOS 15 / iOS 18 or devices where Apple Intelligence is disabled.
- All summarization and smart-reply generation stays 100% on-device.

## Consequences
- **Positive**: Private, instantaneous AI features on Apple Silicon with graceful degradation on older OS/hardware.
- **Negative**: Fallback mode produces extractive rather than generative summaries.
