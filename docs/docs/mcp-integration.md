---
sidebar_position: 12
title: MCP Integration
---

# Model Context Protocol (MCP)

ServiceRadar exposes a [Model Context Protocol](https://modelcontextprotocol.io/)
server from the web application using AshAi (`AshAi.Mcp.Router`). Its read-only
tools reuse the HTTP API's access checks for deployment data. The
[docs tools](#docs-search) query the installed product documentation directly.

The old Go `pkg/mcp` server is gone. This is not `hermes_mcp`. The URL is
always `https://<host>/mcp`, never `/api/mcp`.

MCP is **off by default**. Until it is enabled, `/mcp` returns HTTP 404.

## Enable on Kubernetes (Helm)

The chart templates `SERVICERADAR_MCP_*` from first-class `webNg` keys.
`webNg.extraEnv.SERVICERADAR_MCP_ENABLED` is ignored so a stored extraEnv
workaround cannot shadow the flag.

```yaml
webNg:
  mcpEnabled: "true"
  # SSO-mandated orgs should set this to "false".
  mcpClientCredentialsEnabled: "true"
  mcpRefreshTtlSeconds: "28800"
  # Issuer and resource metadata use this HTTPS origin.
  publicUrl: "https://serviceradar.example.com"
```

Set `publicUrl` to the URL users type in a browser (no trailing path). OAuth
discovery and the `WWW-Authenticate` `resource_metadata` URL are built from
it.

The bundled chart must be new enough to template those keys. A published chart
that predates `webNg.mcpEnabled` will store the value unused and leave `/mcp`
404. Upgrade to a published chart version (`--version <chart-version>`
below) that includes the MCP env block in `templates/web.yaml`; its
`helm show values` output lists `mcpEnabled` under `webNg`.

### Existing install

```bash
helm get values serviceradar -n <namespace> | grep -E 'imageTag|expectedVersion'
helm upgrade serviceradar oci://registry.carverauto.dev/serviceradar/charts/serviceradar \
  --version <chart-version> \
  -n <namespace> \
  --reset-then-reuse-values \
  --set global.imageTag="" \
  --set webNg.mcpEnabled="true"
```

`--reset-then-reuse-values` needs Helm 3.14 or newer. It takes the defaults of
the chart version you install, but any value the release was given earlier
with `--set` or `-f` still wins, including an old `global.imageTag`.
`--set global.imageTag=""` clears a stale tag so `--version` selects matching
images. If the first command shows `expectedVersion` or other copied chart
defaults, drop the reuse flag and upgrade with your site values file instead
(`-f my-values.yaml --set webNg.mcpEnabled="true"`). Plain `--reuse-values`
keeps the previous chart's defaults, which then drift from the images. For a
one- or two-service image pin, keep using `image.digests.*` (digests of the
`v<chart-version>` images) as usual.

### Argo CD

If an Argo CD Application renders the chart from a values file, put
`webNg.mcpEnabled` in that file. Parameters that an image updater writes back
can replace the Application's parameter list, and a live `kubectl patch` of
`spec.source.helm.parameters` does not reach Helm.

## Enable on Docker Compose

Compose passes the same runtime env web-ng already reads. Default is off.

```bash
SERVICERADAR_MCP_ENABLED=true docker compose up -d web-ng
```

Or set them in the environment / `.env` next to `APP_TAG`:

```bash
SERVICERADAR_MCP_ENABLED=true
SERVICERADAR_MCP_CLIENT_CREDENTIALS_ENABLED=true
SERVICERADAR_MCP_REFRESH_TTL_SECONDS=28800
```

The `web-ng` service in `docker-compose.yml` forwards those variables. After
the container is healthy, MCP is at `https://localhost/mcp` through Caddy
(or `http://localhost:4000/mcp` if you talk to Phoenix directly). Compose
login is local password unless you have configured SSO.

Restart only web-ng after flipping the flag; you do not need to recreate
CNPG or NATS.

## Check that it is on

Replace `<host>` with your hostname, such as `serviceradar.example.com` or `localhost`.

```bash
curl -sS https://<host>/.well-known/oauth-protected-resource
curl -sS https://<host>/.well-known/oauth-authorization-server
curl -sS -D - -o /dev/null -X POST https://<host>/mcp \
  -H 'content-type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
```

Expect:

- both well-known documents HTTP 200
- unauthenticated `POST /mcp` HTTP 401 with
  `WWW-Authenticate: Bearer realm="mcp", resource_metadata="https://<host>/.well-known/oauth-protected-resource"`

HTTP 404 means the flag is still off (or you hit `/api/mcp`, which does not
exist).

## Connect an agent (SSO)

This is the path SSO-mandated deployments should use. ServiceRadar is the
OAuth authorization server. The browser sign-in is the existing LoginPolicy
(Authentik on demo, OIDC in production, local password where SSO is
off). MCP clients do **not** talk to the IdP token endpoint.

Shared rules for every client below:

- Server URL: `https://<host>/mcp` (not `/api/mcp`, not Authentik).
- `client_id`: `serviceradar-mcp` when the client asks.
- Redirect URI: RFC 8252 loopback (`http://127.0.0.1:<port>/...`,
  `http://localhost:<port>/...`, or `http://[::1]:<port>/...`) or the exact
  allowlisted HTTPS callback `https://antigravity.google/oauth-callback` (for
  Google Antigravity). Arbitrary HTTPS redirect URIs are rejected.
- Configure **one** server name per host. Two names for the same URL (for
  example `serviceradar` and `serviceradar-demo`) make the client start both
  and look like a failure.
- Native clients discover
  `/.well-known/oauth-protected-resource` and
  `/.well-known/oauth-authorization-server`.

Access tokens last **one hour**. Refresh behavior depends on the sign-in method.

- Local password and Gateway Proxy logins use rotating refresh tokens
  that expire after 8 hours by default. Local password grants also re-check
  [local password login policy](./auth-configuration.md#local-password-login-with-sso)
  at each refresh and end with `invalid_grant` if the account must use SSO;
  Gateway Proxy grants are not subject to that rule.
- OIDC: the grant stores the IdP `sid` and, when the
  IdP issued one, an encrypted IdP refresh token. Each MCP refresh confirms
  that IdP session is still alive. Sign out of Authentik, or an IdP
  back-channel logout, and the next refresh is `invalid_grant` — run
  `mcp login` again.
- If the OIDC grant has no IdP refresh token, even with a session ID, ServiceRadar
  issues the 1 hour access token only (fail closed). Add `offline_access`
  to the web OIDC scopes (Settings → Authentication) so Authentik issues a
  refresh token, and include the `sid` claim on the id_token.

Your MCP clients authorized the same way share one grant; authorizing from a
password session and from an SSO or gateway session never share a grant (see
[Local Password Login With SSO](./auth-configuration.md#local-password-login-with-sso)).
Revoking the grant under **Settings -> MCP Sessions** signs all clients on it
out. See [App Sign-Ins](./auth-configuration.md#app-sign-ins) for token
revocation and account changes. MCP access tokens from versions that issued them
without a grant identifier are refused; the client refreshes and gets a new one.

### Codex

```bash
codex mcp add serviceradar \
  --url https://<host>/mcp \
  --oauth-client-id serviceradar-mcp

codex mcp login serviceradar
```

Or write `~/.codex/config.toml` and then login:

```toml
[mcp_servers.serviceradar]
url = "https://<host>/mcp"

[mcp_servers.serviceradar.oauth]
client_id = "serviceradar-mcp"
```

```bash
codex mcp login serviceradar
```

`codex mcp list` should show `serviceradar` with Auth `OAuth` after login.
Restart the Codex session so it re-initializes against `/mcp`.

### Claude Code

```bash
claude mcp add --transport http --scope user \
  --client-id serviceradar-mcp \
  serviceradar https://<host>/mcp

claude mcp login serviceradar
```

`--scope user` writes `~/.claude.json` so every project sees the server.
`--scope local` (the default) keeps it in the current project only.

`claude mcp login --no-browser serviceradar` prints the authorize URL for
SSH/headless sessions; paste the loopback redirect back when prompted.

Hosted Claude.ai connectors that require Dynamic Client Registration
(RFC 7591) are not supported yet. Use Claude Code on the machine that can
open a loopback callback.

### Grok

```bash
grok mcp add --transport http --scope user \
  serviceradar https://<host>/mcp
```

Start a Grok session that uses that server, or:

```bash
grok mcp doctor serviceradar
```

Complete the browser window the client opens. Grok treats an `https://` URL
as HTTP transport; do not add a Bearer header if you are using OAuth login.

### What the browser should do

1. The client opens `/oauth/authorize` with PKCE S256.
2. Redirect to `/users/log-in` if you are not signed in.
3. Sign in (Enterprise SSO where configured, otherwise local password).
4. Approve the request if prompted. ServiceRadar remembers consent while the
   grant is active. Repeating a request whose code was already exchanged
   requires approval again.
5. Browser returns to the client's loopback callback
   (`http://127.0.0.1:<port>/...`) or `https://antigravity.google/oauth-callback`.
   The client stores a Guardian JWT with the default scopes `mcp` and `read` unless a narrower scope was granted.

If the browser lands on Authentik's own authorize/token URLs in the **MCP
server config**, the config is wrong. Authentik is only the login UI.

### After login

Ask the agent to look up SRQL (`lookup_srql_docs` with `devices` or `time:`)
or to run `in:devices limit:5`. Tools run as **your** user; RBAC matches the
HTTP API.

## Client credentials (automation)

Scripts and clusters that cannot open a browser still use
`grant_type=client_credentials`.

1. In the UI, open **Settings → API Credentials**.
2. Create a client with scopes **Read** and **MCP**.
3. Exchange the client id/secret for a JWT:

```bash
curl -X POST https://<host>/oauth/token \
  -d grant_type=client_credentials \
  -d client_id=YOUR_CLIENT_ID \
  -d client_secret=YOUR_CLIENT_SECRET
```

4. Send that token on every MCP request:

```
Authorization: Bearer <access_token>
```

Tokens last one hour. Request a new one when the current token expires. Revoking
or deleting the client, or passing its expiration date, ends its tokens at once.

SSO-mandated orgs should disable this for MCP:

```yaml
webNg:
  mcpClientCredentialsEnabled: "false"
```

That returns `unauthorized_client` when the granted scopes include `mcp`.
Clients that only request `read` / `write` are unchanged. The password
grant is not used for MCP.

Example Cursor / Claude Desktop / Grok config with a static bearer
(streamable HTTP) when you are **not** using the OAuth login above:

```json
{
  "mcpServers": {
    "serviceradar": {
      "url": "https://<host>/mcp",
      "headers": {
        "Authorization": "Bearer <access_token>"
      }
    }
  }
}
```

Use protocol revision `2025-03-26` if the client has not been updated for
`2026-07-28`. Older clients may need a local MCP HTTP proxy.

## Tools (v1, read-only)

| Tool | Purpose or equivalent endpoint |
| --- | --- |
| `execute_srql` | `POST /api/query` (raw SRQL; the `query` argument is passed through, with optional `limit` and opaque `cursor`) |
| `lookup_srql_docs` | Search grammar, cookbook, and catalog by short query (entity, operator, or task). Prefer this over dumping the catalog. |
| `get_srql_catalog` | `GET /api/srql/catalog`. Pass `entity` (for example `devices`) to load one entity; the full catalog is large. |
| `list_devices` | `GET /api/devices` |
| `get_device` | `GET /api/devices/:uid` (`uid` is a bound identifier, not SRQL) |
| `horizon_intel_lookup` | `GET /api/horizon/v1/intel/lookup` (`asn`, `prefix`, and `ip` are bound identifiers, not SRQL; requires `observability.events.view`) |
| `topology_blast_radius` | Bounded topology reasoning (`blast_radius` and `multi_hop_trace` query Dgraph; `shared_fate_spofs` and `customer_cone` call Horizon via `POST /api/horizon/v1/egress/shared-fate` and `POST /api/horizon/v1/egress/customer-cone`; requires `observability.events.view`) |
| `search_docs` | Search installed product docs by question or keyword. See [Docs search](#docs-search) for options. |
| `docs_outline` | Pass a source or node ID as `id` to browse pages or headings without body text. |
| `read_doc_section` | Read a page or section and its subsections by `node_id`. |

For `topology_blast_radius`, `shared_fate_spofs` and `customer_cone` require a
configured Horizon upstream that exposes the egress analysis endpoints and
return `horizon_not_configured` when Horizon is unconfigured or
`horizon_endpoint_unavailable` when the configured Horizon lacks the endpoint
(never an empty result). Both modes use server-assembled egress scope (for
`customer_cone`, `seed` must belong to the deployment's egress ASN scope,
otherwise `seed_outside_egress_scope` is returned) and map returned ASNs back
to internal devices; `blast_radius` and `multi_hop_trace` remain local to
Dgraph. See [Horizon control-plane proxy](./api-reference.md#horizon-control-plane-proxy)
for the shared egress proxy rules.

AshAi nests each tool's action arguments under `input`. Example `tools/call`:

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "method": "tools/call",
  "params": {
    "name": "get_device",
    "arguments": { "input": { "uid": "device-123" } }
  }
}
```

A flat `arguments` map is also accepted and wrapped the same way.

Logs, events, sweeps, and Horizon telemetry (`in:horizon_outages`,
`in:horizon_bgp`, `in:horizon_zombies`, `in:horizon_paths`,
`in:horizon_isp_accountability`) are queried with `execute_srql`, for example
`in:logs time:last_1h limit:50`. To continue pagination, repeat the same `query`
(and `limit`, if set) and pass the previous response's `pagination.next_cursor`
in the separate `cursor` argument rather than inside `query`; each page runs
through the same server-side authorization and SRQL translation as
`POST /api/query`.

For SRQL queries, MCP `initialize` instructions tell the agent to call
`lookup_srql_docs` before `execute_srql`. Full grammar/cookbook
resources remain available for clients that read MCP resources. Do not
expect the model to know SRQL from tool names alone.

Example `lookup_srql_docs` queries: `devices`, `time:`, `ssh`, `stats`,
`cpu`. The tool returns the matching sections only, not the whole catalog.

For deployment data, RBAC matches the HTTP API. For example, a viewer sees
what `GET /api/devices` would see.
There is no SystemActor path and no `authorize?: false`.

### Docs search

For installation, configuration and usage questions, MCP directs agents to
`search_docs`. All three docs tools require MCP access (`settings.mcp.manage`)
and work without SRQL permissions. They query public documentation stored in
CNPG without contacting [the published site](https://docs.serviceradar.cloud).

1. Pass `query` (1-500 characters) and optionally `limit` (1-10, default 5)
   to `search_docs`. Each ranked hit includes up to 2,000 characters of text
   and a published `url` to cite. Set `expand` to `"section"` to include
   subsections and combine overlapping hits, up to 4,000 characters per result.
2. To browse, call `docs_outline` with `id` set to `serviceradar-docs` for
   the sidebar or to a hit's `node_id` for the headings below it.
3. Pass a `node_id` from either tool to `read_doc_section` for up to 8,000
   characters. If `truncated` is true, check `omitted_node_ids` for nodes
   that did not fit in full. You can read individual subsections separately.

By default, core-elx loads any docs bundles it finds in
`/usr/share/serviceradar/docs_bundles` at startup. Set
`SERVICERADAR_DOCS_BUNDLE_DIR` to change the directory or
`SERVICERADAR_DOCS_BUNDLE_LOADER_ENABLED=false` to skip loading.
The `docs-search` health check warns if the loader finds no bundles or a
load fails. A failed update leaves the previous docs searchable.

Search uses BM25 when PostgreSQL preloads `pg_textsearch` and both search
indexes exist. The application role can detect preload without
`pg_read_all_settings`. If preload or either index is missing, search
selects PostgreSQL full-text ranking (`ts_rank_cd`) and the health check
reports a warning.

Before removing `pg_textsearch` from `shared_preload_libraries` or switching
to an image without it, drop both indexes while the library is still loaded.
ServiceRadar does not drop them automatically. The startup loader can
recreate them, so keep it from running on any core-elx replica until
PostgreSQL has restarted without the library.

```sql
DROP INDEX IF EXISTS platform.doc_chunks_body_bm25;
DROP INDEX IF EXISTS platform.doc_chunks_title_bm25;
```

Restarting without the library while either index remains is unsupported.
PostgreSQL refuses to query `platform.doc_chunks` (ERROR 55000), even when
search selects `ts_rank_cd`.

## Resources (SRQL teaching documents)

These are MCP resources (`resources/list` / `resources/read`), not tools.
They are compact agent-facing distillates, not the human Docusaurus pages.

| URI | What it is |
| --- | --- |
| `serviceradar://srql/grammar` | Token shape, operators, time, stats, bucket, common mistakes |
| `serviceradar://srql/entities` | Live entity-id table generated from the catalog |
| `serviceradar://srql/cookbook` | Copy-paste recipes (devices, logs, flows, Horizon telemetry, metrics, vulnerability assessments) |

The human [SRQL Tutorial](./srql-tutorial.md), [SRQL Reference](./srql-language-reference.md),
and [SRQL Cookbook](./srql-cookbook.md) stay in the docs site. Do not dump those
pages into `get_srql_catalog`; the catalog is a field inventory.

## Audit

Every initialize, tool call, denial, and auth failure is recorded on
**Settings → Audit → Events** as `mcp_session_initialized`, `mcp_tool_called`,
`mcp_tool_denied`, or `mcp_auth_failed`. OAuth consent, token issue, refresh,
grant revoke, IdP-session denial, and SLO revoke add `mcp_oauth_*` events.
For `search_docs`, the audit event records an argument digest and omits the
question text, even when the tool rejects the query. Result payloads and
IdP tokens are not stored.

## Related

- [API Reference](./api-reference.md) — HTTP auth and `POST /api/query`
- [Roles & Permissions](./rbac-and-roles.md)
- [Kubernetes (Helm)](./helm-configuration.md)
- [Docker Compose](./docker-setup.md)
- [Authentication](./auth-configuration.md)
