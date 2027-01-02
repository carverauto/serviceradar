# asterisk-plugin Specification

## ADDED Requirements

### Requirement: Asterisk TinyGo/WASM plugin package
The system SHALL provide a first-party Asterisk monitoring plugin implemented in TinyGo under `go/cmd/wasm-plugins/asterisk/` targeting `wasi-preview1` and emitting `serviceradar.plugin_result.v1` payloads.

#### Scenario: Asterisk plugin builds and runs entrypoint
- **GIVEN** the ServiceRadar repository checkout
- **WHEN** the plugin is compiled to WASI and invoked at entrypoint `run_check`
- **THEN** it SHALL initialize JSON reflection metadata safely without relying on `_start`
- **AND** submit a valid `serviceradar.plugin_result.v1` payload via `submit_result`

### Requirement: Manifest permissions and unified credential schema
The `asterisk` manifest (`plugin.yaml`) and JSON schema (`config.schema.json`) SHALL pass ServiceRadar manifest and schema validation, declare explicit network/port egress permissions for on-premises and carrier-grade NAT targets, and bind credentials exclusively through the unified CNPG credential reference contract.

#### Scenario: Manifest passes on-premises egress and core schema validation
- **GIVEN** `go/cmd/wasm-plugins/asterisk/plugin.yaml` and `config.schema.json`
- **WHEN** `ServiceRadar.Plugins.Manifest.from_yaml/1`, `ServiceRadar.Plugins.ConfigSchema.validate_schema/1`, and `TestOnPremApplianceManifestsDeclareAllowedNetworks` run
- **THEN** validation SHALL succeed with `allowed_networks` covering private/CGNAT ranges (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `100.64.0.0/10`) excluding link-local `169.254.0.0/16`
- **AND** `allowed_ports` SHALL include `5060`, `8088`, and `8089`

#### Scenario: Config schema uses secretRef, hidden materialized fields, and host TLS options
- **GIVEN** `config.schema.json` for `asterisk`
- **WHEN** an operator configures SIP or ARI monitoring
- **THEN** `checks` SHALL support `["sip_wss", "sip_tcp", "ari", "prometheus"]` with default `["sip_wss"]`
- **AND** `insecure_skip_verify` SHALL control host-mediated TLS verification for `sip_wss`, `ari`, and `prometheus`
- **AND** `password_secret_ref` and `ari_password_secret_ref` SHALL declare `"secretRef": true` and `"credentialKind": "username_password"`
- **AND** runtime-materialized `password` and `ari_password` fields SHALL declare `"x-serviceradar-ui-hidden": true`
- **AND** the plugin SHALL accept both direct JSON config and `serviceradar.plugin_inputs.v1` (`template`) envelopes

### Requirement: SIP OPTIONS signaling probing and Digest authentication
The plugin SHALL probe Asterisk SIP signaling via RFC 3261 `OPTIONS` requests over host-mediated `sip_wss` and plaintext `sip_tcp`, and it SHALL resolve RFC 2617/7616 MD5 Digest authentication challenges (`401`/`407`) when credentials are provided.

#### Scenario: Authenticated SIP OPTIONS over WSS succeeds
- **GIVEN** a target `wss://pbx01.example.com:8089/ws` on an allowed network serving PJSIP over Secure WebSocket requiring MD5 Digest authentication (`qop=auth`, `realm="asterisk"`)
- **WHEN** the `sip_wss` check runs with valid `username` and `password`
- **THEN** the plugin SHALL dial `wss://` via `sdk.WebSocketDialRequestContext` with `Sec-WebSocket-Protocol: sip` and host-mediated TLS verification
- **AND** respond to the `401` `WWW-Authenticate` Digest challenge with a valid `Authorization` header and incremented `CSeq`
- **AND** report `OK` with `sip_status: 200` and captured `Server`/`Allow`/`Supported` metadata

#### Scenario: Host-mediated TLS failure rejects untrusted WSS endpoint
- **GIVEN** `insecure_skip_verify: false` and a `sip_wss` target presenting an untrusted certificate
- **WHEN** the `sip_wss` check runs
- **THEN** the host WebSocket dial SHALL fail TLS verification
- **AND** the check SHALL report `CRITICAL`

#### Scenario: SIP OPTIONS over TCP succeeds
- **GIVEN** a target `pbx01.example.com:5060` on an allowed network serving SIP over TCP
- **WHEN** the `sip_tcp` check runs
- **THEN** the plugin SHALL connect via `sdk.TCPDialContext` and complete the `SIP OPTIONS` exchange

#### Scenario: Unauthenticated 401 challenge respects allow_unauthorized_sip
- **GIVEN** a SIP endpoint returning `401 Unauthorized` when no credentials are configured
- **WHEN** `allow_unauthorized_sip` is `false`
- **THEN** the check SHALL report `WARNING`
- **AND** when `allow_unauthorized_sip` is `true`, the check SHALL report `OK`

#### Scenario: Rejected Digest credentials fail critically
- **GIVEN** configured credentials that still receive `401`, `403`, or `407` after Digest retry
- **WHEN** the SIP probe completes
- **THEN** the check SHALL report `CRITICAL`

### Requirement: Optional ARI and Prometheus endpoint probing
The plugin SHALL support optional `ari` and `prometheus` checks over `sdk.HTTP.DoContext`, extracting Asterisk metadata when `200 OK` and degrading cleanly when those endpoints are ACL-restricted or unconfigured.

#### Scenario: ARI probe extracts version and endpoint counts
- **GIVEN** `checks` includes `ari` and `/ari/asterisk/info` plus `/ari/endpoints` return `200 OK`
- **WHEN** the `ari` check runs with Basic Auth credentials
- **THEN** the plugin SHALL report Asterisk version and total/online endpoint counts

#### Scenario: Restricted ARI or unconfigured Prometheus degrades gracefully
- **GIVEN** `checks` includes `sip_wss` alongside `ari` or `prometheus`
- **WHEN** `/ari` returns `403 Forbidden` or `/metrics` returns `503 Service Unavailable`
- **THEN** the optional check SHALL start at `WARNING` before latency thresholds apply when `sip_wss` is healthy
- **AND** if `ari` or `prometheus` is the sole configured check, `403` or `503` SHALL report `CRITICAL`

### Requirement: Bounded check budget and status aggregation
The plugin SHALL enforce a total check budget `timeout_ms` clamped to `[500, 8000]` milliseconds across all configured checks and aggregate the worst check and threshold status (`CRITICAL > WARNING > UNKNOWN > OK`).

#### Scenario: Deadline propagation avoids host default timeout fallback
- **GIVEN** `timeout_ms` set to `1500` and a target that stalls mid-check
- **WHEN** `run_check` executes across configured checks
- **THEN** each host I/O call SHALL receive the remaining positive millisecond budget (`>= 1`)
- **AND** execution SHALL return a bounded diagnostic result instead of hitting the `10s` agent deadline

#### Scenario: Latency thresholds escalate check status
- **GIVEN** `warn_ms` and `crit_ms` thresholds configured
- **WHEN** a probe's round-trip latency reaches or exceeds `warn_ms` or `crit_ms`
- **THEN** the aggregated result status SHALL escalate to `WARNING` or `CRITICAL` accordingly

### Requirement: JetStream telemetry emission and secret redaction
The plugin SHALL emit `serviceradar.metric.v1` gauge telemetry via `sdk.EmitTelemetry` when `emit_telemetry` is enabled and MUST redact secrets from every output surface.

#### Scenario: Telemetry batch emitted for SIP probes
- **GIVEN** `emit_telemetry: true` and a successful `sip_wss` probe
- **WHEN** `run_check` completes
- **THEN** it SHALL call `emit_telemetry` with `asterisk.probe.up` and `asterisk.sip.rtt_ms` gauges

#### Scenario: Secrets never appear in results, logs, or telemetry
- **GIVEN** configured `password` or `ari_password` values, including when authentication fails or an error occurs
- **WHEN** the plugin submits `sdk.Result`, emits telemetry, or calls `sdk.Log`
- **THEN** raw secret values and `Authorization`/`Proxy-Authorization` credential tokens SHALL NOT appear in `Summary`, `Details`, `Labels`, `Events`, logs, or metric attributes

### Requirement: Bazel bundle packaging and WASI runtime verification
The repository SHALL register `asterisk` and `asterisk_bundle` in Bazel's WASM plugin inventory and verify the compiled WASI module inside `wazero` using `build/wasm_plugins:plugin_runtime_test`.

#### Scenario: Bazel builds asterisk bundle and passes WASI runtime tests
- **GIVEN** the registered `asterisk` target in `build/wasm_plugins/plugin_inventory.bzl` and `websocket_*` handlers on the runtime test host
- **WHEN** the [bundle build and runtime test commands](../../../../../go/cmd/wasm-plugins/asterisk/README.md#build-and-tests) run
- **THEN** Bazel SHALL produce the `asterisk` Wasm bundle
- **AND** `asterisk_runtime_test.go` SHALL verify `sip_wss` (including host TLS verification and `insecure_skip_verify`), `sip_tcp`, `ari`, `prometheus`, auth failure redaction, budget exhaustion, and `emit_telemetry` inside `wazero`
