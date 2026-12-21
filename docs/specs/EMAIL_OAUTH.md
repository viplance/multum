# Email browser sign-in

Email supports Gmail / Google Workspace and Outlook / Hotmail / Microsoft 365 through official OAuth and direct Gmail / Microsoft Graph APIs. IMAP/SMTP with an app password remains available for other services, including iCloud. Browser cookies are not used to access mail. Tokens and client credentials are stored only in the account's Keychain record.

## Google

1. Create/select the Multum Google Cloud project and enable `gmail.googleapis.com`.
2. Configure Google Auth Platform branding, audience and data access. For development use external testing with explicitly added test users. Gmail's `gmail.modify` scope requires verification before general public use. Testing-mode refresh tokens can expire after seven days.
3. Both Apple platforms use an **iOS** OAuth client with bundle ID `enotix.MultumChat` and Team ID `W37L5728Y6`. Google documents this client type for both iOS and macOS. The system `ASWebAuthenticationSession` receives a reversed-client-ID callback ending in `:/oauth2redirect`; no loopback server or client secret is required.
4. Registered client: `452039510919-iqbvld5itljd2ukl3sj0p4o4n3q75dnk.apps.googleusercontent.com`, project `multum-chat` (project number `452039510919`). Its public ID and reversed URL scheme are bundled in both targets. End users select Gmail and click browser sign-in without entering OAuth credentials.
5. The project has Gmail API enabled and no billing account (`billingEnabled: false`). The consent screen is named **Multum Chat**, external/testing, with `gmail.modify` as its only API scope. Google accepted `dsharko@e-notix.com` as a test user; it rejected `viplance.com@gmail.com` as not associated with an eligible separate Google account. Use the primary accepted Google identity for testing; do not keep retrying the alias.
6. A separate build may configure another public client ID through `MultumGoogleMailClientID` and add its reversed URL scheme to `CFBundleURLTypes`. Never commit tokens. General public availability requires the separate Google restricted-scope verification process and published branding/privacy materials; this registration alone does not establish approval.

Google's documented process creates regular OAuth clients in the Cloud Console. `gcloud iam oauth-clients` and `gcloud iap oauth-clients` are different products and cannot substitute for a Gmail OAuth client.

## Microsoft

Register a native/public client with supported account types **Accounts in any organizational directory and personal Microsoft accounts**. Set public-client redirect URI to `multum-mail://oauth2redirect`. No client secret is needed. Add Microsoft Graph delegated permissions `User.Read`, `Mail.ReadWrite`, `Mail.Send` and request `offline_access`. Tenant policy can require administrator consent.

Example after `az login --allow-no-subscriptions`:

```sh
az ad app create \
  --display-name 'Multum Chat' \
  --sign-in-audience AzureADandPersonalMicrosoftAccount \
  --public-client-redirect-uris 'multum-mail://oauth2redirect' \
  --is-fallback-public-client true \
  --required-resource-accesses @scripts/email-microsoft-permissions.json \
  --query '{appId:appId,id:id}' --output json
```

The registered Multum application is `c61a989d-8fbd-4898-bf72-e6f76c9c8c20` in the personal `viplancecomgmail.onmicrosoft.com` directory (`957d8809-c27d-4f60-a66e-044a95d02b4e`). This public client ID is bundled on both platforms; end users do not need to enter it. It has delegated permissions only and no client secret. Its callback is `multum-mail://oauth2redirect` (Entra rejects the single-slash variant).

When registering a separate build, use the resulting `appId` in Email → Outlook / Microsoft 365 → OAuth app registration. Distributors can supply the public ID using the `MultumMicrosoftMailClientID` Info.plist key. Do not create application-level mail permissions or tenant-wide admin grants for this user-delegated flow.

## Verification

The flow validates PKCE S256, an unpredictable per-attempt state and the exact callback URI. Cancelled/failed sign-in does not save a draft or replace an existing account. Reauthorizing an existing account must return the same mailbox address. Tokens renew through the appropriate provider endpoint with account-scoped Keychain updates. Sending is never automatically replayed following an HTTP authentication failure.

Real mailbox authorization requires the app registrations, user consent and any interactive MFA. Compilation and fixture tests alone do not establish that a real account is connected.

References: [Google Apple client configuration](https://developers.google.com/identity/sign-in/ios/start-integrating), [Google native OAuth](https://developers.google.com/identity/protocols/oauth2/native-app), [Gmail scopes](https://developers.google.com/workspace/gmail/api/auth/scopes), [Azure CLI app registration](https://learn.microsoft.com/en-us/cli/azure/ad/app), [Graph MIME send](https://learn.microsoft.com/en-us/graph/api/user-sendmail).
