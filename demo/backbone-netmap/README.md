# Backbone NetMap

Reference `@carverauto/serviceradar-dashboard-sdk` package implementing an
Observium-style geographic backbone map powered by PostGIS device coordinates,
supported SRQL frames, and the bounded historical topology replay endpoint.

## Data Contracts

- Manifest ID: `dev.serviceradar.backbone-netmap`
- Capabilities: `srql.execute`, `map.deck.render`, `map.basemap.read`, `navigation.open`
- SRQL frames:
  - `devices`: `in:devices has_location:true limit:500`
  - `interfaces`: `in:interfaces limit:2000`
  - `device_metrics`: `in:timeseries_metrics metric_name:(cpu_pct,memory_pct,uptime_seconds) time:last_1h sort:timestamp:desc limit:2000`
  - `snmp_metrics`: `in:snmp_metrics time:last_1h sort:timestamp:desc limit:2000`
  - `gnmi_metrics`: `in:gnmi_metrics time:last_1h sort:timestamp:desc limit:2000`
- Live & historical replay API: `GET /api/v1/topology/replay`

## Features

- Aggregates georeferenced backbone devices by site with CPU %, memory %,
  uptime, availability, active alert counts, and per-member drilldown links.
- Renders speed-scaled directional links (`1G`, `10G`, `40G`, `100G`, `400G`)
  colored by utilization band (`idle`, `<20%`, `20-39%`, `40-59%`, `60-79%`,
  `>=80%`) in both deck.gl and SVG fallback modes.
- Highlights packet error and discard events with a high-contrast outline halo.
- Switchable map lenses: `utilization`, `errors`, `availability`.
- Historical replay scrubber with explicit Live mode toggle that strictly
  isolates historical frames from live telemetry.
- Canonical RBAC-protected drilldown links (`/devices/:uid`,
  `/devices/:device_uid/interfaces/:interface_uid`).
- Token-free SVG fallback basemap when no Mapbox token is configured.

## Verification

Run the contract and view-model unit suite directly with Node:

```sh
node --test netmap.test.mjs
```

All fixture records use RFC 5737 documentation IP space and `example.net`
hostnames.
