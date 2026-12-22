# Design: Multi-Rule Credential Consolidation for Wasm Plugin Assignments

## Context

`PluginAssignmentMaterializer` translates `network_credential_rules` into `PluginAssignment` rows backed by `serviceradar.plugin_inputs.v1` envelopes. Today each `(rule, purpose)` pair produces its own `policy_id` (`network-credential-rule:<rule_id>:<purpose>`), which works when all targets share one rule, but fragments an agent into `N` assignments whenever an operator creates `N` rules targeting different sites, buildings, or individual devices for the same plugin.

Meanwhile, `AgentConfigGenerator` and `CredentialBrokerDelivery` already implement multi-grant delivery for nested `"controllers"` lists (`refresh_controller_grants/2`, `materialize_controller_credentials/2`, `strip_controller_credential_broker_payloads/1`), and `go/pkg/agent` already separates target lists from `get_config` via `get_target_page`.

## Goals / Non-Goals

- **Goals**:
  - Consolidate multiple matching `network_credential_rules` for the same `(agent_id, plugin_id, purpose)` into a single `PluginAssignment` (or minimal paginated shards) when the plugin opts in.
  - Keep per-rule credential isolation, broker grant scoping, and per-secret resolution auditing intact.
  - Avoid duplicating credentials or grants onto every target row so 5,000-target payloads remain compact.
  - Preserve full backward compatibility for non-opted-in plugins, single-target (`target_cardinality: single`) plugins, standalone manual assignments, and older agents pinned to pre-consolidation plugin packages.
- **Non-Goals**:
  - Merging different `plugin_id`s (e.g., `axis-camera` and `axis-camera-stream` remain separate plugins with separate capabilities and entrypoints).
  - Changing the `serviceradar.plugin_inputs.v1` schema identifier or breaking existing plugins that read credentials from top-level `template`.
  - Supporting `consolidate_rules: true` on `target_cardinality: single` consumers (rejected at manifest validation).

## Decisions

### Decision 1: Rule-keyed `template.rule_bindings` + per-target `credential_rule_id`

Rather than embedding `username`, `password`, `credential_broker`, and rule overrides inside every target object in `inputs[].items`, consolidated assignments place per-rule rendered parameter maps under `template.rule_bindings`:

```json
{
  "schema": "serviceradar.plugin_inputs.v1",
  "policy_id": "network-credential-plugin:axis-camera:camera_inventory",
  "template": {
    "rule_bindings": {
      "rule-uuid-a": {
        "credential_rule_id": "rule-uuid-a",
        "username": "cam-site-a",
        "password_secret_ref": "credentialref:network-credential-secret:...",
        "credential_broker": { "schema": "serviceradar.edge_credential_broker_grant.v1", "...": "..." },
        "scheme": "https",
        "rtsp_port": 554,
        "insecure_skip_verify": false
      },
      "rule-uuid-b": { "...": "..." }
    }
  },
  "inputs": [
    {
      "name": "devices",
      "items": [
        { "uid": "sr:dev:1", "ip": "192.0.2.10", "credential_rule_id": "rule-uuid-a" },
        { "uid": "sr:dev:2", "ip": "198.51.100.20", "credential_rule_id": "rule-uuid-b" }
      ]
    }
  ]
}
```

- **Why**: With 5,000 cameras across 20 site rules, `rule_bindings` has 20 entries instead of 5,000 copies of credentials and broker grants. Each target item adds only ~55 bytes (`"credential_rule_id"`).
- **Single-rule fallback**: If only one rule matches on an agent, the consolidated assignment still uses `rule_bindings` (and may also keep common non-secret defaults in `template` or resolve uniformly via `rule_bindings[credential_rule_id]`) so the plugin has one consistent multi-rule code path, while standalone/manual assignments without `rule_bindings` continue using top-level `template`.
- **Shard-level pruning**: When a consolidated policy spans multiple shards (for example >5,000 targets or >`max_rules_per_assignment` rules), each shard's `template.rule_bindings` includes ONLY the `rule_id`s actually referenced by targets in that shard. A shard never receives credentials for targets it does not own.

### Decision 2: Manifest opt-in (`consolidate_rules: true`) and mixed-fleet gating

- `Manifest` validates an optional boolean `consolidate_rules` (default `false`) on each `provisioning.consumers[]` entry, rejecting `consolidate_rules: true` when `target_cardinality == "single"`.
- `PluginAssignmentMaterializer` checks `consolidate_rules` on the **agent's selected compatible approved package** (not merely the global latest package).
  - If an older agent stays on `axis-camera` `0.1.6` (via mixed-fleet capability filtering), that package does not declare `consolidate_rules: true`, so the agent continues receiving legacy per-rule assignments (`network-credential-rule:<rule_id>:<purpose>`).
  - If a capable agent selects `axis-camera` `0.3.0` (which declares `consolidate_rules: true`), the materializer consolidates all matching rules into `network-credential-plugin:axis-camera:camera_inventory`.

### Decision 3: Cross-rule target precedence and conflict handling

`selected_rules_for_agent/4` already orders rules by `{priority, inserted_at}` and rejects equal-priority rules with identical `target_query`. When consolidating multiple rules with **different** `target_query` strings that overlap on the same resolved device (`uid` / canonical target key):

1. Evaluate rules in ascending `{priority, inserted_at}` order.
2. If two rules with **different priorities** match the same target, the lower numeric priority (higher precedence) rule wins and supplies that target's `credential_rule_id`.
3. If two rules with **equal priority** match the same target with different secrets/rules, fail closed for that conflicting target (exclude it from the consolidated target set and record a `:conflicting_target_credential_rules` skip) rather than silently picking an arbitrary credential.
4. Rules matching zero targets after deduplication/sharding are omitted from `template.rule_bindings` so unused credentials are never materialized onto an agent.

### Decision 4: Legacy per-rule assignment retraction on transition

When an agent transitions from legacy per-rule assignments (`network-credential-rule:<rule_id>:<purpose>`) to a consolidated assignment (`network-credential-plugin:<plugin_id>:<purpose>`):

1. Materialize and upsert the consolidated assignment first.
2. Only after the consolidated reconcile succeeds without `hold_reason: :targets_unresolved`, disable any remaining enabled `source: :policy` assignments on that agent whose `policy_id` matches `network-credential-rule:<rule_id>:<purpose>` for the rules covered by the consolidated assignment.
3. This ordering ensures a zero-gap transition and preserves existing assignments if SRQL resolution temporarily returns empty (`targets_unresolved`).

### Decision 5: Delivery-time `rule_bindings` grant refresh, resolution, and config hashing

Mirror the existing `controllers` pattern in `CredentialBrokerDelivery` and `AgentConfigGenerator`:

- `CredentialBrokerDelivery.refresh_rule_binding_grants(params, opts)` walks `template.rule_bindings` sorted by `rule_id`, ensures each entry's embedded `credential_broker` grant is fresh (re-minting on expiry with the same scope), and returns `{updated_params, [{rule_id, grant}, ...]}`.
- `AgentConfigGenerator` resolves each `rule_bindings[rule_id]` entry through `SecretRefs.resolve_runtime_params/3` using that entry's own grant and `with_audit_sink()` so every secret resolution is independently audited against its own grant.
- If a single rule binding fails secret resolution, `AgentConfigGenerator` falls back to `SecretRefs.public_params/1` for that binding (redacting unresolved refs) without breaking the other rule bindings in the same assignment.
- `strip_credential_broker_payload/1` strips `credential_broker` inside every `template.rule_bindings[*]` entry so periodic grant rotation does not change the stable config-version hash.
- `policy_credential_broker_assignment?/1` recognizes `template.rule_bindings[*].credential_broker` so `maybe_add_policy_credential_secret_fields/3` and delivery-time secret materialization trigger even when top-level `template.credential_broker` is absent.

### Decision 6: Axis plugin per-target config overlay and Digest auth isolation

In `go/cmd/wasm-plugins/axis/`:

- Extend the decoded envelope to parse optional `rule_bindings map[string]json.RawMessage` from `template` and optional `credential_rule_id string` on each target item.
- For each target, resolve its effective `Config` by overlaying `rule_bindings[target.CredentialRuleID]` (when present) onto the base `Config`, then applying per-target address/port metadata (`ip`, `http_port`, `rtsp_port`).
- If a target references a `credential_rule_id` missing from `rule_bindings`, fail that target cleanly with a descriptive non-secret error while continuing the rest of the batch.
- In `fleet_poll.go` / `http_digest.go`, ensure each camera's batched Digest auth state uses that target's effective `Username` and `Password` (never reusing an HA1 computed for another rule's credentials across cameras).
- In `axis_source_resolution.go` (`axis-camera-stream` and snapshot/still resolution), `selectAxisTarget` returns the target's effective `Config` with its `rule_bindings` overlay applied so live streaming, NVR recording, and still capture seamlessly use the matched rule's credentials inside one consolidated `axis-camera-stream` assignment.

## Risks / Trade-offs

- **Config size ceiling for extreme 1:1 per-camera rules**: Each `rule_bindings` entry is ~150-250 bytes after delivery resolution. Capping `max_rules_per_assignment` (default `256`) ensures `get_config` stays well below `pluginMaxPayloadBytes` (1 MiB) even if an operator creates thousands of 1-camera rules; exceeding the cap splits into bounded shards with shard-pruned `rule_bindings`.
- **Single-rule failure blast radius**: Because one assignment now spans multiple rules, a single rule with a bad secret or unreachable camera must not fail the entire assignment. Both `AgentConfigGenerator` (per-binding secret resolution isolation) and `axis-camera` (per-target batch error isolation) handle failures per-rule / per-target without aborting healthy rules.
- **Mixed gateway/partition + agent-scoped rules**: When an agent has both agent-scoped and partition-scoped rules for the same `(plugin_id, purpose)`, each rule resolves its targets using its own scope/sharding pool first, and the materializer consolidates the resulting per-agent target set for `agent_id`.
