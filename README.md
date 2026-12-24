# Multum Chat

**Multum Chat** is a native, local-first **macOS & iOS** unified messenger and email client designed for speed, low energy consumption, on-device Apple Silicon AI, and modular extensibility.

## License

Original author-owned materials are governed by the [Multum Chat Proprietary
License](LICENSE). Forks hosted within GitHub are permitted under its terms
and repository access controls. Forks outside GitHub and reuse of any part of
those materials in other free or commercial software require the author's
prior written approval. These restrictions also apply to AI agents and
AI-assisted reuse in other products.
Third-party licenses, previously granted rights, and applicable hosting-platform
permissions remain effective; see [third-party notices](docs/THIRD_PARTY_NOTICES.md)
and the exceptions in the license.

## Supported Platforms & Messengers

- **Apple Platforms**: macOS 15+ (Apple Silicon & Intel) and iOS 18+
- **Built-in Messengers (8)**:
  - **Email** (direct local IMAP4rev1 + SMTP over TLS via `Network.framework`, grouped by sender with RFC 5322 reply-thread linking)
  - **Telegram** (native MTProto transport + in-app P2P VoIP calls via `ntgcalls` on macOS `arm64`, `tg://` handoff on iOS)
  - **WhatsApp** (local Multi-Device companion session with per-account isolation, supports multiple accounts)
  - **Facebook Messenger** (direct local Lightspeed + encrypted Messenger protocol; web sign-in, Keychain-backed device keys and optional history PIN)
  - **LinkedIn** (local Voyager Messaging adapter)
  - **Microsoft Teams** (direct `chatsvc` protocol via `teams.cloud.microsoft` sign-in + silent renewal, AMS media/custom emoji reactions, and call links)
  - **Zoom** (Zoom Team Chat API + native `zoommtg://` audio/video meeting launch)
  - **Google Chat** (direct Dynamite protocol via `GoogleChatDynamiteClient` for personal & Workspace accounts + Meet calls)
- **Modular SPI**: Add new messengers (e.g., **Slack**, Discord, Signal) by dropping one `MessengerProvider` module into `Packages/MultumKit/Sources/MultumProviders/`.

## Key Features

- **Unified Messenger UI**: Left sidebar with personal & group chats tagged with crisp messenger badges and account labels; right detail pane with live chat bubbles or email reply-linked threads.
- **Email Sender Grouping + Reply Chains**: Incoming and outgoing emails with the same correspondent are grouped into one sender conversation, and linked into reply trees via `Message-ID`, `In-Reply-To`, and `References`.
- **Multi-Account + Per-Account Notification Toggles**: Add any number of accounts per messenger (e.g., WhatsApp Personal + WhatsApp Work) and toggle notifications individually per account.
- **Audio & Video Calls**: Integrated `AVFoundation` audio/video call overlay (`CallKit` on iOS), in-app Telegram P2P VoIP on macOS `arm64` via `ntgcalls`, and provider call handoff / local preview.
- **On-Device Apple AI (Neural Engine)**: Summarizes threads and suggests smart replies locally via Apple `FoundationModels` (when available) or `NaturalLanguage` — zero cloud telemetry.

## Quick Start

```bash
# 1. Fetch macOS Telegram VoIP runtime (`ntgcalls`) & generate icons/Xcode project
pnpm run build:protocols # Required after native bridge changes (including Messenger)
pnpm run build:tgcalls
pnpm run build:icons
pnpm run generate

# 2. Run unit tests + macOS app self-test
MULTUM_ALLOW_ADHOC=1 pnpm run test

# 3. Build & launch macOS app
MULTUM_ALLOW_ADHOC=1 pnpm run start

# 4. Build iOS Simulator target
pnpm run build:ios
```

See [AGENTS.md](AGENTS.md), [docs/specs/BUSINESS_REQUIREMENTS.md](docs/specs/BUSINESS_REQUIREMENTS.md), and [docs/specs/ARCHITECTURE.md](docs/specs/ARCHITECTURE.md) for complete documentation.
