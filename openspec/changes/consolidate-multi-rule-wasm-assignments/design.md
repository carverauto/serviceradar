# Design: Multi-Rule Credential Consolidation for Wasm Plugin Assignments

## Context

`PluginAssignmentMaterializer` translates `network_credential_rules` into `PluginAssignment` rows backed by `serviceradar.plugin_inputs.v1` envelopes. Today each `(rule, purpose)` pair produces its own `policy_id` (`network-credential-rule:<rule_id>:<purpose>`), which works when all targets share one rule, but fragments an agent into `N` assignments whenever an operator creates `N` rules targeting different sites, buildings, or individual devices for the same plugin.

Meanwhile, `AgentConfigGenerator` and `CredentialBrokerDelivery` already implement multi-grant delivery for nested `"controllers"` lists (`refresh_controller_grants/2`, `materialize_controller_credentials/2`, `strip_controller_credential_broker_payloads/1`), and `go/pkg/agent` already separates target lists from `get_config` via `get_target_page`.

## Goals / Non-Goals

- **Goals**:
  - Consolidate multiple matching `network_credential_rules` for the same `(agent_id, plugin_id, purpose)` into a single `PluginAssignment` when the plugin opts in.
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
- **One assignment, no shards**: The consolidated policy is not a credential rule, so the one-enabled-assignment-per-owner unique index admits exactly one enabled row of it per `(partition, agent, plugin)`. It is therefore planned with `single_assignment: true`: a target set above the paginated item or byte limit fails loudly (naming the target query to narrow) instead of splitting into shards the index would refuse. `template.rule_bindings` is still pruned to the rules the delivered targets reference.

### Decision 2: Manifest opt-in (`consolidate_rules: true`) and mixed-fleet gating

- `Manifest` validates an optional boolean `consolidate_rules` (default `false`) on each `provisioning.consumers[]` entry, rejecting `consolidate_rules: true` when `target_cardinality == "single"`.
- `PluginAssignmentMaterializer` checks the opt-in on the **agent's selected compatible approved package** (not merely the global latest package). The selected package opts in either through its own credential profile for the provider, whose matching consumer (same `plugin_id`, `purpose` and `auth_methods`) declares `consolidate_rules: true`, or, for a companion package without a credential profile such as `axis-camera-stream`, by listing the purpose under `integrations.consolidated_rule_purposes`. Nothing is inferred from capabilities such as `get_target_page`, and a package that declares neither keeps per-rule assignments. Consolidation applies only when every rule's consumer is opted in on that package.
  - If an older agent stays on `axis-camera` `0.1.6` (via mixed-fleet capability filtering), that package does not declare `consolidate_rules: true`, so the agent continues receiving legacy per-rule assignments (`network-credential-rule:<rule_id>:<purpose>`).
  - If a capable agent selects `axis-camera` `0.3.0` (which declares `consolidate_rules: true`), the materializer consolidates all matching rules into `network-credential-plugin:axis-camera:camera_inventory`.

### Decision 3: Cross-rule target precedence and conflict handling

`selected_rules_for_agent/4` already orders rules by `{priority, inserted_at}` and rejects equal-priority rules with identical `target_query`. When consolidating multiple rules with **different** `target_query` strings that overlap on the same resolved device (`uid` / canonical target key):

1. For each target, take the lowest numeric priority among the rules that matched it, independent of the order rules are evaluated in.
2. If two rules with **different priorities** match the same target, the lower numeric priority (higher precedence) rule wins and supplies that target's `credential_rule_id`.
3. If two rules with **equal priority** match the same target with different secrets/rules, fail closed for that conflicting target (exclude it from the consolidated target set and record a `:conflicting_target_credential_rules` skip) rather than silently picking an arbitrary credential.
4. Rules matching zero targets after deduplication/sharding are omitted from `template.rule_bindings` so unused credentials are never materialized onto an agent.

### Decision 4: Legacy per-rule assignment retraction on transition

When an agent transitions from legacy per-rule assignments (`network-credential-rule:<rule_id>:<purpose>`) to a consolidated assignment (`network-credential-plugin:<plugin_id>:<purpose>`):

1. When no rule's target query resolves any row, the targets are unknown: the reconciler holds the existing consolidated assignment (`hold_reason: :targets_unresolved`) and the legacy rows are left alone.
2. Otherwise the merged target set is authoritative, including when ownership, sharding or conflict filtering leaves it empty for this agent. In one database transaction the materializer disables the agent's enabled legacy rows for the consolidated rules (within the recovery partition when one is pinned) and then reconciles the consolidated assignment with `hold_unresolved_targets: false`, so an empty authoritative set retracts it. A lookup or write failure rolls the whole transition back, restoring the legacy rows.
3. Disabling the legacy rows first inside the transaction is what lets the consolidated row pass `NoDuplicateEnabledAssignment`, which refuses a non-rule policy row next to an enabled rule-owned row; the commit makes the switch atomic for the agent.

### Decision 4a: Rule lifecycle ownership of the consolidated assignment

The consolidated `policy_id` names no rule, so ownership comes from `template.rule_bindings`: every rule keyed there owns the assignment.

- `OwnedAssignmentRetraction` finds consolidated rows by binding membership when a rule is disabled, deleted or narrowed, and retracts the whole row; the next reconcile rebuilds it from the rules that remain, or leaves it disabled when none do.
- `admit_enabled_assignment/4` share-locks and checks every bound rule before the assignment store writes an enabled consolidated row, closing the same reconcile-versus-owner-update window as for per-rule rows.
- The orphan report and `CredentialRuleConsumers.list_for_rule/2` attribute the row to each bound rule.
- Policy recovery for a rule whose agent now consolidates is reported against the consolidated row that carries the rule's binding. When the agent's package does not consolidate, recovery reconciles only the requested rule.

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
- For each target, resolve its effective `Config` by overlaying `rule_bindings[target.CredentialRuleID]` (when present) onto the base `Config`, then applying the target's address (`ip`). Transport settings (scheme, ports) come from the rule binding, not from target items.
- If a target references a `credential_rule_id` missing from `rule_bindings`, fail that target cleanly with a descriptive non-secret error while continuing the rest of the batch.
- In `fleet_poll.go` / `http_digest.go`, ensure each camera's batched Digest auth state uses that target's effective `Username` and `Password` (never reusing an HA1 computed for another rule's credentials across cameras).
- In `axis_source_resolution.go` (`axis-camera-stream` and snapshot/still resolution), `selectAxisTarget` returns the target's effective `Config` with its `rule_bindings` overlay applied so live streaming, NVR recording, and still capture seamlessly use the matched rule's credentials inside one consolidated `axis-camera-stream` assignment.

## Risks / Trade-offs

- **Config size ceiling for extreme 1:1 per-camera rules**: Each `rule_bindings` entry is ~150-250 bytes after delivery resolution. A consolidated assignment whose payload exceeds the paginated byte limit fails its reconcile with an error naming the limit rather than splitting, because a second enabled row of the same non-rule policy is refused by the ownership index.
- **Single-rule failure blast radius**: Because one assignment now spans multiple rules, a single rule with a bad secret or unreachable camera must not fail the entire assignment. Both `AgentConfigGenerator` (per-binding secret resolution isolation) and `axis-camera` (per-target batch error isolation) handle failures per-rule / per-target without aborting healthy rules.
- **Mixed gateway/partition + agent-scoped rules**: When an agent has both agent-scoped and partition-scoped rules for the same `(plugin_id, purpose)`, each rule resolves its targets using its own scope/sharding pool first, and the materializer consolidates the resulting per-agent target set for `agent_id`.
