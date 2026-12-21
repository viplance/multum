# Email browser sign-in

Email supports Gmail / Google Workspace and Outlook / Hotmail / Microsoft 365 through official OAuth and direct Gmail / Microsoft Graph APIs. IMAP/SMTP with an app password remains available for other services, including iCloud. Browser cookies are not used to access mail. Tokens and client credentials are stored only in the account's Keychain record.

## Google

1. Create/select the Multum Google Cloud project and enable `gmail.googleapis.com`.
2. Configure Google Auth Platform branding, audience and data access. For development use external testing with explicitly added test users. Gmail's `gmail.modify` scope requires verification before general public use. Testing-mode refresh tokens can expire after seven days.
3. macOS: create a **Desktop app** OAuth client. Multum opens the system browser and receives the callback on a random port bound only to `127.0.0.1`.
4. iOS: create a separate **iOS** OAuth client for bundle ID `enotix.MultumChat` (check the actual target's bundle ID). The callback is the reversed client ID followed by `:/oauth2redirect`, handled by ASWebAuthenticationSession. Enable the custom URL scheme for this client if required by Google.
5. In Add/Edit Account → Email → Sign-in method select Gmail. Expand OAuth app registration and enter the client ID, plus the desktop client secret if provided. Never commit client secrets or tokens. A distributor can supply the platform-specific public client ID through the `MultumGoogleMailClientID` Info.plist key; an empty/missing key uses manual configuration.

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

References: [Google native OAuth](https://developers.google.com/identity/protocols/oauth2/native-app), [Gmail scopes](https://developers.google.com/workspace/gmail/api/auth/scopes), [Azure CLI app registration](https://learn.microsoft.com/en-us/cli/azure/ad/app), [Graph MIME send](https://learn.microsoft.com/en-us/graph/api/user-sendmail).
