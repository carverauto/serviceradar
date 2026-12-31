---
sidebar_position: 10
title: Authentication
---

# Authentication

ServiceRadar authentication is configured in the Web UI (web-ng), not in `core.json`.

Go to **Settings -> Authentication** to choose an authentication mode and configure providers, JWKS, and claim mappings.

## Bootstrap Admin Access (Self-Hosted)

Self-hosted deployments bootstrap an admin user at startup if no admin exists.

- `SERVICERADAR_ADMIN_EMAIL` (default: `root@localhost`)
- `SERVICERADAR_ADMIN_PASSWORD` (required to bootstrap)
- `SERVICERADAR_ADMIN_PASSWORD_FILE` (optional alternative to `..._PASSWORD`)
- `SERVICERADAR_ADMIN_PASSWORD_FORCE_SYNC` (default: `false`; the demo Helm overlay enables it)

Helm and Docker Compose set these for you (typically via a generated secret/file). After the first login, manage users in **Settings -> Auth -> Users**.

Keep `SERVICERADAR_ADMIN_PASSWORD_FORCE_SYNC=false` for normal installs. Set it to `true` when a rotated mounted secret/file should re-grant bootstrap admin access while the database persists.

With `SERVICERADAR_ADMIN_PASSWORD_FORCE_SYNC=true`, bootstrap re-applies the secret only when it changed since the recorded secret (for example the generated secret or admin-creds file was regenerated while the database persisted). A password changed through the UI or a reset flow persists across restarts and upgrades while the secret is unchanged. A subsequent secret rotation resets that password to restore bootstrap access.

For an existing administrator without rotation history, the first bootstrap with force-sync enabled records the current secret without changing the stored password. Only subsequent secret changes trigger a reset. With force-sync disabled, bootstrap leaves existing passwords unchanged even if the secret rotates.

## Creating Accounts On First SSO Login

By default an identity-provider user with no local ServiceRadar account is
denied. Turn on **Create accounts on first SSO login** in
**Settings -> Authorization** (the same switch as **Settings -> Authentication
-> Auto-provision Accounts**) when the first successful SSO sign-in should
create the local row. New accounts get the configured default built-in role
unless a [group mapping](./group-permission-mapping.md) grants more.

Gate who can authenticate at the IdP (app assignment / group) so that only
people you intend to onboard can complete the login.

## SSO-Owned Email And Password

Once a local account is linked to an identity provider (`external_id` is set),
email and password are owned by that IdP. Profile settings show the address as
read-only and refuse a password change, even if an administrator previously
set a local password for break-glass sign-in. Change those values in Authentik,
Entra, or whichever directory issued the account.

Local-only accounts (no `external_id`) can still rotate email and password from
**Settings -> Profile** when they hold `settings.password.manage` (granted to
all built-in roles; omit it on a custom role profile to hide the password
form).

## Local Password Login With SSO

When Direct SSO or Gateway Proxy mode is enabled, local password login is controlled per account. Admins can enable or disable the **Local password login** toggle for each user under **Settings -> Auth -> Users**.

`SERVICERADAR_AUTH_FORCE_LOCAL_LOGIN` is a deployment-level break-glass switch. Leave it unset or `false` for normal installs. When set to `true`, any account with a valid local password can sign in locally even when SSO is enforced. This is intended only for recovering from broken AuthSettings or an unavailable identity provider.

The same rule applies wherever a password is accepted: both sign-in pages, the
OAuth password grant, and the app, MCP and CLI sign-ins and OAuth clients approved
from a password session.

A sign-in made with a password ends when the account needs SSO or the break-glass
switch is turned off:

- A browser session ends with its next request. Turning off **Local password
  login** for the account, or requiring SSO for the installation, also closes its
  open pages, consoles, camera views and uploads.
- A token from the OAuth password grant is refused from then on.
- App and MCP sign-ins end at their next renewal; camera playback tickets
  issued under a password sign-in are refused on the next request.
- A CLI session keeps the lifetime it was approved with. End it under
  **Settings -> CLI Sessions**.
- An OAuth client keeps working. Delete it to end it.

Sign-ins through SSO or a gateway proxy are not affected.

Switching sign-in methods can end an existing
[MCP authorization](./mcp-integration.md#connect-an-agent-sso).

An MCP client that was authorized behind a gateway proxy can need one new approval
after the update to this version, if its user also has a password and may not sign
in with it. After a rollback to an earlier version, MCP clients authorized behind a
gateway proxy on this version can need one new approval too.

The sign-in pages show one message for a wrong password and for an account that
needs SSO. The reason is in **Settings -> Audit Trail** (`local_login_denied`)
and in the log.

Scripts that use the OAuth password grant with an account that needs SSO receive
`invalid_grant`. Give such a script an API token or an OAuth client, or enable
**Local password login** for its account. The FieldSurvey app signs in this way too.
A person who uses it on an installation with SSO needs **Local password login**, or
works offline.

## Authentication Modes

ServiceRadar supports three instance-level modes:

## Password Only

Users sign in with email and password. Administrators can also enable
[local passkeys](#local-passkeys) without changing this mode.

- Sign-in UI: `GET /users/log-in`
- Password reset: `POST /auth/password-reset` (the reset link is valid for 1 hour
  and works once). After choosing a new password, the user signs in with it.
  Changing a password, or resetting it by e-mail or by an administrator, signs
  the user out of every browser, app, MCP client and CLI session, and closes
  open pages, consoles, camera views and streams. API tokens and the credentials
  of OAuth clients stay valid. An access token that an OAuth client already
  holds is refused; the client requests a new one.
  Delivery uses the shared outbound mailer. Configure SMTP under
  **Settings -> Mail**; see [Outbound Mail](./outbound-mail.md).

## Direct SSO (OIDC)

Users are redirected to an OpenID Connect identity provider. OIDC is the only
direct-SSO protocol. Configure this under **Settings -> Authentication**:

### OIDC

Required fields:

- Discovery URL (`https://<idp>/.well-known/openid-configuration`)
- Client ID
- Client secret

Redirect URI:

- `https://<web-host>/auth/oidc/callback`

web-ng is a confidential OIDC client: token exchange still sends the client
secret. It also uses Proof Key for Code Exchange (PKCE) with
`code_challenge_method=S256` on the authorization-code login at
`GET /auth/oidc`. Configure the PKCE mode under **Settings -> Authentication**
on the OIDC form. This setting applies only to the connection to the IdP.
ServiceRadar always requires S256 from [MCP and mobile clients](#app-sign-ins).

PKCE modes:

- **Auto** (default) — send S256 when the IdP advertises
  `code_challenge_methods_supported` including `S256`, or when that field is
  absent. If the field is present and does not include `S256`, PKCE is omitted
  (`plain` is never sent).
- **Required** — always send S256; refuse to start login if discovery advertises
  challenge methods without `S256`.
- **Disabled** — never send PKCE. Use this only for a provider that rejects
  `code_verifier` on the token endpoint.

The code verifier is stored only in the encrypted login session, bound to
`state`, consumed on callback, and is not copied into identity claims or
logs.

### Upgrading from SAML

SAML 2.0 single sign-on has been removed. OIDC is the only direct-SSO
protocol. Configure OIDC before you upgrade if your users sign in through
SAML today.

- An install whose settings selected SAML is switched to **Password Only** by
  the upgrade migration, so administrators can still sign in with a local
  password. Enable OIDC afterwards under **Settings -> Authentication**.
- The old service provider endpoints (`/auth/saml`, `/auth/saml/consume`,
  `/auth/saml/metadata`) no longer exist and return 404.
- Users provisioned through SAML keep their accounts and roles. On their first
  OIDC sign-in they are matched on the stored external identifier, which is
  the value the `sub` claim mapping produces. Map `sub` to the OIDC claim that
  carries the same value the SAML NameID did. If it differs, the account is not
  matched: a sign-in whose email belongs to that existing account is rejected
  as unsafe account linking, and otherwise a new account is created only when
  just-in-time provisioning is enabled.

## Gateway Proxy (JWT)

Use this when an upstream gateway authenticates users and injects a JWT on requests to web-ng.

Configure under **Settings -> Authentication**:

- JWT header name (default: `Authorization`)
- JWKS URL (preferred) or a static public key (PEM). One of these is required before Gateway Proxy mode can be enabled.
- Optional issuer (`iss`) and audience (`aud`) validation

In this mode, web-ng verifies the gateway JWT signature and required identity claims before creating a normal ServiceRadar browser session for Phoenix LiveView navigation. Direct access without either a verified gateway JWT or an existing ServiceRadar session is denied by the normal authenticated-route guardrails. The documented administrator escape hatch remains `GET /auth/local` and `POST /auth/local/sign-in`.

Gateway JWTs must include the mapped `email` and `sub` claims. New users are JIT-provisioned with the viewer role by default when they first access ServiceRadar through the gateway.

## Local Passkeys

Passkeys are off by default. They work on the web and in the system browser
that handles mobile sign-in. Mobile users still review the account and
approve each sign-in. The browser or passkey provider stores the private
key. ServiceRadar stores the public credential and its verification state.

### Enable Passkeys

1. Apply the database migration and upgrade every Core and Web-NG node
   before enabling the feature. Verify that password recovery, SSO and
   mobile session revocation work.
2. Configure the public HTTPS URL for Web-NG with a fully qualified DNS
   hostname. The hostname is the relying party ID. Use the exact configured origin,
   including any nonstandard HTTPS port, in the browser. Every device
   needs to trust the certificate chain for that hostname. For a private
   CA, distribute trust to the phone and its browser through the normal
   device management process. IP addresses do not support this option.
3. With `settings.auth.manage`, open **Settings -> Authentication** and
   enable **Allow passkeys for local accounts**.

An active local user needs a password. With Direct SSO or Gateway Proxy,
enable [Local password login](#local-password-login-with-sso) for the account.
An account linked to an identity provider cannot use a local passkey,
even if it still has a password. Emergency password access grants no
extra passkey rights. Unsupported browsers retain the usual sign-in choices.

### Enroll And Recover

In **Settings -> Profile -> Passkeys**, name the passkey and confirm your
current password. Choose **Add passkey** and complete the device prompt.
Use a browser that supports WebAuthn JSON conversion and an authenticator
that supports discoverable credentials and user verification. If the prompt
expires or you cancel it, start again.

On your next visit, choose **Sign in with a passkey** and verify your
identity on the device. Cancelling the prompt leaves the other sign-in
choices available. For mobile access, review and approve the installation
in the system browser before returning to the app.

Use **Rename** or **Remove** on your own entries in Profile. An administrator
with `settings.auth.manage` can open an account in **Settings -> Auth -> Users**
and choose **Remove all passkeys**. Changing or resetting the local password
also removes all registered passkeys and cancels pending enrollments. Use
the normal password recovery process if you lose your authenticator.

One passkey can sync to several devices. Removing a passkey prevents new
sign-ins with it. Also revoke a lost phone under **Settings -> Personal ->
Mobile Devices** to end its existing authorization.

### Browser API And Rollback

Use JSON with the interactive browser session and send the CSRF token in
`X-CSRF-Token` for mutations. Passkey prompts require the configured origin.
Each challenge expires after two minutes and can be used once. Starting a
new prompt supersedes the previous prompt of that kind in the same session.

Search for `passkey` in your installation's generated OpenAPI document at
`/api/docs/v1/admin/openapi.json` for management, enrollment and sign-in
endpoints and schemas. For enrollment and sign-in, use the browser's
WebAuthn JSON conversion methods. Send the result of the credential's
`toJSON()` method in the `credential` field to the matching finish endpoint
in the same browser session.

To suspend use, disable **Allow passkeys for local accounts**. This blocks
enrollment, new sign-ins, approvals and token issuance or renewal through
passkeys. Existing passkey browser sessions end on the next request.
Open pages, consoles and camera streams recheck their sign-in when the
node receives the policy update. Saved credentials remain available for
removal. Keep software that can read
the stored `passkey` authentication method on all nodes during rollback.

## Mobile Sign-In

The ServiceRadar app for iOS and Android signs in through the phone's browser,
on the same log-in page as the Web UI. Local accounts, SSO, multi-factor and
conditional access rules therefore work as they do in the browser, and the app
never sees a password. There is nothing to install or register: the app is a
built-in client, and it works whether or not MCP is enabled. The user approves
each sign-in on a consent page.

Each app installation has its own sign-in, so one phone can be signed out
without affecting the user's other devices. The app is not supported in Gateway
Proxy mode, because the gateway blocks its API requests.

### Add a Phone

Sign in to the Web UI, open **Settings -> Personal -> Mobile Devices** and
select **Add a phone**. The QR code contains only the installation's configured
HTTPS address, including any nonstandard port and base path. It contains no
credentials and does not sign you in or change existing sessions.

If your app offers **Scan a code**, scan the QR code. Otherwise, enter the
address shown below it. Check the address before selecting **Connect** to
sign in through the phone's browser.

The phone and its browser must be able to reach the server and trust its
certificate. If no address is shown, ask your administrator for a reachable
HTTPS address. Setup rejects `localhost` and loopback addresses because they
point back to the phone.

### Session Limits

Set how long the app stays signed in under **Settings -> Authentication ->
Mobile Sign-In**:

| Limit | Default | Range | When it applies |
| --- | --- | --- | --- |
| Unused for | 30 days | 1 to 90 days | The app has not contacted ServiceRadar for this long. |
| In total | 90 days | 1 to 365 days | Counted from the sign-in, even when the app is in use every day. |
| SSO without offline access | 24 hours | 1 to 168 hours | Replaces the total limit when the identity provider issued no refresh token. |

The first and third limits cannot be longer than the total limit. When a limit
is reached, the user signs in again.

A shorter limit applies to phones that are already signed in, from their next
refresh. The app refreshes about once an hour while it is in use, so a shorter
limit can take up to an hour to end a session. A longer limit does not bring
back a session whose own stored expiry has passed. A session that a shortened
limit stopped is not ended, though: if the limit is raised again, that session
can work again until its stored expiry. To end a sign-in for good, revoke the
device under **Settings -> Personal -> Mobile Devices**. These limits do not
change MCP or CLI sessions.

### Let The Identity Provider Grant offline_access

With SSO, ServiceRadar asks the identity provider at each refresh whether the
user's session is still valid. It needs a refresh token from the identity
provider to do that. With one, disabling an account at the identity provider
also ends the user's mobile sign-in, within about an hour. Without one,
ServiceRadar cannot check, so the **SSO without offline access** limit applies
(24 hours by default).

To get a refresh token:

1. Add `offline_access` to **Scopes** on the OIDC form in
   **Settings -> Authentication**.
2. Allow `offline_access` for the ServiceRadar application at the identity
   provider. Authentik needs the `offline_access` scope mapping on the provider.
   Microsoft Entra ID needs the `offline_access` delegated permission.
3. Ask users who are already signed in to sign in to the app again. Existing
   sign-ins keep the shorter limit.

### Connect A Phone

Give users the public HTTPS address of the installation, including any
nonstandard port and path prefix, such as `https://radar.example.com:8443/ops`.
Use the final address. The Flutter app does not follow HTTP redirects for
discovery or API requests. Browser sign-in can still redirect to your
identity provider. See the [mobile connection instructions](https://github.com/carverauto/serviceradar/blob/staging/mobile/flutter/README.md#connect-with-a-qr-code)
for manual entry, scanning and browser approval.

For private installations, make sure the phone can reach the address on
the local network or VPN. The certificate must cover that exact host name
or IP address. Provision the issuing CA in the trust stores used by the app
and browser. If either rejects the certificate, correct the address, chain or
trust configuration. A setup code cannot install a CA or bypass validation.

### Lost Or Replaced Devices

Every user can see their own phones and tablets under **Settings -> Personal ->
Mobile Devices**, with the time of sign-in, last use, sign-in method and status.
**Revoke** signs a device out at once. No extra permission is needed.

Users with `settings.auth.manage` can choose **All users** on the same page to
see and revoke anyone's devices. Each revocation is recorded in the audit
events, with the ID of the user who made it.

"Last used" is the time of the last sign-in or refresh, so it can be up to an
hour old for a device in use.

## Claim Mappings

Claim mappings apply to OIDC and Gateway Proxy to map identity claims into ServiceRadar user fields:

- `email` (required)
- `name`
- `sub` (stored as the user's external identifier)

Dot-notation is supported for nested claims (example: `user.email`).

These mappings populate user fields (email, name, subject). They do **not**
assign roles. To turn identity-provider **groups** into a built-in role, a role
profile, or a ServiceRadar user group -- including how grants are revoked when
a user leaves a group, and the Microsoft Entra specifics -- see
[Group Permission Mapping](./group-permission-mapping.md).

## Default Homepage After Sign-In

After signing in, a user lands on the first of these that applies:

1. The page they were trying to open (a deep link or `return_to`). An unsafe or invalid `return_to` is ignored and the next applicable homepage below is used.
2. Their own homepage, set under **Settings > Profile > Default homepage**.
   Marking a dashboard **Set as default** on the dashboards hub sets the same value.
3. The homepage of one of their user groups, set under **Settings > User Groups**.
4. The deployment default, set under **Settings > Authorization > Default homepage**.
5. The overview dashboard (`/dashboard`).

A homepage is a choice, not a URL: the overview, the dashboards list, or a specific
dashboard. Opening `/` follows the same order.

**Groups that disagree.** Each user group has a homepage priority (default 100). Among a
user's groups that set a homepage, the lowest priority wins; ties go to the group name,
compared case-insensitively, and then the group id.

**Dashboards the user cannot open.** A dashboard homepage is re-checked as the signing-in
user every time. If it was deleted, archived, disabled, or is not shared with them, it is
skipped and the next level applies, so a group whose dashboard a member cannot open never
hides a working one. A user whose own homepage is skipped sees a one-time notice. When you
set a group or deployment homepage to a dashboard that is not public or shared with that
audience, the settings page warns you.

**SSO users.** No extra claim setup is needed: map the identity-provider group to a user
group (see [Group Permission Mapping](./group-permission-mapping.md)) and set that group's
homepage. Group memberships sync before the redirect is chosen, so a user's first SSO
sign-in lands on the group homepage.

## CLI Device Login During Rolling Upgrades

Apply migration `20261225191500` before starting the new Web-NG pods. Older
pods can still accept a second exchange during a device code's 15-minute
lifetime. Allow 15 minutes after the last old pod stops serving requests
for all codes it could have exchanged to expire.

## OAuth Client Credentials

Access tokens issued with `grant_type=client_credentials` last up to one hour.
Request a new token when the current one expires. If the client is disabled,
revoked, deleted or expired, API and MCP requests using its tokens immediately
return HTTP 401. An open WebSocket stream continues until it disconnects.

## App Sign-Ins

ServiceRadar acts as the OAuth authorization server for
[MCP clients](./mcp-integration.md#connect-an-agent-sso) and the first-party
mobile client. Both use the system browser and authorization codes with PKCE.
An IdP refresh token can belong to only one grant, so the browser may return
to the IdP for a fresh login when another grant already uses that token.

To sign out, send the client ID as `client_id` and an access or refresh token
as `token` to `POST /oauth/revoke`. This ends the entire grant. ServiceRadar
rejects its access tokens and camera playback tickets on the next request or
WebSocket upgrade. Changing
or resetting a password or deactivating an account revokes all of that user's
mobile and MCP grants and records each revocation in the audit log.

### Mobile OAuth Client

The server accepts `serviceradar-mobile` even when MCP is off. The client
opens `GET /oauth/authorize` on the installation URL with `response_type=code`,
`client_id=serviceradar-mobile`, `scope=mobile`, the exact redirect URI
`com.serviceradar.mobile:/oauth/callback`, `code_challenge_method=S256`, a fresh
`code_challenge`, an `installation_id` (UUID) and a printable `device_name`
(1 to 120 Unicode code points after trimming). Once the app exchanges a code,
the same user cannot approve that challenge again, even on another installation.
The user signs in with a local account or SSO and approves every request.
Approval replaces only that user's prior grant for the same installation.
ServiceRadar tracks the device name and last use for each grant.

Send the client ID with both code exchanges and refreshes at
`POST /oauth/token`. If a refresh response is lost, retry the immediately
preceding token within 60 seconds while its replacement is still unused.
The retry replaces that unused token. Reuse outside this window or after
the replacement has been used ends the installation's sign-in.

See [Session Limits](#session-limits) for idle, total, and unverified SSO
session lifetimes, and [Lost Or Replaced Devices](#lost-or-replaced-devices)
for viewing and revoking signed-in devices.

## Hostname And Redirects

SSO redirect URIs are built from the configured web-ng base URL.

If your IdP redirect URI is wrong, verify `PHX_HOST` (Helm/Docker Compose set this) matches the externally reachable hostname.

## Ansible CLI consent

An administrator can append `ansible.operate` to the allowed scopes under
CLI authentication at `/settings/cli-auth` on their instance. This grant is off by default.
Keep the existing default scope first. Users must request Ansible access
explicitly using device login and approve it in their signed-in browser.
The `--web` login flow does not accept this scope. The scope must still be
allowed when the CLI exchanges the device code for a token.

```sh
serviceradar-cli auth login --instance https://serviceradar.example.com --scope ansible.operate
```

This permits SRQL reads, device selection, operation preview and launch,
operation history and weekly schedule management where those endpoints are
installed. Each request still requires the user's permissions. The grant
excludes controller administration, membership approval and template binding.
Treat SRQL access as access to all entities that user can query. Use a
separate sign-in for other CLI tasks. A new login replaces the CLI credential
for that instance.
