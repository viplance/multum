# Third-party protocol components

The embedded Go framework now includes `go.mau.fi/mautrix-meta/pkg/messagix` from
[mautrix/meta](https://github.com/mautrix/meta), pinned by `NativeBridges/MultumProtocols/go.mod`
and `go.sum` (initial integration: commit `9c0fb8f3371b8e157d690b77436267b8b88a2cf8`).
The library is licensed under GNU AGPL version 3 or later. Its [license](licenses/mautrix-meta-AGPL-3.0.txt)
and [upstream additional permissions](licenses/mautrix-meta-LICENSE.exceptions) are included here.
The application's MIT source license does not replace the licenses of linked dependencies.

Messenger's `whatsmeow` transport is licensed under MPL 2.0. Additional dependencies and
versions are listed in the Go module files; their upstream notices remain applicable.

The Messenger integration embeds the client packages in-process. It does not run or
connect to a Matrix bridge service or a Multum relay server.
