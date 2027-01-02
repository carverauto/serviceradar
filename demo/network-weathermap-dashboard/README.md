# Network Weathermap Dashboard (`io.serviceradar.network-weathermap-dashboard`)

`@carverauto/serviceradar-dashboard-sdk` browser-module dashboard bundled inside
the built-in `network-weathermap` Solution Pack (`elixir/serviceradar_core/priv/solution_packs/network-weathermap/`).

## Capabilities

- **Dark Vector Geographic Basemap:** Renders embedded simplified Natural Earth 50m country polygons in Web Mercator projection with auto-fit bounds, wheel zoom, and drag pan (no external map tokens or tile servers required).
- **Bidirectional Tapered Half-Arrows:** Displays opposing egress/ingress directional arrows meeting at link midpoints, scaled by throughput/capacity and colored by utilization thresholds with dark bordered tabular rate badges.
- **Timeline Area Sparkline Scrubber:** Floating bottom bar with `Pause`/`Play`, aggregate traffic area sparkline, accessible native range scrubber with white playhead, tabular timestamp, and active map caption.
- **Multi-Weathermap SRQL Configuration:** Native `<dialog>` configuration drawer to add, edit, reorder, duplicate, or remove named SRQL-backed weathermaps (Devices, Interfaces, and Traffic Metrics SRQL queries per map), persisted via `dashboard.preferences.write` with JSON export/import.
- **Unattended Tour Mode:** Cycles automatically through configured weathermaps with an operator-configurable dwell timer (5 to 300 seconds), live countdown indicator, and optional pause-on-hover.

## Local Development & Verification

```sh
sfw npm install
npm test
npm run validate
npm run build
```

All sample fixtures use synthetic RFC 5737 IP blocks and `example.net` hostnames.
