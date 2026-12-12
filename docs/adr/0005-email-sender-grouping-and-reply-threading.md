# ADR 0005: Email Sender Grouping & Reply-Chain Threading

- **Status**: Accepted
- **Date**: 2026-12-12

## Context
Traditional email clients list every email subject as a separate row, cluttering a unified messenger sidebar. Users want email contacts to behave like chat contacts on the left, while preserving structured email reply chains on the right.

## Decision
1. **Sidebar Grouping by Sender**: `EmailProvider` and `EmailThreadingEngine.canonicalSenderKey(from:)` group incoming and corresponding outgoing emails by normalized sender address (`Conversation.senderAddress`). Every unique correspondent appears once per Email account in the left sidebar.
2. **In-Chat Reply Linking**: `EmailThreadingEngine.buildThreads(from:)` links messages within a sender's conversation into `EmailThread` trees using RFC 5322 headers (`Message-ID`, `In-Reply-To`, `References`) and a fallback normalized subject key (stripping `Re:`, `Fwd:`, `Aw:`, etc.).
3. **UI Representation**: `EmailThreadView` renders each thread with a clear subject header, chronological reply tree indentation, visual vertical connector lines, and a per-thread "Reply" button that populates `In-Reply-To` and `Subject: Re: ...`.

## Consequences
- **Positive**: Clean messenger-like sidebar combined with full RFC 5322 thread fidelity in the detail pane.
- **Negative**: Bulk newsletters from one address share a single sidebar entry; mitigated by clear thread dividers inside the detail pane.
