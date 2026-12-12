# ADR 0003: Native SwiftUI Multiplatform & SQLite WAL + FTS5

- **Status**: Accepted
- **Date**: 2026-12-12

## Context
Cross-platform frameworks like Electron or React Native consume hundreds of megabytes of RAM at idle and lack tight integration with Apple Silicon Neural Engine, Keychain, and native macOS/iOS ergonomics.

## Decision
- Use **Swift 6 + SwiftUI** targeting **macOS 15+** and **iOS 18+** via a shared `MultumChat` app codebase and local Swift Package `MultumKit`.
- Use system **C `SQLite3`** directly (zero heavy ORM dependencies) with **WAL mode** (`PRAGMA journal_mode = WAL`) and **FTS5** (`messages_fts`) for fast, low-memory local persistence and instant cross-messenger search.
- Use `Security.framework` (`KeychainStore`) for per-account credential isolation.

## Consequences
- **Positive**: Sub-second cold start, minimal RAM/CPU overhead, zero external SPM dependency network failures during sandboxed/offline builds, and shared business logic across macOS and iOS.
- **Negative**: SQL migrations are written explicitly in Swift (`SQLiteStore.swift`).
