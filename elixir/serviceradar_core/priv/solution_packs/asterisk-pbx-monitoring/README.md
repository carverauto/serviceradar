# Asterisk PBX Monitoring

ServiceRadar Solution Pack (`io.serviceradar.asterisk-pbx-monitoring`) for
monitoring Asterisk PBX SIP signaling health, RTT latency, and ARI endpoint
availability emitted by the `asterisk` Wasm plugin (`0.1.0+`).

## Requirements

- The `asterisk` Wasm plugin, version `0.1.0` or later, assigned to an agent
  that can reach your Asterisk PBX (`sip_wss`, `sip_tcp`, `ari`, or
  `prometheus`).
- Administrator approval of the bundled SDK dashboard package
  (`io.serviceradar.asterisk-pbx-dashboard@0.1.0`) at
  `/settings/dashboards/packages` during Guided Install Step 2 before active
  installation completes.

This pack declares no credential slots of its own. Target authentication stays
on the `asterisk` plugin assignment.

## Telemetry Contract

Metrics read from `timeseries_metrics` (`service_name: "asterisk"`,
`service_type: "pbx"`, `source: "plugin:asterisk"`):

- `asterisk.probe.up` (gauge, unit `1`, tag `check`: `sip_wss`, `sip_tcp`,
  `ari`, `prometheus`)
- `asterisk.sip.rtt_ms` (gauge, unit `ms`, tags `check`, `transport`,
  `status_code`)
- `asterisk.ari.endpoints_total` (gauge, unit `1`, tag `check`)
- `asterisk.ari.endpoints_online` (gauge, unit `1`, tag `check`)

## Checks (2)

- `asterisk-sip-signaling-health` -- Combines SIP probe reachability
  (`asterisk.probe.up` with `tags.check:(sip_wss,sip_tcp)`) and worst SIP RTT
  (`asterisk.sip.rtt_ms`) over the last 15 minutes against `sip_rtt_warn_ms`
  (default `150`) and `sip_rtt_crit_ms` (default `500`).
- `asterisk-ari-endpoint-availability` -- Compares the lowest per-PBX
  `asterisk.ari.endpoints_online` reading reported in the last 15 minutes
  against `min_endpoints_online` (default `1`).

Both checks leave `alert_policy.open_on_statuses` empty so the pack's alert
rules own every incident.

## Alert Rules (3)

- `asterisk_sip_down` (enabled, critical) -- Probe reported down or SIP RTT
  crossed the critical threshold.
- `asterisk_sip_degraded` (installed paused, warning) -- SIP RTT crossed the
  warning threshold.
- `asterisk_ari_endpoints_degraded` (installed paused, warning) -- Online ARI
  endpoints fell below `min_endpoints_online` (`degraded`) or hit zero
  (`down`, including under the default `min_endpoints_online = 1`); recovers on
  `healthy`.

## Dashboards

- **SDK Dashboard** (`io.serviceradar.asterisk-pbx-dashboard`, route slug
  `asterisk-pbx`) -- Required bundled `dashboard-browser-module-v1` dashboard
  with KPI cards, host/check/time-range filtering, SIP RTT sparkline with
  warning/critical thresholds, and probe status table.
- **Authored Fallback** (`asterisk-pbx-overview`) -- Portable `version: 1`
  grid dashboard covering check verdicts, probe health, SIP RTT, and ARI
  endpoints.

## Source

The SDK dashboard source package lives at `demo/asterisk-pbx-dashboard/`.
