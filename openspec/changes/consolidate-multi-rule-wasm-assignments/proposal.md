# Change: Consolidate Multi-Rule Credential Assignments into One Wasm Plugin Instance

## Why

Enterprise deployments and multi-site camera fleets commonly define multiple `network_credential_rules` covering the same edge agent and plugin -- for example, separate Axis credentials per building, site, security zone, firmware cohort, or individual lab camera. Today `PluginAssignmentMaterializer` creates a separate policy (`network-credential-rule:<rule_id>:<purpose>`) and at least one separate `PluginAssignment` row for every credential rule because `credential_broker`, `username`, `password_secret_ref`, and rule-scoped overrides live only at the top-level assignment template.

Even after paginated target delivery (`get_target_page`) collapsed 5,000 cameras sharing one credential rule into a single assignment, an agent covering `N` distinct Axis credential rules still runs `N` `axis-camera` instances and `N` `axis-camera-stream` instances (`2N` `/services` cards, `2N` Wasm config envelopes, and `N` separate camera-source resolution scans). Consolidating multiple credential rules for the same `(agent, plugin_id, purpose)` into a single Wasm assignment removes that per-rule fragmentation while keeping credential isolation, broker grant auditing, and mixed-fleet compatibility intact.

## What Changes

- **Opt-in multi-rule consolidation in plugin manifests**: Allow `provisioning.consumers[]` entries in `plugin.yaml` to declare `consolidate_rules: true` (default `false`), so plugins explicitly opt into receiving a multi-rule `rule_bindings` map while non-opted-in plugins preserve one-assignment-per-rule behavior unchanged.
- **Consolidated policy materialization (`PluginAssignmentMaterializer`)**: For opted-in `per_target` consumers whose selected compatible package declares `consolidate_rules: true`, materialize all matching rules for `(agent_id, plugin_id, purpose)` under one deterministic policy (`network-credential-plugin:<plugin_id>:<purpose>`):
  - Store per-rule rendered params (including `credential_broker` grant, `username`, `password_secret_ref`, and rule-specific metadata/TLS overrides) under `template.rule_bindings[rule_id]` only for rules matching at least one target on that agent.
  - Tag each resolved target item in `inputs[].items` with `"credential_rule_id": "<rule_id>"`.
  - Resolve overlapping targets across rules deterministically by rule priority (lowest numeric priority wins; equal-priority overlaps on the same target fail closed without silently dropping or mis-assigning credentials).
  - Preserve per-agent sharding for gateway/partition-scoped rules and respect a bounded `max_rules_per_assignment` ceiling before splitting into additional shards.
  - Cleanly retract superseded legacy per-rule assignments (`network-credential-rule:<rule_id>:<purpose>`) once the consolidated assignment is materialized, while leaving legacy per-rule assignments untouched on incompatible older agents whose selected package does not declare `consolidate_rules: true`.
- **Delivery-time multi-grant refresh, secret resolution, and config-hash stability (`CredentialBrokerDelivery` & `AgentConfigGenerator`)**: Mirror the existing `controllers` multi-grant delivery path for `template.rule_bindings`:
  - Refresh each rule binding's embedded `credential_broker` grant on expiry before config delivery.
  - Resolve each rule binding's `*_secret_ref` fields through `SecretBroker` with that rule's own grant and deferred resolution audit row, never leaking raw secrets into persisted assignment rows or logs.
  - Strip rotating `credential_broker` payloads inside `template.rule_bindings` during config-version hashing so grant rotation does not cause spurious config churn.
- **Per-target `rule_bindings` resolution in `axis-camera` and `axis-camera-stream` (`go/cmd/wasm-plugins/axis/`)**:
  - Enable `consolidate_rules: true` on both `axis-camera` (`0.3.0`) and `axis-camera-stream` (`0.2.0`) consumers.
  - Overlay `template.rule_bindings[target.credential_rule_id]` onto each target's effective `Config` (credentials, scheme, ports, TLS verify, event/MQTT settings), falling back to top-level `template` fields when `rule_bindings` or `credential_rule_id` is absent.
  - Key batched VAPIX Digest auth clients and camera source resolution (`selectAxisTarget` / `axis-camera-stream`) by each target's effective `Config` so cameras with different passwords execute concurrently inside one `axis-camera` batch poll and resolve RTSP streams inside one `axis-camera-stream` assignment.

## Impact

- Affected specs:
  - `wasm-plugin-system` (ADDED requirements)
  - `axis-camera-plugin` (ADDED requirement)
- Affected code:
  - `elixir/serviceradar_core/lib/serviceradar/plugins/manifest.ex`
  - `elixir/serviceradar_core/lib/serviceradar/credentials/credential_integration.ex`
  - `elixir/serviceradar_core/lib/serviceradar/credentials/plugin_assignment_materializer.ex`
  - `elixir/serviceradar_core/lib/serviceradar/plugins/credential_broker_delivery.ex`
  - `elixir/serviceradar_core/lib/serviceradar/edge/agent_config_generator.ex`
  - `go/cmd/wasm-plugins/axis/` (`plugin.yaml`, `plugin.stream.yaml`, target config decoding, batched Digest HTTP auth, RTSP source resolution, tests)
  - `elixir/serviceradar_core/test/serviceradar/credentials/` and `elixir/serviceradar_core/test/serviceradar/edge/`
