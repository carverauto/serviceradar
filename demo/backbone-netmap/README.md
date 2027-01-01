# Backbone NetMap

Reference `@carverauto/serviceradar-dashboard-sdk` package implementing an
Observium-style geographic backbone map powered by PostGIS device coordinates,
supported SRQL frames, and the bounded historical topology replay endpoint.

## Data Contracts

The [dashboard manifest](./dashboard.config.mjs) defines the package ID,
capabilities, and required and optional SRQL frames. See the
[topology replay API](../../docs/docs/api-reference.md#device-location-and-topology-replay)
for permissions, time windows, and frame limits.

## Features

- Groups georeferenced devices by site code. Devices without a code are
  grouped by site name or shown individually if both labels are missing.
  Cards show the active alert count or, when zero, the site health.
  They show average CPU and memory use and the shortest uptime among
  devices reporting each metric. Live CPU
  usage averages the latest sample from each core before averaging devices.
- Renders speed-scaled directional links (`1G`, `10G`, `40G`, `100G`, `400G`)
  colored by utilization band (`idle`, `<20%`, `20-39%`, `40-59%`, `60-79%`,
  `>=80%`) in both deck.gl and SVG fallback modes.
- Highlights packet error and discard events with a high-contrast outline halo.
- Switchable map lenses: `utilization`, `errors`, `availability`.
- Choose **Replay** to view the selected snapshot, even when only one is
  available. With multiple snapshots, drag the slider or choose **Play**.
  Replay uses only recorded data. Choose **Live** to return to current data.
- Device and interface drilldowns require the dashboard host to approve
  `navigation.open`. The destination still checks the viewer's permissions.
- Token-free SVG fallback basemap when no Mapbox token is configured.

## Verification

Run the contract and view-model unit suite directly with Node:

```sh
node --test netmap.test.mjs
```

All fixture records use RFC 5737 documentation IP space and `example.net`
hostnames.
