# ADR 0002: Modular Provider SPI (`ProviderID` + `MessengerProvider`)

- **Status**: Accepted
- **Date**: 2026-12-12

## Context
The application must support 8 messaging/email systems today and easily scale to future systems (such as Slack, Discord, or Signal) without fragile `switch` statements scattered across models, database code, or UI views.

## Decision
1. Define `ProviderID` as an open `public struct ProviderID: Hashable, Codable, Sendable, RawRepresentable, ExpressibleByStringLiteral` rather than a Swift `enum`.
2. Define `MessengerProvider` protocol + `ProviderDescriptor` metadata (`displayName`, `brandColorHex`, `sfSymbolName`, `authStrategy`, `authFields`, `capabilities`) in `MultumCore`.
3. Register all providers at startup via `ProviderRegistry` (`ProviderBootstrap.registerAll()`).
4. All UI components (sidebar badges, filters, Add Account wizard) and storage/sync layers read from `ProviderRegistry` dynamically.

## Consequences
- **Positive**: Adding Slack or any new system is strictly additive (one new folder + one registration line) and compiles in isolation.
- **Negative**: Provider-specific rich features outside `ProviderCapabilities` must be modeled via optional metadata or protocol extensions.
