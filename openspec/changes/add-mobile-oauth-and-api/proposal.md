# Change: Sign-in and API surface for native mobile apps

## Why

Native iOS and Android apps need to sign in to any ServiceRadar installation
(self-hosted, enterprise or ServiceRadar Cloud) by URL, with the same local
account or SSO the web UI uses, and then work entirely over the API.

Most of the server side exists: `/oauth/authorize` with PKCE, refresh rotation,
IdP session binding, `POST /api/query` for SRQL, and JSON:API under `/api/v2`.
Four things stop a phone from using it:

1. The authorization-code flow is hard-wired to MCP: one client ID, `mcp`/`read`
   scopes, loopback redirects, and it returns 404 unless MCP is enabled.
2. A grant is unique per user and client, so two phones share one grant and a
   lost phone cannot be revoked alone.
3. Refresh rotation treats any reuse as theft. On a mobile network the response
   to a refresh is often lost, and the retry would sign the user out.
4. Dashboards, folders and panel results have no JSON API; only LiveView can
   read them.

## What Changes

- Generalize the MCP OAuth server into a first-party OAuth server with a small
  client registry: `serviceradar-mcp` (unchanged) and `serviceradar-mobile`.
  Mobile sign-in does not depend on the MCP feature flag.
- A `mobile` narrow scope with an explicit route allowlist, using the existing
  `NarrowScopes` mechanism. A phone token never reaches `/api/admin`.
- One grant per app installation, listed and revocable in Settings.
- Refresh retry tolerance, RFC 7009 token revocation, and session length limits
  set in authentication settings (database, not Helm).
- Unauthenticated discovery at `/.well-known/serviceradar/mobile`, and an
  authenticated bootstrap endpoint with the user, permissions and features.
- A dashboards JSON API: folder tree, search, dashboard definitions and
  server-evaluated panel data. It reuses the catalog from
  `add-camera-walls-and-dashboard-catalog` (PR #7594).
- A shared contract fixture set that server, iOS and Android tests all read.

## Impact

- Affected specs: new `mobile-api`; `ash-authentication`.
- Affected code: `ServiceRadarWebNG.Mcp.OAuth.*` (moved out of `Mcp`),
  `OAuthAuthorizeController`, `OAuthController`, `NarrowScopes`,
  `ServiceRadar.Identity.McpOAuth*`, authentication settings, router, new
  controllers under `api/mobile/v1`.
- Depends on: PR #7594 for the folder endpoints. Everything else can land first.
- `add-mcp-sso-oauth` behaviour for MCP clients does not change.
