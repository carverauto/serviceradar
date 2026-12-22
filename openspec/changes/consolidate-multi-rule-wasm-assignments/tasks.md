## 1. Control-Plane Manifest & Consolidation

- [x] 1.1 Add optional `consolidate_rules` boolean (default `false`) to `provisioning.consumers[]` validation in `ServiceRadar.Plugins.Manifest` (rejecting `consolidate_rules: true` when `target_cardinality == "single"`) and expose `CredentialIntegration.consolidate_rules?/1`.
- [x] 1.2 Extend `ServiceRadar.Plugins.CredentialBrokerDelivery` with `refresh_rule_binding_grants/2` to refresh embedded grants inside `template.rule_bindings` deterministically and return per-rule grants.
- [x] 1.3 Update `ServiceRadar.Edge.AgentConfigGenerator` to detect `template.rule_bindings`, refresh and resolve each rule binding's secrets with its own grant and deferred audit row (isolating per-binding failures), and strip `credential_broker` inside `template.rule_bindings` during config-version hashing.
- [x] 1.4 Update `ServiceRadar.Credentials.PluginAssignmentMaterializer` to consolidate matching rules per `(agent_id, plugin_id, purpose)` under `network-credential-plugin:<plugin_id>:<purpose>` when the agent's compatible approved package declares `consolidate_rules: true`, including priority-based target deduplication, equal-priority conflict skipping, shard-level `rule_bindings` pruning (`max_rules_per_assignment`), and safe retraction of superseded `network-credential-rule:<rule_id>:<purpose>` assignments.
- [x] 1.5 Add unit tests covering manifest validation, `CredentialBrokerDelivery` multi-rule grant refresh, `AgentConfigGenerator` multi-rule secret resolution / audit / hash stability, and `PluginAssignmentMaterializer` multi-rule consolidation, overlap precedence, sharding pruning, mixed-fleet fallback, and legacy assignment retraction.

## 2. Axis Wasm Plugins (`axis-camera` 0.3.0 & `axis-camera-stream` 0.2.0)

- [x] 2.1 Update `go/cmd/wasm-plugins/axis/` target decoding (`decodeTargets` / `selectAxisTarget`) to parse `template.rule_bindings` and overlay `rule_bindings[target.credential_rule_id]` onto each target's effective `Config` with backward-compatible top-level fallback.
- [x] 2.2 Verify batched VAPIX Digest auth (`http_digest.go` / `fleet_poll.go`) and RTSP/still source resolution (`axis_source_resolution.go`) use each target's effective per-rule credentials and overrides independently.
- [x] 2.3 Bump `go/cmd/wasm-plugins/axis/plugin.yaml` to `0.3.0` and `go/cmd/wasm-plugins/axis/plugin.stream.yaml` to `0.2.0` with `consolidate_rules: true` on both consumers, and add unit + Wazero integration tests exercising multiple distinct credentials inside one consolidated assignment.

## 3. Verification

- [ ] 3.1 Run focused Elixir (`serviceradar_core`) and Go (`go/cmd/wasm-plugins/axis`, `go/pkg/agent`) test suites and `no-mistakes` gate.
- [ ] 3.2 Roll to `demo`, approve `axis-camera` `0.3.0` and `axis-camera-stream` `0.2.0`, and verify `/services` consolidates the 3 per-camera Axis credential rules into 1 `AXIS Camera` and 1 `AXIS Camera Stream` assignment on the agent with all cameras polling and recording cleanly.
