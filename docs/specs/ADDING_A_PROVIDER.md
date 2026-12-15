# Adding a New Messenger Provider (e.g., Slack)

Multum Chat is designed so any AI agent or developer can add a new messaging platform (such as **Slack**, Discord, Matrix, or Signal) in **~10 minutes** without modifying `MultumCore`, `SQLiteStore`, or any SwiftUI views.

---

## Step-by-Step Guide

### Step 1: Create the Provider Folder
Create a new folder under `Packages/MultumKit/Sources/MultumProviders/`:

```text
Packages/MultumKit/Sources/MultumProviders/Slack/
└── SlackProvider.swift
```

### Step 2: Define the `ProviderID` Extension & Implement `MessengerProvider`

```swift
import Foundation
import MultumCore

public extension ProviderID {
    static let slack = ProviderID(rawValue: "slack")
}

public struct SlackProvider: MessengerProvider {
    public let descriptor = ProviderDescriptor(
        id: .slack,
        displayName: "Slack",
        shortName: "SL",
        brandColorHex: "#4A154B",
        sfSymbolName: "number.square.fill",
        authStrategy: .oauthPKCE,
        authFields: [
            AuthFieldDescriptor(key: "workspace", label: "Workspace URL", placeholder: "acme.slack.com", isSecret: false, isRequired: true),
            AuthFieldDescriptor(key: "token", label: "User/Bot Token (xoxp-/xoxb-)", placeholder: "xoxp-...", isSecret: true, isRequired: true)
        ],
        capabilities: [.directMessages, .groupChats, .audioCalls, .videoCalls, .reactions, .attachments],
        unofficialProtocolNote: nil,
        webLoginURL: URL(string: "https://slack.com/signin")
    )

    public init() {}

    public func authenticate(account: Account, credentials: AccountCredentials) async throws -> AuthResult {
        guard let token = credentials.secrets["token"], !token.isEmpty else {
            throw ProviderError.missingCredentials("Slack token is required.")
        }
        // Call https://slack.com/api/auth.test locally via URLSession
        return AuthResult(isAuthenticated: true, accountIdentifier: account.accountIdentifier, updatedSecrets: credentials.secrets)
    }

    public func syncConversations(account: Account, credentials: AccountCredentials) async throws -> [Conversation] {
        // Call https://slack.com/api/conversations.list directly from client device
        return []
    }

    public func syncMessages(account: Account, conversation: Conversation, credentials: AccountCredentials) async throws -> [Message] {
        // Call https://slack.com/api/conversations.history
        return []
    }

    public func sendMessage(account: Account, conversation: Conversation, body: String, replyTo: Message?, subject: String?, credentials: AccountCredentials) async throws -> Message {
        // POST https://slack.com/api/chat.postMessage
        Message(
            conversationID: conversation.id,
            accountID: account.id,
            providerID: .slack,
            remoteID: UUID().uuidString,
            senderID: account.accountIdentifier,
            senderName: account.displayName,
            body: body,
            timestamp: Date(),
            isOutgoing: true,
            replyToMessageID: replyTo?.remoteID
        )
    }

    public func initiateCall(account: Account, conversation: Conversation, mediaKind: CallMediaKind, credentials: AccountCredentials) async throws -> CallSession {
        // Launch Slack Huddle deep link or native CallEngine session
        CallSession(
            accountID: account.id,
            providerID: .slack,
            conversationID: conversation.id,
            peerName: conversation.title,
            mediaKind: mediaKind,
            state: .dialing,
            externalLaunchURL: URL(string: "slack://channel?id=\(conversation.remoteID)")
        )
    }

    public func disconnect(account: Account) async {}
}
```

> **Optional SPI methods (`markConversationRead` & `sendAttachment`)**:
> `MessengerProvider` includes default implementations for `markConversationRead(account:conversation:messages:credentials:)` (no-op) and `sendAttachment(account:conversation:fileURL:caption:replyTo:subject:credentials:)` (constructs a local outgoing `Message` with a `MessageAttachment`). Override them when your provider supports remote read-state sync or native file upload.

### Step 3: Register in `ProviderBootstrap.swift`
Open `Packages/MultumKit/Sources/MultumProviders/ProviderBootstrap.swift` and add one line inside `registerAll(into registry: ProviderRegistry)`:

```swift
registry.register(SlackProvider())
```

### Step 4: Verify Automatically
Run:
```bash
MULTUM_ALLOW_ADHOC=1 pnpm run test
pnpm run build:ios
```

Because `AddAccountSheet`, `ChatSidebarView`, `MessengerBadgeView`, `SQLiteStore`, and `NotificationCoordinator` all query `ProviderRegistry.shared` dynamically:
- **Slack** immediately appears in Settings -> Add Account.
- Multiple Slack workspaces can be added independently.
- Per-account notification toggles work automatically.
- Local FTS5 search and Apple AI summaries work automatically.
