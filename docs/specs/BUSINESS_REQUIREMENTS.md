# Business Requirements Document (BRD): Multum Chat

- **Product**: Multum Chat
- **Platforms**: macOS 15+ (Universal: Apple Silicon & Intel), iOS 18+
- **Bundle Identifier**: `enotix.MultumChat`
- **Status**: Approved / Updated v1.2 (2026-12-30)

---

## 1. Vision & Core Objectives

Multum Chat consolidates personal and work communications across major messaging platforms and email into a single, fast, privacy-respecting native Apple application. Unlike Electron-based aggregators, Multum Chat operates **locally on-device** with zero mandatory external relay servers, minimizing RAM/CPU/battery consumption and leveraging Apple Silicon's Neural Engine (ANE) and on-device Speech recognition for local intelligence.

---

## 2. Functional Requirements

### FR-1: Supported Platforms & OS Versions
- Native **macOS** application (macOS 15 Sequoia and newer, including macOS 26/27).
- Native **iOS** application (iOS 18 and newer, including iOS 26/27).
- Shared domain logic (`MultumCore` + `MultumProviders`) and adaptive SwiftUI multiplatform UI (`NavigationSplitView`).

### FR-2: Local-First Operation (Zero / Minimal External Server)
- All messages, conversations, account metadata, and full-text search indexes are stored locally on the user's device in SQLite WAL (`multum.sqlite`) + Apple Keychain.
- **Email**: Direct TLS connections to user-configured IMAP4rev1 and SMTP servers using Apple `Network.framework`.
- **Native Go Protocol Bridges (`MultumProtocols.xcframework`)**: Direct on-device **WhatsApp Multi-Device** (`whatsmeow`), **Telegram MTProto** (`gotd/td`), **Facebook Messenger** (`messagix` + `whatsmeow`), and **LinkedIn Voyager** (`linkedingo`) clients persisted locally per account without intermediary Multum relay servers.
- **Direct Client Protocols & Official APIs** (Teams `chatsvc`, Google Chat Dynamite / Workspace, Zoom): Direct OAuth2 PKCE, `chatsvc`, and Dynamite API transport from the client device without an intermediary Multum server.
- **Web Sign-In & Fallback (`WebSessionBridge`)**: Isolated per-account `WKWebsiteDataStore.nonPersistent()` browser sessions for interactive sign-in cookie/token capture (Teams, LinkedIn, Facebook, Google Chat personal) and DOM fallback only when direct protocol tokens are unavailable.

### FR-3: Day-1 Supported Messengers (8 Platforms)
1. **Email** (`email`) — IMAP/SMTP (`Network.framework`)
2. **Telegram** (`telegram`) — Native MTProto (`gotd/td` in `MultumProtocols.xcframework`) + `ntgcalls` P2P VoIP on macOS `arm64`
3. **WhatsApp** (`whatsapp`) — Native Multi-Device protocol (`whatsmeow` in `MultumProtocols.xcframework`)
4. **Facebook Messenger** (`facebook`) — Direct local Lightspeed/native mailbox transport and encrypted Messenger transport via `messagix` + `whatsmeow`; WebView is used for sign-in and user-confirmed encrypted-history recovery.
5. **LinkedIn** (`linkedin`) — Direct local Voyager API transport using embedded `linkedingo`. Isolated web sign-in supplies per-account session cookies; conversation/message sync, reactions, read markers, text/reply sending, file uploads and media downloads use the native client.
6. **Microsoft Teams** (`teams`) — Direct `chatsvc` protocol (`teams.cloud.microsoft/api/chatsvc/...`, `skypetoken` + `authtoken` captured via web sign-in and silent renewal) + optional Microsoft Graph OAuth2
7. **Zoom** (`zoom`) — Zoom Team Chat API + native meeting launch
8. **Google Chat** (`googleChat`) — Direct Google Chat Dynamite protocol (`GoogleChatDynamiteClient`) for personal & Workspace accounts (with OAuth2 / web sign-in cookies and `WebSessionBridge` fallback)

### FR-4: Audio & Video Calls
- Users can initiate **audio** and **video** calls directly from the inline chat detail header for any provider whose `ProviderCapabilities` includes `.audioCalls` or `.videoCalls`.
- **Standalone Call Presentation**:
  - On **macOS**, both audio and video calls open in a dedicated, resizable standalone window (`CallWindowController`), allowing the user to keep browsing and replying in chats during a call.
  - On **iOS**, active calls present via a `.sheet` integrated with `CallKit` (`CXProvider`).
- **Telegram Native Two-Way P2P Audio & Video (`macOS arm64` via `ntgcalls`)**:
  - Full-duplex 48 kHz mono audio powered by `AVAudioEngine` with Apple `VoiceProcessingIO` (hardware AEC, AGC, ducking) and `VoiceNoiseAndEchoSuppressor` (80 Hz Butterworth HPF, adaptive noise suppression, far-end NLP residual echo suppression), paced at 10 ms (`480`-sample) external frames.
  - Real-time optional **Joke** voice effect (`OctavePitchShifter`) preserving 1:1 speech timing.
  - Two-way 16:9 (`1280x720`) camera capture and remote I420 -> `BGRA8888` video decoding respecting `ntg_video_rotation` (`0`/`90`/`180`/`270` degrees) with local PiP preview.
  - Automatic outgoing unreachable/unanswered timeout (`20s` waiting / `60s` ringing) and peer termination handling.
- **Call Controls**:
  - Split controls for **Mute** (microphone only), **Camera On/Off**, **Speaker** (remote audio output), and **Mute All / Resume** (simultaneous audio/mic/camera pause), plus **End Call** and optional native deep-link handoff (`tg://`, `zoommtg://`, `https://meet.google.com/...`, `teams.microsoft.com`).

### FR-5: Unified Chat List, Navigation & Layout
- **Left Sidebar**:
  - Top bar with expandable search (a search icon to the left of the `All` and `Unread` filter chips expands cleanly across the sidebar width on activation) backed by local SQLite FTS5.
  - Quick filter chips (`All`, `Unread`, and dynamic messenger filters) plus an `Archived` folder row when archived chats exist.
  - **Archived chats policy**: Archived conversations must **not** be background-synced or have their messages/media prefetched automatically across any provider; they are refreshed only when the user explicitly opens the `Archived` folder or selects an archived chat.
  - Persistent top-left macOS toolbar controls (sidebar toggle and Settings / Add Account controls stay visible during loading and sync).
  - Each chat row displays:
    - Color-coded & branded messenger icon badge (`MessengerBadgeView`) and avatar.
    - Chat title (stable group name for group chats; `sender: preview` attribution for group message previews), unread badge, localized timestamp, and preview.
    - When the latest message(s) form a photo/video gallery (per `MediaGalleryGrouper`), the sidebar chat row preview displays up to **5** evenly sampled thumbnails of that gallery; if the gallery has more than 5 items, the total count is shown in parentheses `(N)`.
    - Account label pill when multiple accounts exist for the same messenger (e.g., `WhatsApp · Personal` vs `WhatsApp · Work`).
- **Right Detail Pane**:
  - Clicking a chat opens its message stream cleanly without duplicate "Multum Chat" chrome headers.
  - Compact inline header showing chat icon/avatar, title, and single-line action buttons starting with **In-Chat Search** (first icon in the header; clicking expands a search input field across the header, matching the sidebar contact search UX), followed by **Audio Call**, **Video Call**, **Move to Archive / Unarchive**, **Auto-Translate**, **AI Summary** (`Summarize conversation with Apple On-Device Intelligence`), and **Show chat suggestions**.
  - Standard chats render incoming/outgoing bubbles, group sender attribution, unified reply quotes, and message reactions across all messengers (including Google Chat).

### FR-6: Email Sender Grouping & Reply-Chain Linking
- **Sender Grouping**: Emails from the same sender (normalized email address) are grouped into a single conversation row in the left sidebar rather than flooding the chat list with separate rows per subject.
- **Reply-Chain Linking**: Inside an email conversation on the right, messages belonging to the same reply chain (matched via RFC 5322 `Message-ID`, `In-Reply-To`, `References`, and fallback normalized subject `Re:`/`Fwd:`) are visually grouped into linked threads with parent-child reply connectors and an inline **"Reply"** action.

### FR-7: Multi-Account Management & Editing
- In **Settings -> Accounts**:
  - Users can add new accounts by choosing any registered messenger from a dynamic list, edit existing accounts (display name, credentials/tokens, re-link session), or delete accounts.
  - For personal Facebook Messenger accounts, web sign-in captures the session and closes only after **Done**. Conversation and message sync use the direct native client, with stable `fb:<thread-id>` identifiers preserving existing local history. For encrypted history, **Restore encrypted history** opens the official Facebook recovery flow, including phone/code approval when Meta offers it. Confirmed web backup keys are imported only after a native archive fetch successfully decrypts messages; web login alone is insufficient. The app must never collect PIN inputs or recovery codes from the web page. The encrypted-device SQLite snapshot and backup keys live in per-account Keychain; the device database operates in memory. Unavailable history produces an explicit error, and native sync must never silently fall back to DOM extraction or import encrypted placeholders.
  - Users can add **multiple accounts of the same messenger type** (e.g., 2+ WhatsApp accounts, 3+ Email accounts, 2+ Telegram accounts).
  - Each account row has an independent **Notifications Toggle (`Toggle`)** directly in the accounts list; when disabled, `NotificationCoordinator` suppresses system notifications for that account while continuing background sync.

- **LinkedIn web sign-in**: Keep the sign-in sheet open throughout Google authorization and LinkedIn challenges. OAuth popups use child WebViews in the same account data store and retain their opener; closing a child must not close the sign-in sheet. Completion occurs automatically (or via **Done**) only after returning to LinkedIn Messaging with rendered chat rows (or a stable empty Messaging shell), no open OAuth popups, and unexpired LinkedIn `li_at` and `JSESSIONID` cookies; Google and guest cookies alone never qualify. Both automatic and manual completion validate the native API profile before saving or closing. On API failure or 401, keep the window open with an explanation and allow retrying with **Done** (or automatically retry if new session cookies arrive). Select cookies for the LinkedIn API host/path and preserve the browser User-Agent for API requests. Message history is fetched through native API pagination, deduplicated by message URN and stored locally with millisecond timestamps. Older locally synced history remains accessible beyond the initial 500-message UI window. Unsupported or unavailable message content must remain visible as an explicit notice, never disappear silently.

### FR-8: Messaging Composer, Optimistic Delivery & Read Sync
- **Composer Ergonomics**:
  - Selecting a chat automatically focuses the message input field.
  - Supports pasting clipboard images directly via `Cmd+V` (macOS) / Paste (iOS) into pending attachments.
- **Optimistic Local Send & Retry**:
  - Across **all** messengers, sending text messages or attachments inserts the outgoing message locally immediately (`deliveryStatus = .sending`), transitions to `.sent` upon provider completion, or displays `.failed` with a **Retry** action if delivery fails. Server confirmation must preserve the original local message UUID and replace any concurrent server echo atomically so the message does not disappear or recreate its bubble.
- **Optimistic reactions**: Update the visible reaction before disk or network work. Serialize rapid changes for each message, preserve them across stale sync snapshots, and roll back only the current user’s reaction to the last confirmed value on failure while showing an error banner. Unsupported actions and missing credentials must return errors rather than report success.
- **Scroll-driven older history**: Reaching the top of a chat through a user scroll requests earlier messages, including direct native transports with no web login URL. Immediately show animated dots at the top and the chat-header spinner. Read cached pages through the independent read connection and run remote pagination at user-initiated priority, independently of inbox/background refreshes. Incoming older native pages bypass the ordinary persistence queue, extend the visible history window, and preserve the reader's viewport. Keep loading until the page arrives or the request fails; unrelated live updates cannot dismiss it. Report network failures as retryable errors rather than an end-of-history marker. Joined chats use one chronological SQLite cursor (timestamp plus message UUID) across all member conversations and page each remote source with its own cursor. A single-source page must never replace the merged stream; bounded refreshes must retain previously loaded older rows. Preserve the visible message/gallery target during prepend and regrouping rather than scrolling to the first loaded message.
- **Targeted history refresh (all providers and accounts)**:
  - An unread increase or newer/changed inbox activity starts a background fetch for that specific conversation immediately, independently of the periodic account sweep and whether the conversation is selected. Repeated signals during a fetch coalesce into one follow-up fetch.
  - Selecting or clicking an already selected chat displays cached SQLite history immediately and independently requests fresh messages/reactions. Joined chats refresh every underlying conversation. Show loading state while fetching; preserve visible history throughout refresh and on network failure.
  - Across all providers, read-state clearing triggers when `unreadCount > 0`. Entering a chat with `unreadCount > 0` immediately clears the sidebar unread badge and dispatches `markConversationRead` upstream. Failed upstream calls restore the unread state. Live-only transports use their native delivery/recovery mechanism rather than substituting an empty provider snapshot for history.
- **Real-Time & Scroll-Aware Read State**:
  - Incoming messages in an open chat are marked read and synced upstream (`markConversationRead`) only when actually visible in the scroll viewport (if the user is scrolled up reading history, unread count is preserved until scrolled to the bottom).
  - Telegram supports real-time bidirectional read state updates from other logged-in devices (`OnInboxRead` / `OnOutboxRead`).

### FR-9: Localized Message Timestamps
- `MessageTimestampFormatter` renders timestamps consistently in both chat message bubbles and the attachment preview viewer using the user's device locale and timezone:
  - Within the last 24 hours: time only (e.g., `14:05`).
  - Older than 24 hours and under 1 year: localized day + short month + time.
  - 1 year or older: localized day + short month + year + time.

### FR-10: Media Player, Gallery Previewer, Context Actions & Voice Messages
- **Provider-independent media**: All messengers, including Teams, use the same image bubbles, inline video player and gallery as Telegram on macOS and iOS. Classify media by MIME type with a filename-extension fallback; provider file labels must not replace supported media viewers.
- **Media loading**: Automatically fetch images and animated TGS stickers when their message rows appear, including older history outside the recent-message prefetch window and messages from any member of a joined chat. TGS stickers with an unknown size or a size up to 2 MB load independently of the automatic video download setting. Videos follow the shared video download setting (default 50 MB; 0 disables automatic video downloads). Videos with unknown size or known oversized videos remain available through an explicit download action. Show progress and errors with manual retry; automatic fetching must not open the gallery. Inline playback follows the separate Auto-play videos setting. Repeated synchronization must preserve attachment identity and existing downloaded files, so active players do not reset or re-enter loading when unchanged messages refresh. Removed or replaced attachments must not inherit stale cached media.
- **MP4 Video Player**: Video attachments render with an interactive inline MP4 player directly in chat bubbles rather than plain file cards.
- **Standalone Media Gallery Previewer**: Opening an image or video opens `AttachmentPreviewSheet` (`AttachmentPreviewWindowController` on macOS) displaying file size and localized timestamp, supporting **Left / Right arrow keys** on macOS and **swipe gestures** on iOS to navigate across media in the conversation.
- **File Attachment Context Menu**: Non-media file cards keep bubbles clean by placing **View**, **Open**, and **Save** actions in the item's context menu.
- **Voice Messages**: Audio voice notes render with a waveform playback bar (`VoiceMessagePlayer`) and one-tap **on-device speech transcription** (`VoiceTranscriptionService` using Apple `Speech` + `NaturalLanguage`).

### FR-11: Modular Extensibility (Future Messengers e.g. Slack)
- Adding a new messenger (such as **Slack**, Discord, Signal, BiP, or iMessage bridge) must require:
  - Creating one isolated provider module conforming to `MessengerProvider`.
  - Registering it in `ProviderBootstrap`.
  - Zero modifications to `MultumCore`, `SQLiteStore`, or SwiftUI view switch statements.

### FR-12: Message Translation & Auto-Translation
- **Manual Translation**: Users can translate individual messages (including emails in `EmailThreadView`) from the message context menu via Apple's on-device `Translation` framework, with `Show Original` / `Show Translation` toggles.
- **Per-Chat Auto-Translation**: Users can enable/configure a source and target language pair per conversation (`ChatAutoTranslateSheet` popover) persisted in SQLite (`autoTranslateLanguage`). `ChatAutoTranslationWorker` translates incoming messages in the background and caches translations locally.
- **HTML-Preserving Email Translation**: HTML emails are translated node-by-node (`HTMLTranslator`) so tags, styles, images, and layout remain intact like browser page translation. Email subjects are translated alongside message bodies and shown in the thread header unless `Show Original` is selected.

### FR-13: Forwarding, Drag-and-Drop & Auto-Forward Rules
- **`ForwardPickerSheet`**: Multi-recipient forwarding dialog with provider filter chips, HTML-stripped email preview text (decoding named and numeric entities and removing zero-width padding), and an **"all incoming messages"** auto-forward checkbox whose rule changes persist only when clicking **Forward**.
- **Drag-and-Drop Forwarding**: Messages and emails (both individual email cards and thread headers) can be dragged onto sidebar chat rows (including email and joined chats) and **favorite chat avatars** (`Shift` sends immediately).
- **Source Attribution & Email Forward Rules**: Forwarded incoming messages include the source chat title at the beginning (`<source>:\n<body>`). Outgoing messages omit source attribution. Forwarding from **email → email** uses a standard email forward header (`---------- Forwarded message ----------`, `From:`, `Subject:`).
- **Translated Forwarding**: When a message has a cached translation, forwarding and drag-and-drop use the translated body and translated subject by default.

### FR-14: Calendar Reminders, Bot Interactions & Provider Enhancements
- **Additional Providers**: Ongoing integration of **Slack**, **Discord**, and **BiP** (draft native protocol) alongside the 8 core platforms.
- **Telegram Bots & Mini Apps**: Inline bot keyboard buttons and Web App (Mini App) support.
- **Calendar & Reminders**:
  - **Sources & Active Accounts**: Aggregates events for the next 30 days from **active**, non-demo accounts whose provider conforms to `CalendarEventProviding` (Teams, Google Chat, Email). Inactive accounts (`!isActive`) are excluded from both event display and background/manual calendar synchronization; deactivating an account immediately removes its events and issues from the agenda.
  - **Durable Cache & Refresh**: Persists per-account calendar snapshots in SQLite with a 5-minute freshness window (including empty calendars) so cached events render immediately before network fetches. Background refresh runs while active so reminders fire without opening the calendar popup; manual refresh bypasses cache freshness. Per-account fetch errors are shown in a localized issues banner without clearing other accounts' events.
  - **Agenda UI & Emphasis**: Events are grouped by day (`Today`, `Tomorrow`, or localized date). Past events and future days are dimmed (`.subdued`), with desaturated provider icons for past events (`end <= now`); ongoing non-all-day events are highlighted in red (`.ongoing`), the next upcoming non-all-day event within 15 minutes in yellow (`.soon`), and later today's next event in accent color (`.next`). Event details display metadata, HTML-stripped descriptions, and validated HTTPS `joinURL` / `sourceURL` links only.
  - **Floating Reminders (macOS)**: User-toggleable (`Show reminders`, enabled by default) draggable floating stack for non-all-day events: shows a **yellow** card starting 15 minutes before the event, upgrades to a **red** card once started, and automatically dismisses when the event ends.
- **Teams & Reactions**: Multi-reaction flow, Teams reaction mapping, Teams sticker picker and rendering, meeting recap / Play cards, and channel thread replies with quotes.
- **Read State & Mentions**: Authoritative email read-state sync from external clients and `@` badge for unread mentions and replies.

---

## 3. Non-Functional Requirements

### Search Flow & Scoping
- Search executes **non-blocking** so typing never stalls the main thread.
- Matches are staged and ranked in order:
  1. Chats where any word in the title **starts with** the typed query (highest priority).
  2. Direct contact names (`!isGroup`: title, sender address, subtitle, account display name — including transliteration/fuzzy matching).
  3. Group chat names (`isGroup`: title — including transliteration/fuzzy matching).
  4. Today's messages (matching preview with `lastMessageAt` on the current day).
  5. Background full-history SQLite FTS5 matches (executed in a detached `.utility` task and merged in once complete).
- Stale results from earlier keystrokes are cleared immediately on every input change (`ftsMatchIDs = nil` and previous task cancellation with 300ms debounce).
- **Archived scoping**: Archived chats are excluded from main search. Only when the user opens the **Archived** section does search run inside Archived using the same staged flow.
- **Filter scoping**: When `All`, `Unread`, or a specific provider filter is selected, search is restricted strictly to chats matching that active filter.

### In-Chat Search (Chat Detail Pane)
- **Header Entry Point**: The **Search** icon (`magnifyingglass`) is the **first** action button in the chat detail header bar across macOS 15, macOS 26+, and iOS inline headers. Clicking it expands a capsule search input field (matching the sidebar contact search style and collapse behavior via `xmark.circle.fill` or `Escape` on macOS).
- **Independent State, Debounce & Cancellation**: In-chat search maintains state completely independent from the sidebar search. It uses the same **300ms** debounce rules as contact search (`AppState.searchText`). Any character addition, deletion, close, or chat switch immediately cancels the in-flight search task and discards stale results from either phase so searches never queue up; only the latest query executes.
- **Results Presentation**: While the query is non-empty, matching messages replace the regular chat message list, ordered oldest-to-newest (newest at the bottom, matching the regular chat stream). Empty query while expanded keeps the normal chat stream visible. Closing/clearing search restores the normal chat stream.
- **Two-Phase Search & Merge**:
  1. **Local Cache Phase**: First searches locally cached messages in SQLite (`messages_fts` / `SQLiteStore.searchMessages(in:queries:limit:)`, matching sender name, subject, and body with `ChatSearchMatcher` expanded queries, limit 100) scoped to the selected conversation (including all member conversations of a joined chat) and displays cached results immediately.
  2. **Provider API Phase**: Runs an optional provider-level message search (`MessengerProvider.searchMessages(account:conversation:query:limit:credentials:)`) across active, non-demo member account(s) (limit 50 per source) while displaying a subtle loading indicator. Unique remote results are merged with cached results, deduplicated by `(accountID, remoteID)`, and ordered newest-first. Providers that do not implement remote search cleanly return `[]` without erroring; if a provider API call fails after local hits are shown, local hits remain visible.
- **Jump to Message**: Clicking a search result message closes search mode, reveals the message's source conversation (clearing any joined-provider filter that would hide it), scrolls the conversation directly to that message (loading surrounding cached context via `revealQuotedMessage` if the message is older than the currently displayed window; for remote-only hits, upserting the message into SQLite first), and briefly highlights it. Email conversations fall back to exiting search mode into the thread view for that message.
- **Localization**: All new UI labels, placeholders, tooltips, and empty-state strings are routed through `L(...)` across all 12 supported locales.

### NFR-1: Resource Efficiency
- Idle memory footprint target: < 120 MB on macOS, < 60 MB on iOS when web sessions are suspended.
- Native Go socket/protocol sessions for WhatsApp, Telegram and Facebook Messenger, direct `NWConnection` for Email, and lazy-loaded `WKWebView` bridges (`WebSessionBridge`) for web-only providers rather than keeping headless browser tabs open for all platforms.
- `SyncCoordinator` adapts polling cadence to `ProcessInfo.processInfo.isLowPowerModeEnabled` and `ProcessInfo.processInfo.thermalState`.

### NFR-2: Apple Silicon Neural Engine & On-Device Speech (Apple AI)
- `LocalIntelligenceEngine` uses on-device Apple AI (`FoundationModels` / `SystemLanguageModel` on supported OS/hardware, falling back cleanly to Apple `NaturalLanguage` framework) for one-tap conversation summaries and up to 3 contextual smart-reply suggestions.
- `VoiceTranscriptionService` uses on-device `SFSpeechRecognizer` + `NaturalLanguage` so audio transcription stays local.
- Zero user data leaves the device for AI or speech inference.

### NFR-3: Security & Privacy
- All credentials, IMAP/SMTP passwords, OAuth tokens, and session cookies stored per-account in Apple Keychain (`kSecClassGenericPassword`).
- Hardened Runtime + Developer ID signing + Apple Notarization for direct macOS DMG distribution, and App Sandbox entitlements for Mac App Store / iOS distribution.

### NFR-4: Visual Identity
- App Icon: Simple, bright, catchy, unique **tripled multicolored letter M** (`Design/AppIcon/MultumChat-master.png`).

### NFR-5: Complete & Immediate Localization
- Every user-facing element in the application — window/popup titles, buttons, tabs, settings sections and descriptions, context menus (chat cards, messages, attachments), hover tooltips, spinner/sync status hints, system notifications, alerts, error banners, Contact/Group Info field labels and known enum values, and accessibility labels — **must** be routed through `L(...)` with keys present in **all** 12 supported locales (`en`, `ru`, `be`, `uk`, `de`, `fr`, `es`, `pt`, `pl`, `tr`, `ar`, `zh-Hans`).
- Whenever a new UI string or error message is added, its translations must be added to **all** 12 `Localizable.strings` files immediately in the same change — never deferred or added to only one or two locales.
- System-provided controls whose labels are owned by the OS (e.g., `NavigationSplitView`'s sidebar toggle tooltip) are documented exceptions; all app-owned strings must honor the selected in-app language immediately without requiring a system language change.
