## Context
PR #8420 extended `pack_format_version: 1` Solution Packs with `dashboard_package_dependencies` and bundled `resources.dashboard_packages`, enforcing the same administrator trust boundary for `dashboard-browser-module-v1` JavaScript renderers as Wasm agent plugins (cryptographic digest verification sets `status: :staged`, and explicit admin enablement sets `status: :enabled`).

The `asterisk` Wasm plugin (`plugin_id: "asterisk"`, version `"0.1.0"`) publishes four gauge metrics into `timeseries_metrics` (`service_name: "asterisk"`, `service_type: "pbx"`, `source: "plugin:asterisk"`):
- `asterisk.probe.up` (unit `1`, attributes: `check` in `sip_wss | sip_tcp | ari | prometheus`)
- `asterisk.sip.rtt_ms` (unit `ms`, attributes: `check`, `transport`, `status_code`)
- `asterisk.ari.endpoints_total` (unit `1`, attributes: `check`)
- `asterisk.ari.endpoints_online` (unit `1`, attributes: `check`)

Note that `TimeseriesMetricRow.into_json/1` exposes `device_id` as `uid`, `timestamp`, `value`, `unit`, `tags`, `target_device_ip`, and `metadata`.

## Goals / Non-Goals
- Goals:
  - Ship a complete, offline-available built-in Solution Pack (`io.serviceradar.asterisk-pbx-monitoring`) covering Asterisk SIP signaling health, SIP RTT latency thresholds, and ARI endpoint availability.
  - Ship a bundled `dashboard-browser-module-v1` SDK dashboard (`io.serviceradar.asterisk-pbx-dashboard`) as a required dependency so Guided Install exercises the full Stage -> Admin Approve -> Managed Route (`asterisk-pbx`) lifecycle.
  - Keep a portable `version: 1` authored grid dashboard (`asterisk-pbx-overview`) alongside the SDK bundle so operators have an immediate SRQL panel reference.
  - Keep every file inside `priv/solution_packs/asterisk-pbx-monitoring/` 7-bit ASCII and 100% synthetic (RFC 5737 addresses and `*.example.com` hostnames only).
- Non-Goals:
  - Auto-seeding or auto-approving `asterisk-pbx-monitoring` or its browser-module renderer at boot (`PackSeeder` continues to seed only `storage-and-nvr-health`).
  - Modifying the `asterisk` Wasm plugin or adding new database migrations.
  - Bundling `node_modules/` in git.

## Decisions
- Decision 1: Require the bundled SDK dashboard (`required: true` on `resources.dashboard_packages`).
  - Rationale: The SDK dashboard is the primary operator experience for Asterisk PBX monitoring, and making it `required: true` ensures Guided Install gates active installation until an administrator reviews and approves the renderer at `/settings/dashboards/packages`.
  - Consequence: `Reconciler.preview/3` (`dry_run: true`) succeeds with no approved package yet, while active installation fails closed until staged and approved.
- Decision 2: Use `srql_query` + `threshold_assert` + `decision_table` + `alert_output` for the declarative checks.
  - `asterisk-sip-signaling-health` evaluates three bounded `timeseries_metrics` queries over `time:last_15m` (`fresh_probes` and `down_probes` restricted to `tags.check:(sip_wss,sip_tcp)`, plus `sip_rtt`) so a failed SIP probe (`value:0`) reports `down` (`sip_probe_down`) even when no RTT row was emitted, missing SIP telemetry reports `unknown` (`no_fresh_sip_telemetry`), and high RTT degrades/downs at `sip_rtt_warn_ms` / `sip_rtt_crit_ms`.
  - `asterisk-ari-endpoint-availability` evaluates the lowest per-PBX `asterisk.ari.endpoints_online` sample (`sort:value:asc limit:1`) over `time:last_15m` against `min_endpoints_online` (`warn: < min_endpoints_online`, `crit: < 1`).
  - Checks set `alert_policy.open_on_statuses: []` so the pack's `StatefulAlertRule` templates are the sole alert owners (no double-alerting).
- Decision 3: Single-file minified 7-bit ASCII bundle for `dashboard_packages/asterisk-pbx/renderer.js`.
  - Rationale: `builtin_packs_test.exs` asserts that every file inside every built-in Solution Pack is valid 7-bit ASCII (`byte < 128`). Building `renderer.js` with Vite/esbuild configured for ASCII output (`minify: true`, unicode escapes for non-ASCII characters) guarantees both strict ASCII compliance and compact archive size.
- Decision 4: Authored dashboard fallback uses `in:declarative_check_results` and `in:timeseries_metrics` panels.
  - Provides immediate visibility into check verdicts, SIP RTT latency samples, probe status rows, and ARI endpoint counts using standard authored grid panels.

## Risks / Trade-offs
- First built-in pack with `required: true` `resources.dashboard_packages` -> Verified directly by `BuiltinPacksTest` (`PackManifest`, `SecretFreeValidator`, `SvgSanitizer`, `PackArchive`, `Reconciler.preview/3`) and `PackFormatAndArchiveTest`.
- Non-ASCII characters in minified JS output (e.g., em-dashes, arrows) would fail the built-in pack ASCII invariant -> Mitigated by keeping UI strings ASCII-friendly or escaping non-ASCII characters in source and verifying every byte `< 128` after build.

## Migration Plan
No database migration or boot-seeding change required. Operators install `asterisk-pbx-monitoring` on demand from the Catalog Gallery after ensuring the `asterisk` Wasm plugin (`>= 0.1.0`) is deployed and approving the staged `io.serviceradar.asterisk-pbx-dashboard` package.
