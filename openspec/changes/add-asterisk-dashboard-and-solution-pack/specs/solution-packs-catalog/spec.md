## ADDED Requirements

### Requirement: Built-In Asterisk PBX Monitoring Solution Pack and SDK Dashboard
The system SHALL ship the built-in `io.serviceradar.asterisk-pbx-monitoring` Solution Pack offline under `elixir/serviceradar_core/priv/solution_packs/asterisk-pbx-monitoring/` with two declarative checks, three stateful alert rules, a portable authored overview dashboard, and a required SDK dashboard package. The SDK source MUST live at `demo/asterisk-pbx-dashboard/` and use `@carverauto/serviceradar-dashboard-sdk` with synthetic RFC 5737 sample data.

#### Scenario: Built-in Asterisk PBX pack is discovered offline and passes validation
- **GIVEN** a ServiceRadar deployment with no internet egress
- **WHEN** `ServiceRadar.Catalog.BuiltinPacks.get_pack/1` loads `"asterisk-pbx-monitoring"` or `"io.serviceradar.asterisk-pbx-monitoring"`
- **THEN** validation succeeds through `PackManifest.validate_pack_tree/2`, `SecretFreeValidator`, `SvgSanitizer`, and `SchemaValidator`
- **AND** the manifest declares `pack_format_version: 1`, `slug: "asterisk-pbx-monitoring"`, `version: "0.1.0"`, and a dependency on `asterisk` (`>= 0.1.0`)
- **AND** the pack includes the authored `asterisk-pbx-overview` dashboard and the `dashboard-browser-module-v1` bundle at `dashboard_packages/asterisk-pbx/` (version `0.1.0`)
- **AND** the 7-bit ASCII bundle passes `ServiceRadar.Dashboards.Manifest.from_json/1` and `SecretFreeValidator`, with exact lowercase SHA-256 digests in `renderer.sha256` and `manifest.files`
- **AND** `PackArchive.build/1` round-trips deterministically with identical SHA-256 digests

#### Scenario: Asterisk PBX SIP signaling and ARI checks evaluate expected verdicts
- **GIVEN** the shipped `asterisk-sip-signaling-health` and `asterisk-ari-endpoint-availability` check definitions
- **WHEN** `DAGEngine.evaluate_target/3` runs against synthetic `timeseries_metrics` rows for `asterisk.probe.up`, `asterisk.sip.rtt_ms`, and `asterisk.ari.endpoints_online`
- **THEN** only `sip_wss` and `sip_tcp` probes contribute to SIP reachability, and a failed SIP probe (`value: 0`) reports `down` (`sip_probe_down`) even without an RTT sample
- **AND** missing SIP telemetry reports `unknown`, and the highest SIP RTT in the last 15 minutes can trigger `degraded` or `down` at the configured thresholds
- **AND** the ARI check evaluates the lowest online endpoint count across all PBXs in the last 15 minutes against `min_endpoints_online` and the critical threshold of `1`

#### Scenario: Bundled Asterisk SDK dashboard requires explicit admin approval before active install
- **GIVEN** `io.serviceradar.asterisk-pbx-monitoring` declares `resources.dashboard_packages` with `required: true` and `route_slug: "asterisk-pbx"`
- **WHEN** `ServiceRadar.Catalog.Reconciler.preview/3` runs without an enabled `io.serviceradar.asterisk-pbx-dashboard` package
- **THEN** dry-run preview succeeds for checks, rules, and the authored fallback dashboard
- **AND** the `StatefulAlertRule` templates default to enabled for `asterisk_sip_down` and paused for `asterisk_sip_degraded` and `asterisk_ari_endpoints_degraded`
- **AND** active installation remains blocked until the bundled dashboard package is staged and explicitly enabled by an administrator with `dashboards.packages.enable`
