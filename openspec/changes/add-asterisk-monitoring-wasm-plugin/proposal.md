# Change: Add Asterisk monitoring WASM plugin

## Why
ServiceRadar lacks a first-party WASM plugin to actively monitor Asterisk PBX deployments across their signaling and HTTP management surfaces. Operators running Asterisk behind load balancers or on private networks commonly expose PJSIP over Secure WebSocket (`8089/ws`) alongside optional TCP SIP (`5060`), while restricting or disabling loopback-only interfaces such as ARI (`8088`), AMI (`5038`), and Prometheus (`/metrics`), leaving encrypted SIP signaling health and Digest authentication posture unmonitored.

## What Changes
- Add a first-party TinyGo/WASM monitoring plugin at `go/cmd/wasm-plugins/asterisk/` built with `serviceradar-sdk-go/v2`.
- Probe Asterisk signaling with RFC 3261 `SIP OPTIONS` across host-mediated TLS (`sip_wss` on `wss://<host>:<wss_port><wss_path>` with `Sec-WebSocket-Protocol: sip`, default check) and plaintext TCP (`sip_tcp`), including RFC 2617/7616 MD5 Digest challenge-response authentication (`401`/`407` -> `Authorization`/`Proxy-Authorization`).
- Support `insecure_skip_verify` for host-mediated TLS verification on `sip_wss`, `ari`, and `prometheus` connections against self-signed or private-CA lab targets.
- Support optional HTTP probing for Asterisk REST Interface (`ari`: `/ari/asterisk/info`, `/ari/endpoints`) and Prometheus (`prometheus`: `/metrics`), degrading cleanly when those interfaces are ACL-restricted (`403`) or unconfigured (`503`).
- Declare unified CNPG credential fields (`password_secret_ref` / `ari_password_secret_ref` with `secretRef: true` and `credentialKind: "username_password"`) in `config.schema.json` and scrub secrets from all plugin results, labels, logs, and telemetry.
- Emit `serviceradar.metric.v1` gauge telemetry (`asterisk.probe.up`, `asterisk.sip.rtt_ms`, `asterisk.ari.endpoints_total`, `asterisk.ari.endpoints_online`) via `sdk.EmitTelemetry` so metrics traverse NATS JetStream to `rust/telemetry-writer`.
- Register `asterisk` and `asterisk_bundle` in `build/wasm_plugins/plugin_inventory.bzl`, extend the `wazero` runtime test host with `websocket_*` handlers, add `build/wasm_plugins/asterisk_runtime_test.go`, and wire manifest/egress test data in `elixir/serviceradar_core/BUILD.bazel` and `go/pkg/agent/`.

## Impact
- Affected specs:
  - `asterisk-plugin` (new)
  - Existing `wasm-plugin-system` and `wasm-plugin-builds` specs already cover the host ABI functions (`get_config`, `log`, `submit_result`, `emit_telemetry`, `http_request`, `tcp_*`, `websocket_*`) and Bazel bundle publishing contracts; no host ABI modifications are required.
- Affected code:
  - `go/cmd/wasm-plugins/asterisk/**` (new plugin source, manifest, config schema, Bazel build, vendored SDK, unit tests, README)
  - `build/wasm_plugins/plugin_inventory.bzl`, `build/wasm_plugins/BUILD.bazel`, `build/wasm_plugins/wasm_runtime_host_test.go`, `build/wasm_plugins/asterisk_runtime_test.go`
  - `elixir/serviceradar_core/BUILD.bazel`, `elixir/serviceradar_core/lib/serviceradar/plugins/{config_schema,secret_refs,validations/assignment_params}.ex`
  - `go/pkg/agent/BUILD.bazel`, `go/pkg/agent/plugin_manifest_egress_test.go`, `go/pkg/agent/plugin_runtime_execution.go`, `go/pkg/agent/plugin_runtime_network.go`, `go/pkg/agent/plugin_runtime_wazero.go`

## Non-Goals
- Adding new agent WASI host ABI functions or a host TLS socket ABI for raw `sip_tls` in this change (host `WithRandSource(rand.Reader)` entropy configuration in `plugin_runtime_wazero.go` is included so WASI `random_get` is non-deterministic across scheduled runs).
- Supporting AMI (`5038/TCP`), media RTP probing, or call placement / active SIP INVITE testing.
- Writing metrics directly to CNPG or StarRocks, or embedding credentials in plugin manifests, Helm values, or Kubernetes secrets.
