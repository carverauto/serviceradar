## Context
Asterisk PBX deployments commonly expose PJSIP signaling over Secure WebSocket (`8089/TCP` at `/ws` with `Sec-WebSocket-Protocol: sip`) and TLS/TCP SIP (`5060`/`5061`), while binding plaintext HTTP (`8088/TCP`), ARI (`/ari`), AMI (`5038/TCP`), or Prometheus (`/metrics`) to loopback or restricting them behind ACLs. All PJSIP endpoints typically enforce SIP Digest authentication (`MD5`, `qop=auth`), returning `SIP/2.0 401 Unauthorized` to unauthenticated `OPTIONS` probes and `SIP/2.0 200 OK` with `Server`, `Allow`, and `Supported` headers once authenticated.

ServiceRadar's agent WASI host exposes `websocket_*` and `http_request` with host-mediated TLS verification (`insecure_skip_verify`), alongside raw `tcp_*`, `get_config`, `log`, `submit_result`, and `emit_telemetry`. TinyGo `0.41.1` (`-scheduler=none`) stubs `crypto/tls.Client` with a panic and rejects `crypto/x509` and `crypto/cipher.NewGCM`, so in-guest TLS over raw `tcp_connect` is not viable without a host TLS socket ABI.

## Goals / Non-Goals
- Goals:
  - Monitor Asterisk encrypted SIP signaling (`sip_wss`), plaintext SIP (`sip_tcp`), Digest authentication, and optional HTTP management endpoints (`ari`, `prometheus`) from any enrolled edge agent without adding new host ABI functions.
  - Keep production plugin code clean and focused (target roughly 574 lines across `main.go`, `sip.go`, and `probes.go`) with unit tests separated into `*_test.go` files and `wazero` runtime tests in `build/wasm_plugins/asterisk_runtime_test.go`.
  - Guarantee bounded execution (`<= 8000` ms total check budget) so checks finish cleanly ahead of the `10s` agent assignment timeout.
  - Use ServiceRadar's unified CNPG credential model and JetStream telemetry pipeline (`EmitTelemetry` -> `rust/telemetry-writer`).
- Non-Goals:
  - Implementing raw `sip_tls` (`5061/TCP`) before a host-mediated TLS socket ABI exists in the agent runtime.
  - Implementing a Rust WASM toolchain in Bazel; first-party WASM plugin builds and CI bundles use Go/TinyGo.
  - Probing RTP media streams, placing synthetic calls, or connecting to AMI (`5038/TCP`).
  - Adding new host ABI functions to `go/pkg/agent/plugin_runtime*.go`.

## Decisions

### D1. Go (`serviceradar-sdk-go/v2`) via TinyGo and Host-Mediated Transports
Implement the plugin in Go under `go/cmd/wasm-plugins/asterisk/` using `serviceradar-sdk-go/v2` and TinyGo (`wasi-preview1`), matching existing first-party plugins (`rtsp-camera`, `http-synthetic-journey`, `dusk-checker`).
- Bazel (`build/wasm_plugins/defs.bzl`, `plugin_inventory.bzl`), CI (`.github/workflows/wasm-plugins.yml`), and `elixir/serviceradar_core` manifest/bundle pipelines already build, sign, and test TinyGo/WASI plugins, whereas the repository's Rust Bazel rules have no `wasm32-wasip1` toolchain.
- TinyGo `0.41.1` (`-scheduler=none`) stubs `crypto/tls.Client` with a panic and rejects `crypto/x509` and `crypto/cipher.NewGCM`. Rather than hand-rolling TLS inside the guest or adding new host ABI functions out of scope, the plugin uses host-mediated TLS via `sdk.WebSocketDialRequestContext` (`sip_wss`) as its default encrypted SIP transport (`["sip_wss"]`).
- Raw `sip_tls` is explicitly deferred until a host-mediated TLS socket ABI is added to `go/pkg/agent/plugin_runtime*.go`.
- Alternative rejected: Rust WASM plugin, which would require adding a `wasm32-wasip1` Bazel toolchain and crate mirror rules outside this change's scope.

### D2. Multi-Transport SIP `OPTIONS` (`sip_wss`, `sip_tcp`) and Digest Challenge-Response
Support ordered `checks` (`["sip_wss", "sip_tcp", "ari", "prometheus"]`; default `["sip_wss"]`):
- `sip_wss` (default): dials `wss://<host>:<wss_port><wss_path>` (defaults `8089`, `/ws`) via `sdk.WebSocketDialRequestContext` with `Headers: {"Sec-WebSocket-Protocol": "sip"}` and `InsecureSkipVerify: cfg.InsecureSkipVerify` (enforced by the agent host). Sends RFC 3261 `OPTIONS sip:<host>:<wss_port> SIP/2.0` (`Via: SIP/2.0/WSS ...`) and reads responses over the open WebSocket connection.
- `sip_tcp`: opens a host TCP connection via `sdk.TCPDialContext` to `host:sip_port` (default `5060`), sends RFC 3261 `OPTIONS sip:<host>:<sip_port> SIP/2.0` (`Via: SIP/2.0/TCP ...`), and reads complete SIP responses, including any body declared by `Content-Length`, until a final response arrives.
- Digest auth: when a probe receives `401` or `407` with `WWW-Authenticate` or `Proxy-Authenticate` (`Digest`), if `username` and `password` are configured, the plugin parses `realm`, `nonce`, `opaque`, `algorithm`, and `qop`, computes RFC 2617/7616 MD5 Digest (`HA1 = md5(user:realm:pass)`, `HA2 = md5("OPTIONS:" + uri)`, `response = md5(HA1:nonce:nc:cnonce:auth:HA2)` for `qop=auth` or `md5(HA1:nonce:HA2)` when `qop` is absent), increments `CSeq`, and resends `OPTIONS` with `Authorization` / `Proxy-Authorization`.
  - If credentials are missing on `401`/`407`: `OK` when `allow_unauthorized_sip: true`, otherwise `WARNING`.
  - If authenticated retry returns `401`, `403`, or `407`: `CRITICAL`.
  - If `200`: `OK` with `Server`/`User-Agent`, `Allow`, and `Supported` metadata in the result details.

### D3. Optional ARI and Prometheus HTTP Probes
- `ari`: invokes `GET <ari_base_url>/ari/asterisk/info` and `GET <ari_base_url>/ari/endpoints` (defaulting `ari_base_url` to `https://<host>:<wss_port>`) using `sdk.HTTP.DoContext` (`ResponseModeEnvelope`, honoring `InsecureSkipVerify`) and explicit HTTP Basic auth (`ari_username`/`ari_password`; ARI does not inherit SIP `username`/`password`). Extracts Asterisk version and endpoint counts (`total`, `online`).
- `prometheus`: invokes `GET <prometheus_url>` via `sdk.HTTP.DoContext` (honoring `InsecureSkipVerify`) and parses core gauges such as `asterisk_channels_count` and `asterisk_endpoints_count` when `200 OK`.
- HTTP 401 is always critical. See [Supported Checks](../../../go/cmd/wasm-plugins/asterisk/README.md#supported-checks) for how SIP health affects HTTP 403 and 503 results.

### D4. Unified Credential Schema, Manifest Permissions, and Redaction
- The [manifest](../../../go/cmd/wasm-plugins/asterisk/plugin.yaml) bounds egress. The [configuration schema](../../../go/cmd/wasm-plugins/asterisk/config.schema.json) restricts port choices and URL overrides to match those permissions.
- SIP and ARI use the [shared assignment validation rules](../../../docs/docs/wasm-plugins.md) for credential references and hidden runtime fields.
- `normalizeConfig` rejects HTTP URLs containing userinfo. `scrubSecrets` removes configured passwords and generated Basic and Digest credentials from result text and telemetry error logs.

### D5. Bounded Budget Propagation and TinyGo Runtime Safety
- `run_check` unwraps either direct `Config` JSON or `serviceradar.plugin_inputs.v1` envelopes (`template` field).
- `timeout_ms` is clamped to `[500, 8000]` (default `8000`). Before each dial, send, receive, or HTTP request, `stepTimeout` subtracts the current time from the shared deadline, rejects an expired budget, and rounds positive sub-millisecond budgets up to 1 ms so `0ms` never triggers the agent host's `10s`/`15s` fallback timeout.
- `run_check` decodes a small JSON object into a separate `Config` before loading the assignment. This initializes TinyGo JSON metadata even when the host suppresses `_start`.
- Agent `wazero` instantiation configures `WithRandSource(rand.Reader)` in `go/pkg/agent/plugin_runtime_wazero.go` so WASI `random_get` supplies real host entropy for SIP `Call-ID`, `Via` branch, `From` tag, and Digest `cnonce` across scheduled runs.

### D6. Telemetry Pipeline and Result Structure
- When `emit_telemetry` is `true` (default), `sdk.EmitTelemetry` publishes `serviceradar.metric.v1` gauges (`asterisk.probe.up`, `asterisk.sip.rtt_ms`, and when ARI succeeds `asterisk.ari.endpoints_total` and `asterisk.ari.endpoints_online`), routing through NATS JetStream to `rust/telemetry-writer`.
- Overall status is the worst status across executed checks (`CRITICAL > WARNING > UNKNOWN > OK`), incorporating `warn_ms`/`crit_ms` latency thresholds.

### D7. Bazel Bundle and WASI Runtime Test Host
- Register `asterisk` (`WASM_BUILD_TARGETS`) and `asterisk_bundle` (`WASM_PLUGIN_BUNDLES`) in `build/wasm_plugins/plugin_inventory.bzl`.
- Extend `wasmHost` in `build/wasm_plugins/wasm_runtime_host_test.go` with `websocket_connect`, `websocket_send`, `websocket_recv`, and `websocket_close` handlers using `gorilla/websocket` so `//build/wasm_plugins:plugin_runtime_test` exercises `sip_wss` (including TLS verification / `insecure_skip_verify`), `sip_tcp`, `ari`, `prometheus`, budget exhaustion, and telemetry emission end-to-end inside `wazero`.

## Risks / Trade-offs
- Deferring raw `sip_tls` (`5061/TCP`) until a host TLS socket ABI exists -> Asterisk deployments exposing `transport-wss` (`8089/ws`) still get full TLS-encrypted SIP signaling and Digest authentication verification via `sip_wss` without risky guest crypto shims or host ABI changes.
- Agent host `websocket_send` sends binary WebSocket frames -> Asterisk's `transport-wss` accepts binary-framed SIP text payloads; tests verify SIP parsing over `gorilla/websocket` binary frames.
- Budget exhaustion mid-suite -> reporting a timeout for each remaining check without starting new I/O avoids exceeding the `10s` agent deadline when multiple checks fail to connect.

## Migration Plan
No new agent host ABI functions or database migrations are required. Before upgrading, check existing assignments and policy templates for values that the shared validators now reject.
- **Elixir plugin validation (`elixir/serviceradar_core/lib/serviceradar/plugins/config_schema.ex`, `secret_refs.ex`, `validations/assignment_params.ex`)**: rejects direct plaintext values in `x-serviceradar-ui-hidden` runtime fields paired with `secretRef` bindings and validates operator-configurable schema properties inside `serviceradar.plugin_inputs.v1` policy envelopes (`template`).
- **Agent WASI runtime (`go/pkg/agent/plugin_runtime_wazero.go`, `plugin_runtime_execution.go`, `plugin_runtime_network.go`)**: configures `WithRandSource(rand.Reader)` for scheduled WASI plugin execution, bounds DNS resolution and TCP dialing under one remaining-budget context in `hostTCPConnect`, and normalizes IPv4-mapped IPv6 addresses via `addr.Unmap()` in `resolveAllowedAddr`.

Disable or remove Asterisk assignments to stop monitoring while retaining the shared fixes. A full rollback reverts the Asterisk plugin alongside the shared Elixir validation and Go agent runtime updates above. Future raw `sip_tls` support can be added cleanly once a host-mediated TLS socket ABI is introduced.
