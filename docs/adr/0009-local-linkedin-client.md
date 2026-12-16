# ADR 0009: Local LinkedIn Voyager client

Status: implemented; connected-account history validation awaits a fresh sign-in.

LinkedIn previously synchronized through DOM extraction. Its provider contained a
Voyager request scaffold and a fabricated outgoing-message result, not a working
API transport. LinkedIn now uses the linkedingo client embedded in the existing
Go XCFramework, without a Matrix service or a hosted proxy.

The existing interactive web sign-in remains responsible for Google authorization
and checkpoints. Automatic completion (or Done) validates the native API profile before closing the sign-in sheet, and triggers only after LinkedIn Messaging renders chat rows (or a stable empty shell) with no open OAuth popups. The native
client uses `li_at` and `JSESSIONID`, selected for the API host/path and isolated by
account UUID, with the same User-Agent used by web sign-in. A failed API validation
leaves sign-in open with a retryable Done action and does not save an authenticated account. Updated cookies are saved only if the
Keychain account still matches the session that produced them. Neither cookies nor
message bodies are logged. Dependency revisions and license notices are pinned.

Inbox and message history use cursor pagination, deduplication and stable native
identifiers. Conversation IDs preserve `li:<web-thread-id>`. History records keep
millisecond ordering, Unicode and line breaks, sender ownership, replies, subjects,
files, images, videos, voice messages, external animations and reaction summaries.
Signed media URLs stay in the native session behind stable opaque references.
Expired native media maps can be rebuilt through the API. Deleted, unavailable,
forwarded, call and unsupported rich content remains visible as text notices.
Shared-post cards currently show a notice rather than a reconstructed article card;
reactor summaries preserve counts and viewer ownership without inventing named peers.

Text/reply sends, file uploads, reactions and read markers use linkedingo. The
existing sync coordinator refreshes the inbox and selected conversation; a realtime
push connection is not enabled in this implementation. Full history pagination is
explicit: API errors, repeated cursors and timeouts fail synchronization rather than
silently presenting partial history as complete. The shared local-history loader
can reveal more than the initial 500 messages already persisted in SQLite.

Validation covers synthetic upstream-shaped messages and multiple history pages,
including overlaps, repeated cursors and subsecond ordering; Swift mapping tests
cover shared models and account/conversation ownership. The first connected-account
probe found that WebKit redirects to `/login/` and has no authenticated `li_at`
cookie. Existing Keychain cookies also failed authorization, so live history and
media correctness cannot be claimed until interactive sign-in completes again.
