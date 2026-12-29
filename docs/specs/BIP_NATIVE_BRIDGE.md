# BiP native transport research

Status: experimental QR companion bridge implemented; real-account verification is pending.
Independent phone/SMS registration is **not implemented**. The QR bridge still needs the
paired mobile client online and must not be described as independent mobile access.

## Evidence

The official Android APK was downloaded on 2026-12-29 from the link on
[BiP's Android download page](https://bip.com/en/download/android/):
`https://media.bip.com/BiP_Android.apk`.

- Package: `com.turkcell.bip`.
- Manifest version: `5.7.40`, version code `5740`.
- Size: 395,790,410 bytes.
- SHA-256: `9ca4c801616a0f575307fb1bf462991f35c9b55aee6b3f975d5a7be214810777`.
- Analysis: DEX type/method references, selected JADX decompilation, and native library inventory.
- No decompiled third-party source, APK, real account token, or device identity is checked in.

Android contains `org.jivesoftware.smack.tcp.XMPPTCPConnection`, but uses a custom
`TimsXMPPConnection` subclass (`o.yss` in this build). Its configured port is 443
(`o.p8m.D`). It wraps binding in BiP authentication XML; a generic XMPP client with
an arbitrary username/password is insufficient. Transport setup is in `o.mpi`.

The APK also contains `com.turkcell.bip.xmpp` message processors, delivery receipt
handling, `org.webrtc.PeerConnection`, Jitsi Meet SDK, OkHttp/Retrofit, Protobuf and
`libsignal_jni.so`. Library presence is not proof of an active network path.
Calling and Signal session processing are outside this bridge's implemented capabilities.

`com.turkcell.tunnel.entity.request.GetChatListRequestEntity` carries `direction`,
`timestamp` and `isArchive`. `ConversationHistoryRequestEntity` describes the
history request. These corroborate the companion tunnel implemented by Android.

The installed desktop client's locally cached public JavaScript was used to establish
the *companion* wire framing, request events, authorized sign-in session format,
and interoperable tunnel encryption. This is separate evidence from the Android
mobile transport and must not be mistaken for a mobile registration implementation.

## Implemented QR path

The existing `bip` provider stays unchanged. The separate `bip-native` provider is
registered as **BiP Native (QR)**. It conforms to `LocalClientProvider`, so the app's
existing generic routing does not create a `WebSessionBridge` for synchronization.

1. A fresh, nonpersistent WebView handles the user's own QR sign-in.
2. A provider-owned document-start observer captures only the authentication socket
   metadata and the approved XMPP URL. At completion it reads the newly authorized
   identity from the account's sign-in IndexedDB. No message DOM is inspected.
3. The snapshot goes through the existing per-account `KeychainStore` credentials.
   Browser cookies are not copied to a persistent website store for this provider.
4. Native `URLSession` refreshes the JWT at `https://web.bip.com/web/service/jwt`.
   Native XMPP over `wss://web.bip.com/web/ws/` uses the `xmpp` subprotocol.
5. The authenticated mobile tunnel exchanges chat lists, history, text sends and read
   acknowledgements. History XML is base64 inside authenticated JSON tunnel responses.

Supported operations: paginated chat list, paginated text history, text sends, replies,
opening a direct conversation from a group participant, marking chats read, disconnect.
Sending waits for the phone acknowledgement; an uncertain write is never automatically
replayed. Unsupported attachment sends, calls and deletes throw explicit errors.
Incoming nontext messages currently have placeholders. Compressed tunnel responses are
rejected explicitly rather than silently producing an empty history.

The tunnel uses Apple's X25519, HKDF-SHA256, HMAC-SHA256 and AES-CBC implementations.
Both observed companion encryption variants have independent Node/OpenSSL test vectors.
Authentication tags are verified before decryption. These are interoperability tests,
not evidence of a successful live BiP handshake.

Native sockets and HTTP sessions are isolated by `Account.id`, use system TLS validation,
reject HTTP redirects, validate the approved WebSocket origin, and bound XML/frame sizes.
Request waits time out or cancel, and disconnect releases their continuations.

## Independent phone/SMS path: blocker

The observed Android onboarding is not a public, plain SMS REST endpoint:

- `RegisterUserInteractor` calls the registration presenter (`o.ugn`).
- `RegisterUserUseCase` constructs a `CreateRequestBean` and an IMOS `InventoryRequest`
  with `ImosSecurityProperties` for the protected registration call.
- One onboarding branch obtains an **AppiCrypt cryptogram**; the code records
  `Cannot generate AppiCrypt cryptogram` if that integration fails.
- `SendAuthCodeRequestBean` contains `txnid`, `msisdn`, `authcode`, `appversion`,
  `ostype`, `osversion`, `language`, `mcc`, `mnc`, `region`, `vendor`, `model`, `uuid`.
- A successful `SendAuthCodeResponseBean` can return `password`, `msisdn`, `agent`,
  `otpRequired`, captcha fields and account metadata. These are mobile-session
  credentials, not the companion QR token.

The APK alone does not establish which protected onboarding branch the live server
requires for this account. No registration request was forged or sent, and no SMS was
requested. The IMOS request protection and AppiCrypt attestation were not bypassed or
reimplemented to impersonate the official app.

[Talsec describes AppiCrypt](https://www.talsec.app/appicrypt) as application/device
integrity attestation for API access. Completing this path needs a supported BiP
registration integration and credentials/SDK authorized for Multum, followed by live
SMS verification. Simply installing an SDK for a different app does not establish
that BiP will accept Multum's attestation. The public BiP Discover/TES APIs are for
services and do not establish personal-account mobile registration access.

There is deliberately no fake SMS sign-in option or success stub in the provider list.

## Validation and remaining work

`BiPNativeTests` cover XML namespaces/escaping/bounds, authenticated tunnel functional
interoperability, credentials and endpoint validation, base64 chat/history decoding,
cross-chat protection, replies and cancellation. Real-account sign-in and the resulting
chat/history/read/send UI must still be checked in the updated app. No message is sent
to a real contact by these tests.

Validation on 2026-12-29:

- 10 `BiPNativeTests` pass (including two tunnel functional-interoperability cases).
- macOS Release and iOS Simulator Release builds succeed.
- `pnpm run test` runs 263 tests and reports 27 issues. A separate pristine-HEAD
  package run executes 253 tests with the same 27 failure locations and messages.
  Existing failing suites are provider registry assumptions, direct-conversation
  expectations and media gallery grouping; they were not changed here.
- The separately invoked macOS `--self-test` fails at its existing hard-coded
  `Expected 8 providers` check (HEAD already registers 12 providers).

The pre-change local BiP account was disconnected. Initial Accessibility inspection
exposed no windows while macOS was unlocked; a later Quartz-only inspection confirmed
that a Multum window was visible. The app was rebuilt and relaunched. Its Settings UI
was opened, but no new QR authorization was completed. macOS remained unlocked during
the subsequent window checks. Therefore provider login, chat/history synchronization,
read state and sends remain **unverified against a real BiP account**. A fresh QR
sign-in is required for this new provider; a legacy web storage snapshot lacks its
protocol credentials and is rejected with a sign-in error.
