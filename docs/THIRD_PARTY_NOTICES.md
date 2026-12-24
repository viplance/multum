# Third-party protocol components

The embedded Go framework now includes `go.mau.fi/mautrix-meta/pkg/messagix` from
[mautrix/meta](https://github.com/mautrix/meta), pinned by `NativeBridges/MultumProtocols/go.mod`
and `go.sum` (initial integration: commit `9c0fb8f3371b8e157d690b77436267b8b88a2cf8`).
The library is licensed under GNU AGPL version 3 or later. Its [license](licenses/mautrix-meta-AGPL-3.0.txt)
and [upstream additional permissions](licenses/mautrix-meta-LICENSE.exceptions) are included here.
The application's [proprietary license](../LICENSE) covers only original
author-owned materials provided under that license. It does not replace the
licenses of linked dependencies or restrict rights granted by their licensors.
The proprietary notice does not authorize distribution of a combined work in
conflict with applicable copyleft obligations; any necessary separate upstream
permissions must be obtained before such distribution.

Messenger's `whatsmeow` transport is licensed under MPL 2.0. Additional dependencies and
versions are listed in the Go module files; their upstream notices remain applicable.

The Messenger integration embeds the client packages in-process. It does not run or
connect to a Matrix bridge service or a Multum relay server.

LinkedIn uses `go.mau.fi/mautrix-linkedin/pkg/linkedingo` from
[mautrix/linkedin](https://github.com/mautrix/linkedin), pinned to commit
`ad18a08e7ff27de9d67a252bc102d71988302609` in the Go module files.
It is licensed under [GNU AGPL version 3 or later](licenses/mautrix-linkedin-AGPL-3.0.txt);
[upstream additional permissions](licenses/mautrix-linkedin-LICENSE.exceptions) are
included without assuming that exceptions granted to named third parties apply to Multum.
Only the client package is embedded locally; no Matrix service or external LinkedIn
proxy receives account sessions or messages.
