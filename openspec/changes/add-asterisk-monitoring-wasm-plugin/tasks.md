## 1. OpenSpec Proposal (M1)
- [x] 1.1 Author `proposal.md`, `design.md`, `tasks.md`, and `specs/asterisk-plugin/spec.md` under `openspec/changes/add-asterisk-monitoring-wasm-plugin/` using only synthetic fixtures and identifiers.
- [x] 1.2 Validate the proposal with `openspec validate add-asterisk-monitoring-wasm-plugin --strict`.

## 2. Asterisk WASM Plugin (M2)
- [x] 2.1 Create `go/cmd/wasm-plugins/asterisk/` module (`go.mod`, `go.sum`, vendored `serviceradar-sdk-go/v2`, `BUILD.bazel`, `README.md`).
- [x] 2.2 Author `plugin.yaml` and `config.schema.json` with unified `secretRef` credential fields, on-prem `allowed_networks`, SIP/HTTP `allowed_ports`, default check `["sip_wss"]`, `insecure_skip_verify`, and `timeout_ms` capped at `8000`.
- [x] 2.3 Implement `main.go`, `sip.go`, and `probes.go` supporting `sip_wss`, `sip_tcp`, RFC 2617/7616 MD5 Digest auth, optional `ari` and `prometheus` probes, deadline propagation, `EmitTelemetry`, and secret scrubbing.
- [x] 2.4 Add separate unit test files (`main_test.go`, `sip_test.go`) covering config parsing, Digest vectors, ARI/Prometheus parsing, threshold aggregation, telemetry emission, and secret redaction.
- [x] 2.5 Verify `go test ./...` and `bazel test --config=remote //go/cmd/wasm-plugins/asterisk:asterisk_test` pass.

## 3. Bazel Inventory & Runtime Tests (M3)
- [x] 3.1 Register `asterisk` and `asterisk_bundle` in `build/wasm_plugins/plugin_inventory.bzl`.
- [x] 3.2 Extend `wasmHost` in `build/wasm_plugins/wasm_runtime_host_test.go` with `websocket_connect`/`websocket_send`/`websocket_recv`/`websocket_close` handlers and update `build/wasm_plugins/BUILD.bazel`.
- [x] 3.3 Add `build/wasm_plugins/asterisk_runtime_test.go` exercising `sip_wss` (including host TLS verification and `insecure_skip_verify`), `sip_tcp`, `ari`, `prometheus`, auth rejection, secret redaction, budget exhaustion, and `emit_telemetry` in `wazero`.
- [x] 3.4 Wire `//go/cmd/wasm-plugins/asterisk:srcs` into `elixir/serviceradar_core/BUILD.bazel` and `//go/cmd/wasm-plugins/asterisk:plugin.yaml` into `go/pkg/agent/BUILD.bazel` and `go/pkg/agent/plugin_manifest_egress_test.go`, and configure `WithRandSource(rand.Reader)` in `go/pkg/agent/plugin_runtime_wazero.go`.
- [x] 3.5 Verify `bazel build --config=remote //build/wasm_plugins:asterisk_bundle` and `bazel test --config=remote //build/wasm_plugins:plugin_runtime_test //elixir/serviceradar_core:unit_tests_serviceradar_plugins //go/pkg/agent:agent_test`.

## 4. Verification & Delivery (M4)
- [x] 4.1 Compile standalone scratch Wasm binary via `tinygo build` and verify `sip_wss`, negative auth redaction, and telemetry emission against a live target agent and Asterisk PBX using out-of-repo configuration.
- [x] 4.2 Clean up temporary verification artifacts on the verification host and verify agent service health.
- [ ] 4.3 Run `no-mistakes` gate and open PR from the feature branch.
