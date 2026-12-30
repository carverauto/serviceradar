## Context

The Flutter build for iOS and Android already has a single Connect action.
`ConnectScreen` runs `ServiceRadarApi.discover` and `OAuthSessionManager`.
The launcher in `mobile/flutter/lib/app/providers.dart` opens the system
browser. A saved installation can supply a login hint or let the user switch
accounts. Reuse all of these paths.

On the server, `Api.MobileController` checks passive proxy mode before
`Api.MobileJSON` describes the public client. `OAuth.Client` specifies mobile
consent and redirect policy. `OAuth.MobileDevices` serves both Settings and
the device management API. `ServiceRadar.Identity.User` owns the account and
its local login eligibility. `McpOAuthGrant` also stores the mobile grants
despite its name.

## Goals

- Avoid typing the server address, without handing one device the authority
  of another. Preserve manual entry and accounts on multiple installations.
- Let an eligible local user enroll once on the web and use a passkey when
  their browser and authenticator offer it, including from Flutter sign-in.
- Leave SSO policy with the provider, keep explicit consent and make web
  destinations useful without an automatic second sign-in.

## Decisions

### 1. One address, independent of the account

Render **Add a phone** in `Settings.MobileDevicesLive`. Use the configured
public HTTPS base URL, including a non-default port and deployment prefix.
Consult the canonical endpoint configuration, never a request Host header,
forwarded value or a user-supplied destination. If the configured address is
invalid or unreachable from the user's phone, explain manual entry. Suppress
the code when mobile sign-in is disabled or availability cannot be determined.

Use one shared service for the page and `GET /api/v1/mobile-devices/setup`.
Return only `server_url` for an available installation. Render a QR locally
from that exact URL as plain text. No external QR service, special URI scheme,
secret, email, identity, certificate, login hint, token, nonce or pairing
record. There is nothing to redeem, expire, poll or revoke. Users who can
manage other devices see the same address as the owner, even in the all-users
view. The existing list and revoke operations remain separate.

### 2. Scan into Connect

Request camera permission only after the user selects **Scan a code**. Stop
capture on completion, backgrounding, lock or cancel. Decode on device and
discard the frames. A denied permission leaves the address field usable.

Accept a single explicit HTTPS base URL. Reject credentials, queries,
fragments, control characters, ambiguous separators, traversal and malformed
or oversized input before normalization. Use `normalizeServerAddress` for
the accepted value. Its manual-entry defaults alone would accept a missing
scheme and discard query parameters. Display the entire canonical address
including the port and prefix. Wait for the user to choose **Connect** before
any network call. Manual edits go through the same confirmation step.

Run the existing discovery request under that base. Check product, API level,
availability, server-relative OAuth paths, expected client, scope and redirect.
Keep discovery and app API/token requests on the verified installation.
Provider redirects happen inside the browser. An unavailable, incompatible or
untrusted installation never replaces a saved one. Reuse an existing record
only for the same canonical base. Keep account selection, app lock, cancellation
and saved-session behavior of manual sign-in. Do not save a new installation
until browser authorization and token exchange succeed, reconciling the older
save-before-sign-in wording in `add-mobile-app-foundation` with current Flutter
`ConnectScreen` behavior. If a first-time user cancels or fails sign-in, keep
the address in Connect for editing or retry without persisting it to the saved
installation list, and align shared cancellation scenarios with this rule.

### 3. The phone authorizes the app

Use the external browser pattern in [RFC 8252](https://www.rfc-editor.org/rfc/rfc8252.html#section-6)
and PKCE guidance in [RFC 9700](https://www.rfc-editor.org/rfc/rfc9700.html#section-2.1.1).
Keep `serviceradar-mobile`, `mobile`, `com.serviceradar.mobile:/oauth/callback`,
a fresh state value, PKCE S256, the installation ID and device name. Validate
the response for that attempt before exchanging a code. Preserve consent even
with a signed-in browser or existing grant. An account hint is only a hint.

The existing `/oauth/authorize`, `/oauth/consent`, `/oauth/token` and
`/oauth/revoke` path handles the session. Keep one grant per installation
and user, current refresh rotation and retry behavior, administrator limits,
provider revalidation, shorter unverifiable SSO limits and back-channel logout.
The existing CLI device authorization is a separate contract. A new
desktop-approved mobile grant would change consent and provider policy and
requires its own review. No phone-to-provider token exchange or custom grant.

Continue using Flutter's platform transports, the system browser and the
existing media players with their normal TLS checks. Private deployments
must provision a matching certificate and trust in every component they use.
Show recovery guidance on failure. Do not change platform transport policy,
install a CA by scanning, accept an untrusted certificate, relay video or
introduce a direct IdP path. A trusted HTTPS IP address can still use existing
login methods. Offer passkeys only at the configured eligible DNS origin.

### 4. One web passkey implementation

Use the browser Web Authentication API and a maintained, reviewed server
library implementing the [W3C registration and assertion procedures](https://www.w3.org/TR/webauthn-2/#sctn-rp-operations).
Verify supported versions and platform behavior before selecting dependencies.
Do not implement cryptography, parsers for authenticator data, or private-key
custody. Require user verification and discoverable credentials. Use the
configured DNS host as the relying party ID and check the complete expected
HTTPS origin, including a non-default port. Use the library's validation and
credential-state rules for synced and device-bound authenticators.

- Add an opt-in field to `AuthSettings`, default off. Use the current persisted
  local policy shared with `LoginPolicy`, plus an active account, a local
  password and a negative `User.idp_managed_identity?/1` check. Factor the
  persisted test out of `LoginPolicy` so the emergency password switch
  cannot enable passkeys. An unavailable policy issues nothing. Existing
  password and SSO behavior stays intact, including emergency access.
- Store a Core Identity Ash credential linked to its owner, with a unique
  credential ID, opaque user handle, public verification material, library
  state, label and timestamps. The authenticator keeps its private key.
  Keep short-lived challenge state across web replicas, bound to the browser
  session, operation, expected relying party and, for enrollment, the current
  owner and fresh proof. Use an expiring record with atomic single consumption
  and scheduled cleanup. Reject duplicate or superseded completions.
- Require fresh verification of the current local password before issuing an
  enrollment challenge. Require a verified session for all management actions.
  Start discoverable sign-in without an account lookup by email. Resolve the
  verified credential and user handle to a single owner. Recheck the account,
  lockout, credential and policy before committing success. Keep a pending
  OAuth request through normal web session renewal, then ask for consent.
- Treat `:passkey` as an explicit local authentication method in Identity,
  login events, session claims, `OAuth.IdP`, grants and device displays.
  Extend `OAuth.SignInRule` at browser approval and code exchange/refresh,
  `OAuth.SessionApproval` and `OAuth.SessionLimits`. Apply the same local
  grant limits used for password login. Update `OAuth.Grants` to distinguish
  a passkey from a provider login when an existing grant changes method.
  Clear prior provider state on local login. Check shared session consumers,
  including CLI and MCP, without granting new scopes or changing their policies.
- Password change, reset or administrative replacement removes all enrolled
  credentials and invalidates pending enrollment under the same account
  transaction as the existing revocation work. Use the account lock also
  when finishing enrollment or sign-in. A simultaneous change wins or
  invalidates what just completed. Disabled or provider-managed accounts
  cannot authenticate locally with a passkey. Individual credential removal
  prevents further assertions. A synced passkey can span multiple phones.
  Link to Mobile Devices so the user can sign out a lost phone separately.

### 5. Settings and API boundaries

Keep Profile and Mobile Devices inside the existing authenticated browser
scope and `:require_authenticated_user` live session. Authentication and
the admin user detail page stay in `:require_authenticated_user_with_permit`.
Use `current_scope`, refresh RBAC for every operation and share the same
domain checks with JSON controllers. Enforce owner and administrator rules
in Ash. Avoid disconnected-mount reads.

| Proposed operation | Boundary |
| --- | --- |
| `GET /api/v1/mobile-devices/setup` | Interactive user, own setup |
| `GET /api/v1/user/passkeys`, `PATCH` or `DELETE /api/v1/user/passkeys/:id` | Interactive owner, summary, rename or remove |
| `POST /api/v1/user/passkeys/registration/{options,finish}` | Interactive eligible owner with fresh proof and the same browser session |
| `GET` or `PUT /api/v1/auth/passkey-policy` | Interactive administrator with `settings.auth.manage` |
| `DELETE /api/v1/users/:id/passkeys` | Same permission, clear credentials only |
| `POST /auth/passkeys/{options,finish}` | Browser login, session-bound challenge, CSRF checks and sign-in limits |

Use the `/api/v1` pipelines `:api_auth`, `:rate_limit_api_user` and
`:interactive_user_only` for management. Keep API keys, OAuth, CLI and
mobile tokens out. Keep `Auth.NarrowScopes` closed to these routes. Document
and test the APIs alongside Settings, including revoked permissions. Only
the sign-in ceremony needs a pre-login browser route. Use `:browser` with
CSRF and limits specific to the ceremony. The password form pipeline assumes
an email that a discoverable passkey does not supply.

Apply shared IP and session limits before expensive work, check lockout once
an owner is known and recheck it at completion. A cancelled browser prompt or
an unknown credential must not lock another account. Use existing local
password limits and lockout when verifying enrollment proof. Record outcomes
and policy changes via the existing security audit path, without raw inputs,
credential identifiers, assertion bodies or tokens. Keep server timeouts and
denials distinguishable to operators without disclosing account membership.

### 6. Dashboard links

Flutter already loads authored and supported package views with the mobile
session. Keep those paths native. `MobileDashboardJSON` supplies `web_path`.
Offer **Copy link** as a secondary action for an authorized web destination,
including unsupported panels and web-only packages. Preserve ordinary
browser navigation and warn that the browser may need sign-in.

Build the link from the active installation and a validated relative route
for that dashboard. Preserve only the documented folder selector when
applicable. Reject external targets and unknown parameters. Never copy
bearer credentials, cookies, query content, form state or response data.
A recipient must authenticate and be authorized independently.

## Delivery and rollback

1. Deliver the address shortcut independently. An installation without the
   setup UI still supports manual entry and unchanged discovery. Hide the
   shortcut again if device testing finds a problem.
2. Apply additive schema changes, then deploy readers and policy checks on
   all nodes before enabling passkey writes. Verify password recovery, SSO,
   revocation and audit on synthetic accounts. Allow operators to turn on
   passkeys only after these checks. Disabling the setting blocks enrollment,
   passkey login and further approvals or token issue under that method.
   Keep removal available. Preserve supported readers while stored method
   values exist. Do not roll back to readers unable to handle those values.
3. Deliver the dashboard action independently and verify existing web links,
   browser sign-in and native rendering still work when the action is absent.
