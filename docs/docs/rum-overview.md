---
sidebar_position: 1
title: Web Properties and RUM Overview
---

import RumDataFlowDiagram from '@site/src/components/RumDataFlowDiagram';

# Web Properties and Real User Monitoring (RUM)

ServiceRadar Real User Monitoring (RUM) pairs a sibling L7 **Web Property**
inventory (`in:websites`) with **Akamai `boomerang.js`** (`boomerang-sr.min.js`)
beacon ingestion so you can correlate Core Web Vitals, CDN edge-vs-origin
latency, corporate branch WAN health (`prefix_tags`), synthetic HTTP/TLS
checks, and backend OpenTelemetry traces in one place.

## Why Web Properties are separate from Devices

ServiceRadar's `Device` inventory (`ocsf_devices` and DIRE) models L2/L3 hosts
by MAC address, serial number, agent ID, and IP. Public websites are L7
services:

- Behind a CDN such as Akamai or Cloudflare, DNS resolves a site to rotating
  regional Anycast VIPs.
- Multiple websites frequently share a single Kubernetes Gateway VIP or load
  balancer IP.

Modeling websites as `ServiceRadar.Inventory.WebProperty` (`in:websites`) keeps
rotating CDN VIPs out of `ocsf_devices` and prevents false DIRE merges, while
still linking each website down to underlying infrastructure via
`WebPropertyBinding`:

- **Kubernetes public endpoints** (`HTTPRoute` / `Ingress` hostnames)
- **Origin devices** (operator-declared or direct non-CDN VIP match)
- **OpenTelemetry services** (via W3C `traceparent` correlation)
- **Active synthetic checks** (`ServiceCheck` and Solution Packs such as
  `io.serviceradar.http-api-and-tls-posture`)

## Data flow

<RumDataFlowDiagram />

All telemetry flows through NATS JetStream first and writes to the single
active telemetry store (StarRocks when enabled, CNPG otherwise; never both).

## Creating a Web Property

Navigate to **Websites** (`/websites`) and click **+ Add Web Property**:

| Field | Description | Example |
|---|---|---|
| **Name** | Human-readable label for the site. | `Example Storefront` |
| **Canonical Origin** | Normalized `scheme://host[:port]` unique key. | `https://shop.example.com` |
| **Environment** | `Production`, `Staging`, `Development`, or `Internal`. | `Production` |
| **Allowed CORS Origins** | Comma- or newline-separated origins permitted to POST beacons. | `https://shop.example.com, https://www.shop.example.com` |
| **Allowed Query Keys (non-PII)** | Optional query keys retained after URL scrubbing. All other query parameters and fragments are stripped at ingress. | `utm_source, utm_medium, utm_campaign, ref` |
| **Trace Propagate Origins** | Optional cross-origin API origins allowed to receive W3C `traceparent` headers. Leave blank for same-origin only. | `https://api.example.com` |
| **RUM Sample Rate** | Fraction of sessions sampled (`0.0` to `1.0`). | `1.0` |
| **RUM Enabled** | Enables or pauses beacon ingestion for this property. | Checked |
| **Anonymize IP** | Zeroes `/24` IPv4 and `/48` IPv6 client addresses after `prefix_tags` and Geo/ASN lookup. | Checked |

After saving, open the property detail page (`/websites/:id`) to view its
generated **`rum_site_key`** (`sr_rum_...`) and onboarding snippets. You can
rotate `rum_site_key` at any time; the collector invalidates the previous key
automatically via NATS policy updates.

:::note Public routing key, not a secret
`rum_site_key` is a public write-only routing and rate-limiting identifier
embedded in HTML served to browsers. It never grants read access to ServiceRadar
or OTLP ingestion. Internal OTLP tokens are never exposed to browsers.
:::

## Read a session summary from a site assistant

With `settings.networks.manage`, open the website's **RUM Session Summary
Credentials** panel, enter a name and select **Create Credential**. Copy the
client ID and one-time secret to the assistant's backend. Keep the secret and
bearer token out of browser code. The credential can read summaries for this
website only and grants no general API, SRQL or MCP access.

1. Send a form-encoded `POST /oauth/token` with `grant_type=client_credentials`,
   `client_id`, `client_secret` and `scope=rum.session_summary`. Personal OAuth
   clients cannot obtain this scope.
2. Send `POST /api/v1/rum/session-summary` with `Authorization: Bearer <access_token>`,
   `Content-Type: application/json` and the JSON body `{"session_id":"<rt.si>"}`.
   Use Boomerang's `rt.si` value (UUID followed by a hyphen and a base-36 suffix).
   The token selects the website.

The response includes `session_started_at`, `page_count`, `device_type`,
`entry_referrer_origin` and `pages`. It lists up to 50 distinct page views
in the last 24 hours, oldest first. `session_started_at` is the time of the
first view in that window. Each page has a sanitized `path`,
`first_seen_at` and `dwell_seconds`. Dwell measures the gap to the next listed
view, capped at 1,800 seconds, and is `null` on the final view.

The endpoint groups beacons before redacting and shortening paths. Two
views can therefore have the same displayed path and timestamp. Preserve
the order of `pages` and use `page_count` for the number of views returned.

Unknown and malformed IDs both return HTTP 200 with an empty `pages` array,
zero `page_count` and `null` for the other fields. The default limit is 120
requests per minute per client (HTTP 429). If the query fails or exceeds its
read budget, the endpoint returns HTTP 503.

**Rotate Secret** immediately invalidates the previous secret and issued
tokens. Save the new secret when shown and exchange it for a fresh token.
**Revoke** disables the client and its tokens immediately.

## Privacy and security controls at ingress

The Rust collector enforces these protections before any beacon reaches NATS
JetStream:

- **Site-key + `Origin` gate**: Unknown or rotated keys and disallowed origins
  are rejected in memory without querying CNPG.
- **Payload and rate limits**: Request bodies are capped at 64 KiB with
  per-key and per-subnet (`/24` IPv4, `/48` IPv6) token-bucket rate limits.
- **PII scrubbing**: Query strings (`?token=...`) and fragments (`#...`) are
  stripped from page URLs and referrers by default, keeping only explicitly
  allowlisted non-PII keys.
- **IP anonymization**: Client IPs are matched against `prefix_tags` and
  Geo/ASN in memory and then truncated (`/24` / `/48`) before persistence when
  **Anonymize IP** is enabled.

## Querying RUM data with SRQL and dashboards

ServiceRadar ships a built-in **Web RUM** dashboard
(`cloud.serviceradar.web-rum`) showing p75 Core Web Vitals (LCP, INP, CLS,
FCP, TTFB), Edge vs. Origin RTT vs. Browser Render breakdowns, Akamai CDN cache
status, branch `prefix_tags` / ASN cohorts, and route hotspots.

You can also query Web Properties and beacons directly with SRQL:

```sql
in:websites sort:name:asc limit:50
```

```sql
in:rum time:last_1h sort:observed_at:desc limit:50
```

```sql
in:rum time:last_24h cdn_cache_status:MISS lcp_ms:>2500 limit:50
```

## Next steps

- [Instrumenting Websites with Boomerang](./rum-instrumentation.md)
- [Akamai CDN and Server-Timing Integration](./rum-akamai-cdn.md)
