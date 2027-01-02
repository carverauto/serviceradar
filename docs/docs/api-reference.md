---
title: API Reference
---

# API Reference

ServiceRadar exposes a JSON HTTP API served by the ServiceRadar web
application. This page explains how to authenticate, run queries and
invoke operator actions against the API. Browse the [API catalog](/api/)
or see [Operator actions](#operator-actions). For session management,
account settings, CLI policy, lockouts, user groups, grants and password
resets, use the OpenAPI document served by your ServiceRadar instance at
`/api/docs/v1/admin/openapi.json`. It includes admin, self-service and
operator-action operations.

## Authentication

Check the operation's security requirements before choosing a credential.
Most requests use a session or a bearer token.

- **Session** — when the API is called from a logged-in browser session, the
  existing session cookie is used automatically. This is what the
  ServiceRadar UI itself relies on.
- **API credentials** - For scripts and integrations, create an OAuth client
  under **Settings > API Credentials** (`/settings/api-credentials`) or through
  the [self-service API](#session-and-account-management). Exchange its client
  ID and secret at `POST /oauth/token` with `grant_type=client_credentials`.
  Send the returned access token on each request:

  ```
  Authorization: Bearer <your-token>
  ```

Treat API tokens like passwords: store them in a secret manager or
environment variable, never in source control.

To let an IDE or agent use those credentials over the Model Context
Protocol, add the `mcp` scope and see the
[client credentials example](./mcp-integration.md#client-credentials-automation).

### Session and account management

CLI session management and the identity administration endpoints require
credentials tied to an active user. Both the token scope and the user's
permissions must allow the operation. Static API keys cannot authorize it.

The MCP session, mobile device and self-service account endpoints
(`/api/v1/mcp-sessions`, `/api/v1/mobile-devices` and `/api/v1/user/*`)
require an interactive user session. API keys and OAuth
API tokens cannot substitute for that session. For cookie-authenticated
changes, send the session's CSRF token in `x-csrf-token`. To change your
email, password or personal credentials, first reauthenticate in the same
browser session to enter sudo mode.

## Rate limits

Signed-in API requests count per user. Each user has a budget of 600 requests a
minute (`api_user`), kept for each combination of client IP and authenticated
user, so people behind one office address do not use up each other's budget.
The budget covers queries, the SRQL catalog, devices, camera and Proxmox console
sessions, recordings and their playlists, spatial endpoints, `/api/mobile/v1/*`
mobile app endpoints, MCP session and mobile device management,
`/api/v1/user/*`, `/api/horizon/*` and dashboard proxy requests, `/api/v2`
declarative checks and catalog requests, session keepalive, and
`/api/remote-access/*` session, WebRTC signaling, file-transfer, host-key,
recording, and desktop-target requests. Changing endpoints or tokens does not
create a separate allowance: an API token counts for the user it acts as.

Content security policy reports and northbound action callbacks carry no
signed-in user. Together they share 120 requests a minute per client IP
(`api_default`). Sign-in and token requests have the limits below.

These budgets exclude `/api/admin` and `/api/v1/cli-sessions`.
[Camera snapshots](./camera-recording.md#camera-snapshots) use a
separate `camera_snapshot` budget shared across cameras for each combination of
client IP and authenticated user. With more than one web-ng replica, each
replica counts on its own.

For signed-in routes, authentication runs first: requests rejected as
unauthenticated return `401` without consuming a user budget. Responses passing
through the limiter include `x-ratelimit-limit`, `x-ratelimit-remaining`, and
`x-ratelimit-reset` headers. When exhausted, requests receive `429` with
`error: "rate_limited"` and `retry_after` in a JSON response body. Wait for the
`retry-after` header's number of seconds before retrying, and reduce polling or
request bursts.

For bucket configuration and defaults, see
[`ServiceRadar.Security.RateLimiter`](https://github.com/carverauto/serviceradar/blob/staging/elixir/serviceradar_core/lib/serviceradar/security/rate_limiter.ex).
This is a request budget, not a concurrent-session cap or a limit on traffic
inside an established stream.

### Sign-in and token requests

These limits count failures, single devices or single login attempts, so people
behind one office address do not block each other. All windows are one minute
unless the table says otherwise.
An IPv6 address counts as its /64 network.

| Request | Limit | Bucket |
| --- | --- | --- |
| Password sign-in, on the web or with the OAuth password grant | 5 failures for one account from one address | `auth_password_account` |
| | 30 failures from one address over all accounts | `auth_password_address` |
| | 10 failures an hour for one known browser and account, in place of the two above | `auth_known_browser` |
| Single sign-on callback | 5 for one login attempt | `auth_oidc_attempt` |
| | 100 from one address that sign nobody in | `auth_oidc_failure` |
| `/oauth/authorize` | 60 for one user at one address | `oauth_authorize` |
| | 600 from one address when not signed in | `oauth_authorize_anonymous` |
| Token refresh, and revocation apart from it | 30 for one grant, which is one signed-in app installation | `oauth_grant` |
| Authorization code exchange | 10 for one code | `oauth_code` |
| Unknown refresh tokens, codes and revocations, and invalid back-channel logout tokens | 600 from one address, together | `oauth_bad_request` |

A password or single sign-on that succeeds uses up nothing, and a right password
clears the failures of that account at that address. Valid back-channel logout
tokens are never limited. An attempt counts while it is being checked, so
attempts sent at the same moment cannot pass a limit together on one web-ng
replica. A burst spread over several replicas can fill the limit once on each.
More than 30 password sign-ins at one moment from one address can therefore
receive `429`, even with right passwords. A known browser (below) does not.

Separately, 20 failed sign-ins for one account within an hour, over all
addresses, lock the account for an hour. An account that does not exist is
limited, locked and answered like one that does.

A browser that has signed in to an account with its password on a web form, or
set that password from a reset link, is known for 90 days, by an encrypted
cookie. Neither a lockout nor a full limit of its address stops it, and its
wrong passwords count towards neither. After 10 wrong passwords in an hour it is
treated like any other browser. Setting a new password makes prior browsers
unknown (when done from a reset link, that browser becomes known for the new
password). The OAuth password grant knows no browsers, so a lockout and the
limit of the address always apply to it: while others at the address have used
up the 30 failures, a grant with the right password receives `429` too.

A request over its limit receives `429` with `error: "slow_down"` and a
`retry-after` header from the OAuth endpoints. The web forms and the single
sign-on callback return to the sign-in page with a message.

An account that must sign in with SSO cannot sign in with a password on the web
forms or the OAuth password grant. The answer, the limits and the count towards
the lockout are those of a wrong password. **Settings -> Audit Trail** shows the
reason `local_login_denied`.

The OAuth password grant refuses a request that carries the `Origin` of another
site with `400`, so that a web page cannot use up the limits of its visitors.
Bodies of sign-in and `/oauth` requests are limited to 64 KiB.

## Request body limits

The default limit for a JSON, form or multipart body is 1 MiB. This includes
writes through the Horizon and dashboard package proxies. For multipart
requests, files, fields, part headers and boundaries share that limit.

The following routes accept larger JSON documents.

| Route | JSON body limit |
| --- | --- |
| `POST /api/v2/catalog/packs/import`, `POST /api/v2/catalog/packs/export`, `POST /api/v2/catalog/repositories/{id}/gitops/push` | A 25 MiB archive in base64 plus 1 MiB |
| `POST /api/admin/devices/import`, `PATCH /api/devices/metadata/batch`, `POST /api/v1/validation-runs` | 8 MiB |
| `POST /api/v1/scans` | 4 MiB, which is also the most an agent receives in one scan command. Split a longer target list into several scans. |
| `POST /api/v2/declarative-checks`, `/import`, `/test-run` and `/{slug}/test-run`, `PUT /api/v2/declarative-checks/{slug}` | 4 MiB |
| `POST /api/admin/plugin-packages`, `POST /api/admin/plugin-assignments`, `PATCH /api/admin/plugin-assignments/{id}` | 4 MiB |
| `POST /api/northbound/action-callbacks/{job_id}` | 4 MiB |

For these multipart uploads, all non-file fields share a separate 1 MiB limit.

| Route | Limit for all files in one request |
| --- | --- |
| `POST /api/v1/dashboard-packages` | 64 MiB. The manifest can be up to 256 KiB and the renderer up to 50 MiB by default. |
| `POST /api/v2/catalog/packs/import` | 8 MiB. Send a larger archive as base64 in a JSON body. |

The server reads the northbound callback before authentication to verify the
signature over the exact request bytes. For all other requests in the tables,
it authenticates the caller before reading the body. If you use a browser
session, send the CSRF token in the `x-csrf-token` header. The server checks
it before it can read a token in the body. Bearer tokens and API keys are
unaffected.

Topology filter POSTs have a 64 KiB limit. The automation callback for
`remote_access.ssh_ca.bundle.read` has a 4 KiB limit and returns `401` with
`callback_denied` if the body exceeds it. These limits and the sign-in and
`/oauth` limits above apply even when the path contains percent-encoded
characters or ends in a slash.

If a body exceeds the limit that applies to its route and content type, the
server normally returns `400` with `error: "malformed_request"`. A JSON
document made of very many small values can receive the same answer below its byte
limit, because it needs too much memory to decode. Split a large import into
several requests.

Over HTTP/1.1, a response to a body that the server refuses or does not read to
its end normally carries `connection: close`. The server can also close the
connection without that header: after the `403` for a missing CSRF token, after a
`400` for an invalid query string, when a body stops arriving and times out,
after a redirect from HTTP to HTTPS, and on the socket paths under `/live` and
`/socket`. Treat any connection that closes after a refusal as final and open a
new one for the next request. If you are still uploading, your client may see a
connection reset instead of the response. HTTP/2 connections stay open.

## Run an SRQL query — `POST /api/query`

The `/api/query` endpoint executes a [ServiceRadar Query Language
(SRQL)](./srql-language-reference.md) query and returns the result set. SRQL is
ServiceRadar's read-only query language — the only query language you need; it is
the same language used throughout the UI. Results are scoped to the caller's
authorization.

Send a JSON body with a `query` field. An optional `limit` caps the number of
rows returned.

```bash
curl -X POST https://your-serviceradar-host/api/query \
  -H "Authorization: Bearer $SERVICERADAR_API_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"query": "in:devices", "limit": 50}'
```

A successful response looks like:

```json
{
  "results": [
    {
      "uid": "192.168.1.10",
      "hostname": "core-switch-01",
      "ip": "192.168.1.10",
      "last_seen": "2026-05-20T14:15:22Z"
    }
  ],
  "pagination": {
    "next_cursor": null,
    "prev_cursor": null,
    "limit": 50
  },
  "viz": null,
  "error": null
}
```

An answer about vulnerabilities also has a `notice` while no
[vulnerability data](./endpoint-software-security.md#vulnerability-service) is
held, none has been downloaded yet, the service is not reachable, does not accept
the key or its subscription ended, or the held data is old, outdated or expired.
Without rows, such an answer does not mean that there are no vulnerabilities.

If the query is invalid, the API responds with `400 Bad Request` and an
`error` message:

```json
{ "error": "missing required field: query" }
```

A query that runs longer than the server allows is also a `400`; its message asks
for a shorter time range. If the database cannot be reached or fails, the API
responds with `503 Service Unavailable`, a `Retry-After` header and the `error`
code `temporarily_unavailable`. The cause is in the server's log.

For pagination across large result sets, pass the `next_cursor` value from a
response back as the `cursor` field (with `direction: "next"`) on the
following request.

### Retired sysmon JSON:API resources

The dedicated `/api/v2/cpu_metrics`, `/api/v2/memory_metrics`,
`/api/v2/disk_metrics`, `/api/v2/process_metrics`, their `_hourly` routes,
and `/api/v2/cpu_cluster_metrics` have been removed. Use `POST /api/query`
with the [sysmon SRQL queries](./srql-language-reference.md#aggregation-with-stats)
instead. The legacy CNPG tables, rollups and migrations remain in place.

## Discover the SRQL catalog — `GET /api/srql/catalog`

The `/api/srql/catalog` endpoint returns the canonical client-side reference for
SRQL entity names, grouped fields, control tokens, and operators. Browser
editors use it for completions and validation hints instead of embedding their
own field lists.

The endpoint uses the same authentication options as the rest of the API. The
body is scoped to the caller. The response returns `ETag` and
`Cache-Control: private, no-cache`. Send `If-None-Match` and reuse a stored
catalog only when the server responds with `304 Not Modified`.

```bash
curl https://your-serviceradar-host/api/srql/catalog \
  -H "Authorization: Bearer $SERVICERADAR_API_TOKEN"
```

To inspect the response with `jq`, pipe the command above to
`jq '{version, control_tokens, operators, logs: .entities.logs}'`.
Check the entity metadata for options such as
[resource context](./srql-language-reference.md#resource-context).
The global `control_tokens` list alone cannot tell you which options the
caller can use on a given source.

`version` is the raw catalog digest. The `ETag` header wraps the same digest in
quotes for HTTP validation; send the quoted header value back in
`If-None-Match`.

## Alert rules and telemetry via JSON:API

The `/api/v2` JSON:API surface supports automated provisioning of stateful
alert rules and event promotion rules, alongside read-only log, service-status,
capacity-forecast, metric, and trace collections. Use `Accept: application/vnd.api+json` and,
for request bodies, `Content-Type: application/vnd.api+json`.

Stateful alert rules support listing, reading by ID, creating, updating,
and deleting at `/api/v2/stateful-alert-rules`. The `/active` collection
returns enabled rules. Send a JSON:API `data` object with
`type: "stateful-alert-rule"` and an `attributes` object; updates also carry
the rule's `id`. For rule behavior and incident controls, see
[Rule Builder](./rule-builder.md). Templates and alert engine state/history
are not exposed by this mount.

Event rules support listing and creating at `/api/v2/event-rules`, and
reading, updating, and deleting at `/api/v2/event-rules/{id}`. The
`/api/v2/event-rules/active` collection returns enabled rules. Send a
JSON:API `data` object with `type: "event-rule"` and an `attributes` object;
updates also carry the rule's `id`. For log promotion, set `source_type`
to `"log"` and supply the `match` criteria and `event` attributes. Creating,
updating, or deleting a rule immediately invalidates the log promotion rule
cache, so the next read reflects the mutation. Unauthenticated listing
returns an empty `data` array; unauthenticated mutations are denied.

Event rule reads (list, active list, and detail) require
`observability.rules.view`. Creating, updating, and deleting require
`observability.rules.create`, `observability.rules.update`, and
`observability.rules.delete`, respectively. Custom profiles can grant or
revoke each permission independently of the user's base role. A write
permission permits its operation without view permission; it does not grant
GET access. Without view permission, lists return an empty `data` array and
detail requests return 404. Profile changes affect subsequent authenticated
requests without replacing the bearer token. Built-in role defaults and the
internal system bypass remain supported. Rule permissions do not grant RBAC
profile management; see [Roles & Permissions](./rbac-and-roles.md).

Stateful alert rule reads retain the viewer-or-higher policy; mutations
require an operator or administrator, with the internal system bypass.
OAuth2 API bearer grants are enforced at the shared API boundary before
JSON:API dispatch and before every `:api_key_auth` controller. A `read` grant
permits `GET`, `HEAD`, and `OPTIONS` plus the audited read-only `POST`
exceptions (`/api/query`, `/api/admin/topology/route-analysis`,
`/api/mobile/v1/dashboards/authored/{id}/panels/{panel_id}/data`,
`/api/mobile/v1/dashboards/package/{slug}/panels/{panel_id}/data`,
`/api/mobile/v1/dashboards/package/{slug}/panels/{panel_id}/layers/{layer_id}/data`,
and `/api/v1/identity/resolve` batch resolution), except the FieldSurvey ingest
upgrades (`GET /v1/field-survey/:session/rf-observations`, `pose-samples`,
and `spectrum-observations`), which require `write` or `admin` because the
upgrade claims a session and opens a stream (the `auth-check` probe stays a
read); every other mutation requires
`write` or `admin` as well as the credential owner's resource permissions.
Empty grants and narrow CLI grants cannot inherit the owner's full authority
on these routes. Through the UserAuth boundary, API bearer tokens are confined
to data routes under `/api` and `/topology` and cannot enter
browser credential authorization; routes mounted on `:api_key_auth` (including
`/v1/field-survey` reads) keep their mounted reach subject to the same
method gate. Browser sessions and user access tokens retain their existing
resource authorization.

Telemetry collections use bounded offset pagination even when no page is
requested. Use `page[limit]` and `page[offset]` and follow response pagination
links to retrieve subsequent pages. Treat each returned JSON:API `id` as an
opaque value, including composite IDs for telemetry; do not reconstruct IDs
from individual attributes. When the warehouse serves a log, timeseries, OTel
metric, or trace collection, a filter or sort on a column that table does not
store is rejected and the error names the field.

For the generated route inventory, accepted fields, and response schemas,
fetch `/api/v2/open_api` from your authenticated deployment. For the committed
schema's generation, path conventions, and drift checks,
see the [OpenAPI dump task](https://github.com/carverauto/serviceradar/blob/staging/elixir/web-ng/lib/mix/tasks/serviceradar/openapi/dump.ex).

## Operator actions

Use the OpenAPI documents on your deployment to look up paths, request
fields and responses.

- `GET /api/docs/v1/admin/openapi.json` covers endpoint inventory cache and
  cohort queries, fresh scans, northbound device actions, single and bulk MTR
  traces, bulk alert actions, Netperf configuration and runs, background job
  triggers, and edge dead-letter inspection, replay and purge.
- `GET /api/v2/open_api` includes the mobile routes under the `mobile` tag.
  The `mobile` scope allows single and bulk MTR traces and bulk alert
  acknowledgement, snooze and unsnooze. Resolve alerts individually.

Use a credential tied to an active user. The server checks the user's
current permissions as well as the token's scope. For non-mobile actions,
a read-only API token cannot submit a POST, even to query an agent's cache.
When a request body is required, send a JSON object with
`Content-Type: application/json`.

A `202 Accepted` response means the work may still be pending. For bulk alert
actions, check both `succeeded` and `failed` before retrying any alerts.

## Traffic and power accounting

Open `/accounting` for traffic or `/power` for datacenter power. For narrow
API tokens tied to a user, use `accounting.read` for reads or `accounting.manage` for reads
and writes. The caller needs `accounting.view` for reads and
`accounting.manage` for configuration and finalization. Sending a statement
manually requires `accounting.statements.send`. Setting recipients or changing
automatic delivery requires that permission in addition to `accounting.manage`.

### Set up metering

- **Traffic** - Create an account with `POST /api/v1/billing/accounts`.
  Add each member port with `POST /api/v1/billing/accounts/:id/ports` using
  `device_uid` and `interface_uid`. Enable SNMP polling of inbound and
  outbound octet counters on each port.
- **Capacity** - Create a group with `POST /api/v1/accounting/backbone-groups`
  and read its per-link and combined rates with
  `GET /api/v1/accounting/backbone-groups/:id/series`. Each link's **Now**
  value uses the latest group bucket and reads zero if the link did not report.
  Transfer totals count only the portion of each observed five-minute bucket
  inside the requested window.
  To compare traffic with errors and discards, use
  `GET /api/v1/accounting/interfaces/:uid/dual-axis?device_uid=<uid>`.
  Both queries default to the last 24 hours. Supply ISO 8601 timestamps
  with time zone offsets in `start` and `end` to select another range.
- **Power** - Check [SNMP polling](./snmp.md#build-polling-plans) from the
  device's **Power** tab or with `GET /api/v1/devices/:uid/power`. You can
  inspect readings before adding the device to the topology. Manage connections with
  `GET/POST /api/v1/power/topology/edges` and
  `PATCH/DELETE /api/v1/power/topology/edges/:id`, and inspect
  `GET /api/v1/power/topology`. Each combination of `source_uid`, `target_uid`,
  `phase`, and `feed` must be unique, even when phase or feed is omitted.
  Create an account with `POST /api/v1/power/billing-accounts`. Set
  `scope_kind` to `rack`, `suite`, `cage`, or `colocation_feed` and supply
  `scope_ref`. By default, both endpoints of each edge whose feed, endpoint
  UID, or endpoint label matches `scope_ref` contribute to the account.
  Set `target_device_uids` to a nonempty list to select meters explicitly
  and avoid counting the same load at multiple points.
  The estimate adds energy in kWh times `kwh_rate` to peak demand in kW
  times `demand_kw_rate`.

Traffic accounting averages each port's inbound and outbound rates in
five-minute UTC buckets, then sums the ports in each direction. For each
bucket, `calculation_method` selects the larger total (`max_in_out_5m`,
the default), their sum (`combined_5m`), or one direction (`in_only_5m`
or `out_only_5m`). Missing ports contribute zero in partial buckets.
Empty buckets are excluded. For N observed buckets, the billable rate is
the value at rank `ceil(0.95 * N)` in ascending order, counting from one.
The estimate multiplies that rate in Mbps by `rate_per_mbps`.

### Close a period and send a statement

The daily job at 00:05 UTC schedules monthly closes for active accounts
whose `billing_day` (1 through 28) falls on that date. The period ends at
00:00 UTC that day. To email statements automatically after either a
scheduled or a manual close, configure [outbound mail](./outbound-mail.md),
set `recipient_emails` and enable `auto_email_on_close`. Update an existing
account with `PATCH /api/v1/billing/accounts/:id` for traffic or
`PATCH /api/v1/power/billing-accounts/:id` for power. Disable automatic
delivery before or while clearing the recipient list.

Check telemetry coverage before closing. Traffic accounts need at least
one active member port. For a manual close, send `period_start` and
`period_end` as ISO 8601 timestamps aligned to five-minute UTC boundaries.
The end must follow the start and cannot be in the future.

Closing preserves the period and its PDF. If the API returns HTTP 503
because it could not queue automatic email, the period may already be
closed. Retry with the same account and window to reuse the stored
statement and queue any pending email.

All paths below are relative to `/api/v1`. Use the account ID for the first
two operations and the returned period ID for download and email.

| Operation | Traffic | Power |
| --- | --- | --- |
| List periods (GET) | `/billing/accounts/:id/periods` | `/power/billing-accounts/:id/periods` |
| Finalize (POST) | `/billing/accounts/:id/periods/finalize` | `/power/billing-accounts/:id/periods/finalize` |
| Download (GET) | `/billing/periods/:id/statement.pdf` | `/power/billing-periods/:id/statement.pdf` |
| Email (POST) | `/billing/periods/:id/send` | `/power/billing-periods/:id/send` |

Downloads and email use the stored PDF after verifying its SHA-256 digest.
Compare the downloaded file's digest with `statement_sha256` on the period
or the `X-Statement-SHA256` response header.

Use `recipients` for manual email and `recipient_emails` for automatic
delivery. Both require a nonempty array of up to 25 distinct email addresses
to send. An invalid or blank entry rejects the entire list. Each recipient
gets a separate message. Manual requests can include a `notes` string.
The period's `email_dispatched_at` records the latest dispatch of either
kind. A manual send leaves `auto_email_dispatched_at` unchanged and does
not cancel a pending automatic send.

## Routing and switching inventory

These authenticated GET requests return JSON under `data`. Narrowly scoped
clients need the listed scope in addition to the caller's RBAC permission.

| Paths relative to `/api/v1/` | Narrow scope | Permission |
| --- | --- | --- |
| `routing/bgp`, `routing/igp`, `routing/bfd`, `routing/l2vpn` | `routing.read` | `observability.events.view` |
| `l2/vlans`, `l2/stp`, `l2/arp`, `l2/fdb`, `l2/lags` | `l2.read` | `devices.view` |
| `ipam/subnets`, `subnets/explore` | `l2.read` | `devices.view` |

Use `GET /api/v1/routing/bgp?source=snmp` to list [unified peers](./bgp-routing.md#routing-control-plane)
whose selected source is SNMP. Routing lists accept `limit` and `offset`.

Use `GET /api/v1/routing/bfd?flapping=true` to restrict `data` to flapping
sessions. The top-level `summary` still covers the fleet. Its `totals` and
`by_os` count current sessions. In `periods`, `up` and `down` count telemetry
samples and `flaps` counts recorded state transitions over the last hour,
24 hours and seven days. One session can contribute many samples.
Each session in `data` includes a `timeline` with the same counters for
that session over `1h`, `24h` and `7d`. Sessions are identified by
`device_uid`, `vrf`, `local_ip`, `remote_ip` and `interface_name`.
If the session, timeline or summary query fails, the endpoint returns
HTTP 503 with `{"error":"bfd_telemetry_unavailable"}`.

Use `mac_address` to filter both `l2/arp` and `l2/fdb` by MAC address.

Both [Subnet Explorer](./discovery.md#switching-inventory-and-subnet-explorer)
paths accept `cidr` for a single prefix. Without `cidr`, `limit` and `offset`
page through distinct networks after normalization. In either mode, `q`
matches the network CIDR or an IP or MAC in its ARP/NDP entries before
pagination, including entries for assigned addresses. Host details are bounded,
so the utilization counts can exceed the number of hosts listed.
Routing peers contribute to utilization and `routing_count` even when
`routing_entries` is empty. Viewing peer details also requires the routing
permission and, for narrowly scoped clients, the routing scope listed above.

A nonempty `trace` takes precedence
and returns `arp_entries` and `switchports`, for example
`GET /api/v1/subnets/explore?trace=192.0.2.10`.

## Horizon control-plane proxy

`GET`, `POST`, and `DELETE /api/horizon/{version}/*` forward allowlisted
Horizon control-plane requests to a configured Horizon upstream with
server-side Bearer key injection, so Horizon API keys are never exposed to the
browser. All routes sit inside the authenticated `/api` scope (browser session
or Bearer JWT/API token) and count toward the user's
[`api_user` request budget](#rate-limits).

Allowlisted routes and required permissions:

| Method | Path | Upstream path | Permission |
| --- | --- | --- | --- |
| `GET` | `/api/horizon/v1/feeds/status` | `/api/v1/feeds/status` | `observability.events.view` |
| `GET` | `/api/horizon/v1/vendor-status` | `/api/v1/vendor-status` | `observability.events.view` |
| `GET` | `/api/horizon/v1/statuspages` | `/api/v1/statuspages` | `observability.events.view` |
| `GET` | `/api/horizon/v1/intel/lookup` | `/api/v1/intel/lookup` | `observability.events.view` |
| `GET` | `/api/horizon/v1/weathermap/timeline` | `/api/v1/weathermap/timeline` | `observability.events.view` |
| `GET` | `/api/horizon/v1/paths/dag` | `/api/v1/paths/dag` | `observability.traces.view` |
| `GET` | `/api/horizon/v1/bgp/sankey` | `/api/v1/bgp/sankey` | `observability.events.view` |
| `GET` | `/api/horizon/v1/bgp/zombies`, `/api/horizon/v2/bgp/zombies` | matching upstream version | `observability.events.view` |
| `GET` | `/api/horizon/{v1,v2}/bgp/watchlist`, `/api/horizon/{v1,v2}/bgp/watchlist/events` | `/api/v2/bgp/watchlist`, `/api/v2/bgp/watchlist/events` | `observability.events.view` |
| `POST` | `/api/horizon/{v1,v2}/bgp/watchlist` | `/api/v2/bgp/watchlist` | `settings.integrations.manage` |
| `DELETE` | `/api/horizon/{v1,v2}/bgp/watchlist/{id}` | `/api/v2/bgp/watchlist/{id}` | `settings.integrations.manage` |
| `GET` | `/api/horizon/v1/snapshots`, `/api/horizon/v1/snapshots/{id}` | matching upstream path | `observability.events.view` |
| `POST` | `/api/horizon/v1/snapshots` | `/api/v1/snapshots` | `settings.integrations.manage` |
| `DELETE` | `/api/horizon/v1/snapshots/{id}`, `/api/horizon/v1/snapshots/{id}/share` | matching upstream path | `settings.integrations.manage` |
| `GET` | `/api/horizon/v2/reports/isp-accountability`, `/api/horizon/v2/reports/isp-accountability/live`, `/api/horizon/v2/reports/isp-accountability/{id}` | matching upstream path | `observability.events.view` |
| `POST` | `/api/horizon/v2/reports/isp-accountability` | `/api/v2/reports/isp-accountability` | `settings.integrations.manage` |
| `DELETE` | `/api/horizon/v2/reports/isp-accountability/{id}` | `/api/v2/reports/isp-accountability/{id}` | `settings.integrations.manage` |
| `POST` | `/api/horizon/v2/agents/enrollment-tokens` | `/api/v2/agents/enrollment-tokens` | `settings.integrations.manage` |
| `POST` | `/api/horizon/v1/egress/status` | `/api/v1/egress/status` | `observability.events.view` |
| `POST` | `/api/horizon/v1/egress/shared-fate` | `/api/v1/egress/shared-fate` | `observability.events.view` |
| `POST` | `/api/horizon/v1/egress/customer-cone` | `/api/v1/egress/customer-cone` | `observability.events.view` |

Unlisted paths, unsupported methods, invalid IDs, and path-traversal or
percent-encoded slash/dot sequences return `404`. Query strings must use valid
RFC 3986 syntax without control characters and must not include a `token` query
parameter (`400` with `{"error": "invalid_query"}`); invalid `POST` JSON bodies
return `400` with `{"error": "invalid_body"}`.

For the three `POST /api/horizon/v1/egress/*` endpoints, ServiceRadar builds
the upstream `asns`, `prefixes`, and `addresses` scope server-side from this
deployment's egress data. Any non-empty URL query string returns `400`
(`invalid_query`), and any caller-supplied scope fields, customer-target
fields, unknown keys, or out-of-bounds values return `400` (`invalid_body`).
Allowed JSON body fields are: `{}` only for `/egress/status`; optional
`min_targets` (`1..200`, default `2`) and `limit` (`1..200`, default `50`,
truncating returned `nodes` with `nodes_truncated: true` when exceeded) for
`/egress/shared-fate`; and optional `seed` (an ASN in the deployment's egress
ASN scope), `max_hops` (`1..8`, default `4`, forwarded upstream as
`max_depth`), and `limit` (`1..200`, default `50`) for `/egress/customer-cone`.
These routes also return `422` (`empty_egress_scope` when no egress scope is
configured, or `seed_outside_egress_scope` when `seed` is outside the
deployment's egress ASNs) and `503` (`egress_scope_unavailable` when loading
the egress scope fails).

Upstream configuration is resolved server-side from an enabled
`ServiceRadar.Integrations.HorizonSettings` singleton first (`api_base_url`
plus inline or secret-backed `watchlist_api_key` or `api_key`), then a legacy
enabled `cloud.serviceradar.horizon-feed` plugin assignment (`api_base_url`
plus `watchlist_api_key` or `api_key`, resolving `watchlist_api_key_secret_ref`
and `api_key_secret_ref` via `SecretRefs`), falling back to
`:serviceradar_web_ng, :horizon_proxy` or `:serviceradar_core,
:horizon_egress_lookup` application config or `SERVICERADAR_HORIZON_API_URL`
and `SERVICERADAR_HORIZON_API_KEY`. The upstream base URL must use `https://` with
no userinfo, query, fragment, or control characters, and must not target
loopback, unspecified, link-local, cloud metadata, multicast, or reserved
addresses (directly or via DNS resolution). Upstream redirects are disabled;
`GET` requests retry once after 50 ms on stale pooled-connection errors
(`:closed`, `:econnreset`, and HTTP/2 `:unprocessed` or `:pool_not_available`)
without retrying timeouts or upstream HTTP responses, while `POST` and `DELETE`
requests never retry. Non-`204` responses include `Cache-Control: no-store` and
a JSON `Content-Type`, and error states map to `503` (`horizon_not_configured`),
`502` (`horizon_upstream_invalid` or `horizon_upstream_unavailable`), and `504`
(`horizon_upstream_timeout`).

## Ad-hoc scan targets

ServiceRadar checks the inventory restriction at dispatch for every ad-hoc
scan, even if the requester cannot read the policy. Changes apply to the
next submission from an open scan page. The restriction defaults to off
when no policy has been saved. If the policy lookup fails, ServiceRadar
restricts scans to inventory until the lookup succeeds.

When restricted, each target must match the inventory IP of a non-deleted
device the requester can view. Without `devices.view`, every target fails
this check. If any target fails, ServiceRadar refuses the entire scan,
creates no agent command, and removes the pending run from scan history.

`POST /api/v1/scans` returns HTTP 409 with `error` set to
`targets_not_in_inventory` and only the rejected addresses in `missing`.
The scan page lists those addresses and lets users with permission add
missing devices before retrying.

## Device location and topology replay

Use an active user-bound credential for `/api/v1/devices/{uid}/location`.
The narrow scope is `devices.location`. Reading requires `devices.view` and
changes also require fleet-wide `devices.update`.

- `GET` returns the current point, coordinates, site labels, source and pin
  state under `data`.
- `PATCH` requires both `latitude` and `longitude` in the JSON body. Optional
  fields are `site_code`, `site_name` and `location_pinned` (defaults to `true`).
  The source becomes `manual`. Invalid coordinates return HTTP 422.
- `DELETE` performs the same operation as
  [Clear Coordinates](./device-configuration.md#geo-location).

`GET /api/v1/topology/replay` requires an authenticated user with
`devices.view` or `settings.networks.manage`. The narrow scope is `topology.read`.
Historical snapshots in `data.frames` include nodes and directional edges.
`data.live.edges` contains current links only, independent of the requested window.

Supply ISO 8601 `start` and `end` timestamps for an inclusive window of up to
30 days. By default, `end` is now and `start` is 24 hours earlier. The API returns
the oldest matching frames first. The positive `limit` defaults to 120 frames
and is capped at 240. Narrow the window to retrieve more recent frames if
the response reaches the limit.

## Optical and hardware health

These authenticated GET requests require `devices.view`. For narrow-scoped
clients, use `optical.read`. Successful responses wrap the result in `data`.

`/api/v1/optical-health` and `/api/v1/transceivers` return the same fleet
view. The summary counts the whole fleet. Filters apply to the returned
items and health groups. For example, request
`/api/v1/optical-health?margin_flag=rx_low&limit=50` to find receivers
near or below their lower threshold. The default limit is 200, up to 500.

Under `/api/v1/devices/{uid}/`, use `optical-health` for a device's optics,
`hardware-health` for its summary, or `sensors`, `hardware-entities` and
`hardware-resources` for individual lists. Use `availability-heatmap` for
[daily availability](./device-configuration.md#optical-and-hardware-health).
Its `days` parameter defaults to 365 and accepts 1 through 366.

## Other endpoints

Other endpoints include:

- `GET /api/devices` and `GET /api/devices/{uid}` — browse the device
  inventory.
- `GET /api/devices/ocsf/export` — export devices as OCSF Device objects.
- `GET /api/devices/deleted-seen`, `GET /api/devices/deleted-seen/summary`
  and `POST /api/devices/{uid}/deleted-seen/*`:
  review deleted devices that something still finds, and restore them,
  keep them deleted or add a separate device. See [Network
  Sweeps](./network-sweeps.md#deleted-devices-that-a-sweep-still-finds).
- `GET` and `POST /api/v1/identity/resolve` — turn an address into a device
  UID without probing it. See [Resolve a Device
  Identity](./identity-resolve.md).
- `PUT` and `DELETE /api/devices/{uid}/source-facts/{fact_key}` — report or
  withdraw a device's switch port or VLAN as an external source. See [Device
  Source Facts API](./device-source-facts.md).
- `GET /api/v1/source-inventory` — read a collection-consistent, cursor-paginated
  snapshot emitted by an approved inventory plugin. The `source` and `instance`
  query parameters are required.
- `GET /health` — unauthenticated readiness probe.
- `/api/admin/*` - administrative operations with permissions specific to
  each action.

## Learn more

- [SRQL Tutorial](./srql-tutorial.md) — a hands-on introduction to writing
  SRQL queries.
- [SRQL Language Reference](./srql-language-reference.md) — the complete SRQL
  syntax reference.
- [Published API specification](/api/) - the rendered OpenAPI document.
