## 1. OAuth
- [ ] 1.1 Move `Mcp.OAuth` to `OAuth` with a client registry; MCP tests keep every assertion; only their module aliases change.
- [ ] 1.2 Register `serviceradar-mobile`: private-use redirect, `mobile` scope, consent always shown, independent of the MCP flag.
- [ ] 1.3 Migration: installation ID, device name and last-used on grants; uniqueness per installation.
- [ ] 1.4 Grant ID claim and revoked-grant rejection on every bearer pipeline and on websocket upgrades.
- [ ] 1.5 Refresh retry window; `POST /oauth/revoke`.
- [ ] 1.6 Session limits in authentication settings, with UI.
- [ ] 1.7 "Mobile devices" list in Settings with revoke; admin view and revoke for other users.
- [ ] 1.8 `mobile` allowlist in `NarrowScopes`, with a test that every listed route exists.
- [ ] 1.9 Audit authorize, refresh, reuse and revoke as `SecurityEvent`.

## 2. API
- [ ] 2.1 `/.well-known/serviceradar/mobile` discovery.
- [ ] 2.2 `GET /api/mobile/v1/bootstrap`.
- [ ] 2.3 Dashboard list, search, favourites, folder and definition endpoints on the catalog context.
- [ ] 2.4 Panel data endpoint; share evaluation code with the LiveView (`runtime_data.ex`).
- [ ] 2.5 OpenAPI entries for the new endpoints.

## 3. Contract and tests
- [ ] 3.1 `contracts/mobile/` fixtures, diff test and write-back target.
- [ ] 3.2 Property tests: arbitrary sequences of refresh, retry, reuse and revoke never leave two usable token families for one grant.
- [ ] 3.3 Access tests: private dashboards, inherited folder grants, template rendering and unlisted routes through a `mobile` token.
- [ ] 3.4 Docs: mobile sign-in, session limits, IdP `offline_access`.
