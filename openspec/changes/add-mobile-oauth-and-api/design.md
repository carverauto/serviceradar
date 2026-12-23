## Context

`add-mcp-sso-oauth` built an authorization-code + PKCE server on Phoenix and
Guardian. It already sends the user through the normal log-in page, so local
accounts and OIDC both work with no app-side code for either.

## Goals / Non-Goals

- Goals: one sign-in flow for every deployment; least-privilege phone tokens;
  per-phone revocation; thin native clients.
- Non-Goals: the password grant in the apps, dynamic client registration, SAML,
  administration screens, a second query language.

## Decisions

### D1. The app signs in through the system browser

`ASWebAuthenticationSession` on iOS, Custom Tabs on Android, against
`/oauth/authorize`. The instance's own log-in page decides between local account
and SSO, so MFA and conditional access apply and the app never sees a password.

The redirect is the private-use URI `com.serviceradar.mobile:/oauth/callback`
(RFC 8252). An HTTPS app link was rejected: it needs a fixed domain that lists
the app, so a self-hosted sign-in would route its authorization code through a
ServiceRadar-operated host. Another app can claim the private scheme, so PKCE
protects the code, and consent is always shown for this client: a returning
grant never skips it, unlike MCP. Otherwise a hostile app could collect a token
silently in a browser that is already signed in.

### D2. Client registry in code

Each first-party client declares its ID, scopes, redirect rule, required
permission, consent rule and session limits. Clients are not data: there are
two, and a client added at runtime would be dynamic registration. Modules move
from `Mcp.OAuth` to `OAuth`; the existing `mcp_oauth_*` tables keep their names
so a rolling upgrade works.

### D3. A narrow `mobile` scope

`read` cannot open a camera relay or acknowledge an alert, and `write` reaches
every mutation the user can make. The `mobile` scope lists each route the apps
use. RBAC still applies on top, and an unlisted route fails closed. The list
grows with each mobile change.

### D4. One grant per installation

The app generates a random installation ID at first launch and sends it, with a
device name, on authorize. `(user, client, installation)` identifies the grant.
Access tokens carry the grant ID, and a revoked grant rejects them at once
instead of after the one-hour expiry.

### D5. Refresh retries

The server accepts the immediately preceding refresh token again for 60 seconds,
only while its successor has never been used, and replaces that unused
successor. Any other reuse still revokes the family. The apps also allow only
one refresh in flight.

### D6. Session length

Settings hold an idle limit (default 30 days) and an absolute limit (default 90
days) for mobile grants. When the IdP issued a refresh token, each refresh still
checks the IdP session. When it did not, there is nothing to check later, so the
grant gets a shorter absolute limit (default 24 hours). Today that case yields
no refresh token at all, which on a phone means signing in every hour.
Back-channel logout revokes mobile grants the same way it revokes MCP grants.

A password change, a password reset and a deactivation revoke all of the user's
mobile and MCP grants in the same transaction, because a refresh token outlives
the web session by weeks.

Many IdPs accept a refresh token once and end the session when it comes back. So
one refresh at a time asks the IdP while an overlapping one waits, and the IdP
refresh token of a web login is given to one authorization only. A later
authorization from the same SSO session goes through the IdP again, which is
normally silent.

### D7. The server evaluates dashboard panels

Variable resolution, folder inheritance, template rendering and data bindings
already exist in Elixir. The panel endpoint returns bound, typed results, so
neither app reimplements them. `POST /api/query` serves everything else.

### D8. Contract fixtures instead of generated clients

SRQL rows are dynamic, so generated clients add little. The server test suite
renders canonical responses to `contracts/mobile/`, a diff test fails when they
are stale, and both apps decode the same files. All values are invented.

## Risks / Trade-offs

- Renaming OAuth modules touches shipped MCP code. The MCP tests keep every assertion (only module aliases change)
  and must pass.
- An instance behind an authenticating gateway (`passive_proxy`) lets the
  browser through but blocks API calls. Discovery reports this mode and the app
  says it is unsupported. A later change can add it.

## Migration Plan

Additive columns on the grant table (installation ID, device name, last used).
Existing MCP rows keep a null installation ID.
