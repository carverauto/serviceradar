# Backbone NetMap

Reference `@carverauto/serviceradar-dashboard-sdk` package implementing an
Observium-style geographic backbone map powered by PostGIS device coordinates,
supported SRQL frames, and the bounded historical topology replay endpoint.

## Data Contracts

- Manifest ID: `dev.serviceradar.backbone-netmap`
- Capabilities: `srql.execute`, `map.render`
- SRQL frames:
  - `devices`: `in:devices has_location:true limit:500`
  - `interfaces`: `in:interfaces limit:2000`
  - `device_metrics`: `in:timeseries_metrics metric_name:(cpu_pct,memory_pct,uptime_seconds,latency_ms) latest:true limit:2000`
  - `snmp_metrics`: `in:snmp_metrics latest:true limit:2000`
  - `gnmi_metrics`: `in:gnmi_metrics latest:true limit:2000`
- Historical replay API: `GET /api/v1/topology/replay`

## Features

- Aggregates georeferenced backbone devices by site with CPU %, memory %,
  uptime, availability, and active alert counts.
- Renders speed-scaled directional links (`1G`, `10G`, `40G`, `100G`, `400G`)
  colored by utilization band (`idle`, `<20%`, `20-39%`, `40-59%`, `60-79%`,
  `>=80%`).
- Highlights packet error and discard events with a high-contrast outline halo.
- Switchable map lenses: `utilization`, `errors`, `availability`, `latency`.
- Historical replay scrubber for stepping through timestamped topology frames.
- Canonical RBAC-protected drilldown links (`/devices/:uid`, `/interfaces/:uid`).
- Token-free SVG fallback basemap when no Mapbox token is configured.

## Verification

Run the contract and view-model unit suite directly with Node:

```sh
node --test netmap.test.mjs
```

All fixture records use RFC 5737 documentation IP space and `example.net`
hostnames.
