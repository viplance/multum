# Multum Chat — AI Agent & Developer Guide

> **Multum Chat** is a local-first, modular, resource-efficient native **macOS (15+)** and **iOS (18+)** unified messenger and email client written in Swift 6 and SwiftUI.

This file is the canonical entry point for any AI coding agent or developer working on the repository.

---

## 1. Core Architectural Invariants

1. **Local-First, Zero/Minimal External Server**:
   - All account state, conversations, messages, and FTS5 search indexes live locally in SQLite (`SQLiteStore`, WAL mode).
   - Secrets (passwords, cookies, OAuth tokens) live strictly in Apple Keychain (`KeychainStore`) isolated per `Account.id`.
   - Email uses direct local TLS `NWConnection` IMAP4rev1 + SMTP (`MultumProviders/Email`).
   - Facebook Messenger uses the embedded `messengerbridge` (`messagix` + `whatsmeow`) direct client; its WebView is for sign-in only. The encrypted-device database runs in memory and snapshots into per-account Keychain, along with Secure Storage history keys and the optional recovery PIN.
   - Direct-protocol messengers (Telegram MTProto, WhatsApp Multi-Device, LinkedIn Voyager, Microsoft Teams `chatsvc`, Google Chat Dynamite) use per-account Keychain credentials and direct client transport—no Multum backend server; `WKWebsiteDataStore.nonPersistent()` is used for isolated web sign-in sessions.
2. **Modular Plugin Architecture (`MultumCore` SPI)**:
   - `ProviderID` is an open `RawRepresentable` struct, **never** a closed `enum`.
   - Adding a new messenger (e.g., **Slack**) requires adding **one folder** under `Packages/MultumKit/Sources/MultumProviders/<Name>/` and registering it in `ProviderBootstrap.swift`. Zero changes to `MultumCore` models, `SQLiteStore`, or SwiftUI views.
   - See [docs/specs/ADDING_A_PROVIDER.md](docs/specs/ADDING_A_PROVIDER.md).
3. **Multi-Account & Per-Account Notifications**:
   - Multiple accounts of the same `ProviderID` (e.g., 2+ WhatsApp accounts, 3+ Email accounts) are first-class citizens keyed by `Account.id: UUID`.
   - Each account carries an independent `notificationsEnabled: Bool` toggle enforced by `NotificationCoordinator`.
4. **Email Grouping & Threading**:
   - Email conversations in the left sidebar are grouped by **normalized sender address** (`canonicalSenderKey`).
   - Inside a sender's chat pane, messages are linked into reply trees via `EmailThreadingEngine` (`Message-ID`, `In-Reply-To`, `References`, and fallback normalized subject).
5. **Resource Efficiency & Apple Silicon AI**:
   - Adaptive `SyncCoordinator` backs off automatically under `isLowPowerModeEnabled` and elevated `ProcessInfo.thermalState`.
   - `LocalIntelligenceEngine` runs 100% on-device using Apple Neural Engine (`FoundationModels` on macOS 26+/iOS 26+ when available, with automatic `NaturalLanguage` framework fallback).

---

## 2. Repository Layout

```text
multum/
├── AGENTS.md                         # This file (AI agent instructions)
├── README.md                         # Project overview & quick start
├── package.json                      # pnpm scripts (build, test, icons, release, appstore)
├── project.yml                       # XcodeGen spec for macOS & iOS targets
├── Design/AppIcon/
│   └── MultumChat-master.png         # 1024x1024 tripled multicolored "M" master icon
├── docs/
│   ├── specs/
│   │   ├── BUSINESS_REQUIREMENTS.md  # Full BRD & acceptance criteria
│   │   ├── ARCHITECTURE.md           # Module boundaries, SQLite schema, SPI
│   │   └── ADDING_A_PROVIDER.md      # Step-by-step guide (with SlackProvider example)
│   └── adr/
│       ├── 0001-local-first-architecture.md
│       ├── 0002-modular-provider-spi.md
│       ├── 0003-native-swiftui-multiplatform-and-sqlite.md
│       ├── 0004-apple-ai-neural-engine-integration.md
│       ├── 0005-email-sender-grouping-and-reply-threading.md
│       ├── 0006-audio-video-calls-architecture.md
│       └── 0007-native-protocol-bridges-xcframework.md
├── Packages/MultumKit/
│   ├── Package.swift
│   ├── Sources/MultumCore/           # Models, SPI, SQLite WAL+FTS5, Keychain, AI, Calls, Sync
│   ├── Sources/MultumProviders/      # 8 isolated providers + ProviderBootstrap
│   └── Tests/MultumKitTests/         # Swift Testing / XCTest suite
├── MultumChat/                       # Shared SwiftUI macOS + iOS app target
│   ├── App/                          # Entry point (--self-test), AppState
│   ├── Views/                        # Sidebar, ChatDetail, EmailThreadView, Calls, Settings
│   ├── Resources/                    # Assets.xcassets (AppIcon), PrivacyInfo.xcprivacy
│   ├── Info-macOS.plist
│   ├── Info-iOS.plist
│   ├── MultumChat.entitlements
│   └── MultumChat.AppStore.entitlements
└── scripts/                          # Node.js build/sign/notarize/test automation
```

---

## 3. Available `pnpm` Commands

| Command | Purpose |
|---|---|
| `pnpm run build:protocols` | Rebuild `MultumProtocols.xcframework` (WhatsApp, Telegram, Messenger, LinkedIn) via `gomobile`. |
| `pnpm run build:icons` | Generate macOS & iOS `AppIcon.appiconset` PNGs from `Design/AppIcon/MultumChat-master.png`. |
| `pnpm run build:tgcalls` | Download and unpack macOS `arm64` `ntgcalls` (`libntgcalls.dylib`) for Telegram P2P VoIP calls. |
| `pnpm run generate` | Run `xcodegen generate` to regenerate `MultumChat.xcodeproj` from `project.yml`. |
| `pnpm run build:app` | Build macOS Release (`MultumChat.app`). Uses Developer ID (`W37L5728Y6`) or `MULTUM_ALLOW_ADHOC=1`. |
| `pnpm run build:ios` | Build `MultumChat-iOS` for iOS Simulator (`--device` for physical iOS archive/device). |
| `pnpm run start` | Build and launch macOS `MultumChat.app` with clean personal DB (`multum.sqlite`). |
| `pnpm run start:demo` | Build and launch macOS `MultumChat.app` with isolated demo DB (`multum-demo.sqlite`, `--demo`). |
| `pnpm run test` | Run `swift test --package-path Packages/MultumKit` (`:memory:` DB) + macOS `--self-test` binary check. |
| `pnpm run test:sandbox` | Run `swift test --package-path Packages/MultumKit` with `/tmp` module/SPM caches and `--disable-sandbox` (for sandboxed environments; append `-- --filter <Name>` to target a suite). |
| `pnpm run test:ui` | Run macOS end-to-end UI tests against the built app. |
| `pnpm run release` | Build, Developer ID sign (`--options runtime --timestamp`), package DMG, notarize (`falcon-notary`), staple. |
| `pnpm run release:local` | Package signed local DMG without Apple notarization (`--skip-notarize`). |
| `pnpm run build:appstore` | Build, sign, and package Mac App Store `.pkg` (`BUILD_NUMBER=<n>` required). |
| `pnpm run build:appstore:check` | Local Mac App Store sandbox verification build. |
| `pnpm run clean` | Remove `build/` and `.build/`. |

---

## 4. Guidelines for Future AI Agents

- **Native protocols first; web DOM parsing only as last resort.** Always prefer direct native or reverse-engineered client protocols (IMAP/SMTP, MTProto/TDLib, WhatsApp Multi-Device, Microsoft Teams `chatsvc`, Google Chat Dynamite) over `WKWebView` DOM scraping (`WebSessionBridge`). Use web DOM parsing only as a last resort when no direct protocol or token extraction is feasible.
- **Never hardcode messenger switch-statements in UI or `MultumCore`.** Always query `ProviderRegistry.shared` and `ProviderDescriptor` (`brandColorHex`, `sfSymbolName`, `capabilities`, `authFields`).
- **Keep `MultumCore` platform-clean** (must compile for both `macOS 15+` and `iOS 18+` without AppKit-only or UIKit-only symbols unless guarded by `#if os(macOS)` / `#if os(iOS)`).
- **Run `pnpm run test` and `pnpm run build:ios` after every change** to verify both platforms and the Swift package test suite.
- **Always verify the macOS app build via `pnpm start`** (especially after adding/moving Swift files or modifying `MultumChat/` views/AppState; `swift test` alone only covers `MultumKit`).

- **Use `pnpm run test:sandbox -- --filter <Name>` for targeted runs inside the sandbox.** A full unfiltered `pnpm run test:sandbox` hangs on WebKit tests (`WebAccountDataStoreTests` / `Teams sign-in reads HttpOnly Skype and encoded Spaces bearer cookies`) due to blocked `~/Library/WebKit` writes and Mach/file sandbox extensions (`EPERM`), and LaunchServices-dependent tests (`GoogleChatNativeAPITests`, `TeamsChatServiceTests`) fail with `kLSDataUnavailableErr (-10813)`. Run the full suite outside the sandbox.

- **Verify messenger fixes end to end against the real account in the actual app.** Reproduce the reported scenario before changing code, then verify the resulting UI behavior and provider connection in the running updated app. Unit tests, synthetic WebViews, demo mode, and builds supplement this check; they do not replace it. If real-account verification is blocked (for example, by a locked session, Accessibility access, or interactive MFA), report the exact blocker and leave the fix explicitly unverified. Check whether macOS is locked both before and during UI verification; missing Accessibility windows while locked are not evidence that a dialog closed.
