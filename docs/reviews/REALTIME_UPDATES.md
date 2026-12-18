# Background update audit

Reviewed 2026-12-18. This is a source-code and automated-test audit; it does not certify live delivery against every signed-in account.

| Provider | Existing account transport | Sidebar without selecting a chat | Remaining limits |
| --- | --- | --- | --- |
| Telegram | Persistent MTProto client; message, reaction and user-status callbacks | Native persistence reloads conversations; presence updates the matching account row | Subject to server privacy and connection state |
| WhatsApp | whatsmeow Multi-Device socket; messages, reactions and presence callbacks | Same native persistence pipeline; presence subscriptions are per peer | Presence requires a subscription and server visibility |
| Messenger | messagix/whatsmeow embedded receiver and catch-up | Live sink saves to SQLite and calls the shared UI callback | Availability depends on encrypted-session/history recovery |
| Teams | Added per-account Trouter WebSocket registration and independent inbox/presence fallback | Receiver persists conversation snapshots and latest message/reactions, then calls the shared UI callback | Live server compatibility still needs account validation; inbox endpoint currently returns 50 chats; presence fallback is 15 seconds |
| LinkedIn | Voyager requests through local linkedingo bridge | Periodic sync; added rotating history checks even if preview/date is unchanged | No event stream is wired; not instant push |
| Google Chat | Direct Dynamite/REST requests | Same rotating periodic sync; per-account progress publishes before subsequent accounts finish | No WebChannel event receiver is wired |
| Zoom | OAuth REST requests | Same periodic sync | No webhook/WebSocket receiver is wired; token required |
| Email | Direct IMAP/SMTP | Periodic sender-grouped sync | IMAP IDLE is not implemented |

The generic coordinator now checks a bounded batch of five unopened chats per account per cycle, reserving rotating slots so reaction-only updates are not permanently skipped. Metadata and message-update progress are published independently of the completion of other accounts. Existing 15/60/180-second energy-aware cadence remains in force; periodic providers are not described as real-time push.

Teams uses push notifications as invalidations and reads chatsvc for authoritative latest content. Inbox polling falls back to four seconds while disconnected and performs a 60-second reconciliation while registered; presence polling is separate so unavailable presence endpoints cannot block messages. Error retry and thermal/Low Power backoff apply. Registrations and tokens are renewed by reconnecting; messages are never posted by this transport. Receivers are cancelled and awaited before a local account-history reset.
