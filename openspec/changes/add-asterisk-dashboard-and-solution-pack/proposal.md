# Change: Add Asterisk PBX Monitoring SDK Dashboard and Built-in Solution Pack

## Why
ServiceRadar's `asterisk` Wasm plugin (`0.1.0`, telemetry contract: `asterisk.probe.up`, `asterisk.sip.rtt_ms`, `asterisk.ari.endpoints_total`, `asterisk.ari.endpoints_online` under `service_name: "asterisk"`, `service_type: "pbx"`, `source: "plugin:asterisk"`) emits PBX signaling and ARI endpoint health metrics into `timeseries_metrics`, but operators do not yet have a turnkey dashboard or offline Solution Pack that monitors, alerts on, and visualizes those metrics.
Building this pack as the first built-in Solution Pack carrying a bundled `dashboard-browser-module-v1` SDK renderer exercises the PR #8420 Solution Pack dashboard package pipeline end to end (Stage -> Admin Approve -> Managed Route Bind) alongside declarative checks, alert rules, and an authored overview dashboard fallback.

## What Changes
- Add the `@carverauto/serviceradar-dashboard-sdk` React dashboard source package at `demo/asterisk-pbx-dashboard/` (`id: "io.serviceradar.asterisk-pbx-dashboard"`, `version: "0.1.0"`) with synthetic RFC 5737 sample frames/settings, dark/light theme support, interactive host/check/time-range filtering via `useDashboardSrql`, inline SVG SIP RTT sparkline with warning/critical thresholds, and a probe status table.
- Add the built-in Solution Pack at `elixir/serviceradar_core/priv/solution_packs/asterisk-pbx-monitoring/` (`id: "io.serviceradar.asterisk-pbx-monitoring"`, `slug: "asterisk-pbx-monitoring"`, `version: "0.1.0"`):
  - Two `srql_query`-based `DeclarativeCheck` DAGs (`asterisk-sip-signaling-health`, `asterisk-ari-endpoint-availability`)
  - Three `StatefulAlertRule` templates (`asterisk_sip_down` enabled; `asterisk_sip_degraded` and `asterisk_ari_endpoints_degraded` installed paused)
  - One portable `version: 1` authored overview dashboard fallback (`asterisk-pbx-overview`)
  - One required bundled `dashboard-browser-module-v1` dashboard package (`dashboard_packages/asterisk-pbx/manifest.json` and `renderer.js`) targeting managed route slug `asterisk-pbx`
  - ASCII-only `README.md`, sanitized `assets/architecture.svg`, and complete lowercase SHA-256 `manifest.files` digest table
- Leave `ServiceRadar.DeclarativeChecks.PackSeeder` unchanged so startup auto-seeding remains scoped to `storage-and-nvr-health` and operators explicitly approve the bundled browser-module dashboard via Guided Install.
- Extend `elixir/serviceradar_core/test/serviceradar/catalog/builtin_packs_test.exs` and `elixir/serviceradar_core/test/serviceradar/catalog/pack_format_and_archive_test.exs` to verify the new built-in pack, its bundled dashboard manifest/digest parity, rule transition ownership, and check evaluation behavior.

## Impact
- Affected specs: `solution-packs-catalog`
- Affected code:
  - `demo/asterisk-pbx-dashboard/`
  - `elixir/serviceradar_core/priv/solution_packs/asterisk-pbx-monitoring/`
  - `elixir/serviceradar_core/test/serviceradar/catalog/builtin_packs_test.exs`
  - `elixir/serviceradar_core/test/serviceradar/catalog/pack_format_and_archive_test.exs`
