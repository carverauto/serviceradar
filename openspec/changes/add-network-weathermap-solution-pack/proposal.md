# Change: Add Network Weathermap SDK Dashboard and Built-in Solution Pack

## Why
Operators monitoring regional and backbone networks need a live, NOC-ready geographic weathermap visualization that turns SRQL queries over devices, interfaces, and traffic telemetry into a dark vector map with bidirectional throughput arrows, historical timeline scrubbing, and unattended multi-map cycling ("Tour" mode). With Solution Pack SDK dashboard package support landed in `pack_format_version: 1` (PR #8420), we can ship this interactive NetMap-style weathermap directly as an offline built-in Solution Pack so operators can install, configure SRQL-driven maps, and cycle through them on wall displays without external map tokens or custom deployments.

## What Changes
- Add the `@carverauto/serviceradar-dashboard-sdk` React dashboard source package at `demo/network-weathermap-dashboard/` (`id: "io.serviceradar.network-weathermap-dashboard"`, `version: "0.1.0"`):
  - Dark vector geographic map rendering embedded simplified world country outlines in Mercator projection (auto-fit bounds per active map, wheel zoom, drag pan, zero external tile/API dependency).
  - Split bidirectional tapered half-arrow links meeting tip-to-tip at each link midpoint, scaled by bandwidth/capacity, colored by utilization thresholds (healthy emerald, elevated amber, critical crimson, down dashed slate), with dark bordered tabular-numeral throughput badges (`3.5G`, `293M`, `39G`, `490M`, etc.) and dark-core green-ringed site markers with collision-avoiding labels.
  - Floating bottom playback and timeline bar with `Pause`/`Play`, interactive green area sparkline + accessible native range scrubber with white playhead, tabular timestamp (`HH:MM` / `LIVE`), active map caption, and live Tour countdown status.
  - Multi-weathermap SRQL configuration drawer (`<dialog>`): operators can create, edit, reorder, duplicate, or remove named weathermap views (each with custom Devices, Interfaces, and Traffic Metrics SRQL queries, region/camera preset, and warn/crit utilization thresholds), dynamically applying the active map's SRQL queries via `useDashboardSrql().update(...)` and persisting operator configurations via `dashboard.preferences.write` (with JSON export/import).
  - Built-in **Tour** mode cycling automatically through configured weathermaps with an operator-configurable dwell delay (seconds, 5-300s), quick toggle/prev/next HUD controls, optional pause-on-hover/interaction, and synthetic European backbone preview fixtures using RFC 5737 documentation space.
- Add the built-in Solution Pack at `elixir/serviceradar_core/priv/solution_packs/network-weathermap/` (`id: "io.serviceradar.network-weathermap"`, `slug: "network-weathermap"`, `version: "0.1.0"`):
  - Typed install-time `config` parameters (`dashboard_title`, `devices_srql`, `interfaces_srql`, `metrics_srql`, `tour_enabled`, `tour_interval_seconds`, `utilization_warn_pct`, `utilization_crit_pct`).
  - Required bundled `dashboard-browser-module-v1` SDK dashboard package (`dashboard_packages/network-weathermap/{manifest.json,renderer.js}`) bound to managed route slug `network-weathermap` (`placement: "map"`).
  - Portable authored overview fallback dashboard (`dashboards/network-weathermap-overview.json`), declarative check (`checks/weathermap-link-health.json`), and stateful alert rules (`rules/weathermap-link-utilization-high.json`, `rules/weathermap-link-down.json`).
  - ASCII-only `README.md`, sanitized `assets/architecture.svg`, and complete lowercase SHA-256 `manifest.files` digest table.
- Extend `elixir/serviceradar_core/test/serviceradar/catalog/builtin_packs_test.exs` and `elixir/serviceradar_core/test/serviceradar/catalog/pack_format_and_archive_test.exs` to verify the built-in pack, bundled dashboard manifest/digest parity, deterministic archive round-tripping, and check evaluation.

## Impact
- Affected specs: `solution-packs-catalog`
- Affected code:
  - `demo/network-weathermap-dashboard/`
  - `elixir/serviceradar_core/priv/solution_packs/network-weathermap/`
  - `elixir/serviceradar_core/test/serviceradar/catalog/builtin_packs_test.exs`
  - `elixir/serviceradar_core/test/serviceradar/catalog/pack_format_and_archive_test.exs`
  - `docs/docs/solution-packs.md`
