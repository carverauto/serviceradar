# wasm-plugin-system Specification (Delta)

## ADDED Requirements

### Requirement: Multi-Rule Credential Assignment Consolidation
The control plane SHALL consolidate multiple `network_credential_rules` matching the same `(agent, plugin_id, purpose)` into a single policy assignment (`network-credential-plugin:<plugin_id>:<purpose>`) when the agent's selected compatible approved plugin package declares `consolidate_rules: true` on the `per_target` consumer, storing per-rule credentials and overrides in `template.rule_bindings` keyed by `credential_rule_id` and tagging each target item with its winning `credential_rule_id`.

#### Scenario: Multiple distinct credential rules collapse to one assignment per agent
- **GIVEN** an agent compatible with an approved `per_target` plugin package whose consumer declares `consolidate_rules: true`
- **AND** three enabled credential rules with distinct secrets match three separate devices on that agent
- **WHEN** `PluginAssignmentMaterializer` reconciles rules for that agent
- **THEN** the control plane materializes one `PluginAssignment` with `policy_id` `network-credential-plugin:<plugin_id>:<purpose>` containing three target items tagged with their respective `credential_rule_id` and three corresponding entries in `template.rule_bindings`
- **AND** supersedes and disables any legacy `network-credential-rule:<rule_id>:<purpose>` assignments previously materialized for those rules on that agent

#### Scenario: Higher-priority rule wins overlapping targets and equal-priority overlaps fail closed
- **GIVEN** two consolidated rules matching the same target device `sr:dev:1`
- **WHEN** rule A has priority `10` and rule B has priority `20`
- **THEN** `sr:dev:1` appears once in the consolidated target list tagged with rule A's `credential_rule_id`
- **AND** when two distinct rules with equal priority match `sr:dev:1`, `sr:dev:1` is excluded from the consolidated target list with a conflict skip rather than receiving an arbitrary credential

#### Scenario: Shard pruning excludes unreferenced rule bindings
- **GIVEN** a consolidated policy split into two shards where shard 1 contains only targets matched by rule A and shard 2 contains only targets matched by rule B
- **WHEN** the assignments are materialized
- **THEN** shard 1's `template.rule_bindings` contains only rule A and shard 2's `template.rule_bindings` contains only rule B
- **AND** rules matching zero targets on an agent are omitted from `template.rule_bindings`

#### Scenario: Non-opted-in plugins and legacy compatible packages keep per-rule assignments
- **GIVEN** a plugin package whose consumer does not declare `consolidate_rules: true` (including an older compatible package selected for a legacy agent in a mixed fleet)
- **WHEN** `PluginAssignmentMaterializer` reconciles multiple credential rules for that agent
- **THEN** the control plane preserves legacy per-rule assignments (`network-credential-rule:<rule_id>:<purpose>`) without breaking backward compatibility

#### Scenario: Single-cardinality consumers reject rule consolidation
- **GIVEN** a plugin manifest declaring both `target_cardinality: single` and `consolidate_rules: true` on the same provisioning consumer
- **WHEN** `ServiceRadar.Plugins.Manifest` validates the manifest
- **THEN** validation fails with a manifest error rejecting the incompatible combination

### Requirement: Multi-Rule Credential Broker Delivery and Hash Stability
The control plane SHALL independently refresh, resolve, and audit each `credential_broker` grant inside `template.rule_bindings` during agent config generation while stripping rotating broker grant payloads from config-version hashing.

#### Scenario: Each rule binding resolves with its own refreshed grant and audit record
- **GIVEN** a consolidated assignment whose `template.rule_bindings` contains two rules with expired embedded `credential_broker` grants referencing two different encrypted secrets
- **WHEN** `AgentConfigGenerator` generates config for the assigned agent
- **THEN** each rule binding's grant is re-minted with its original scope, its `*_secret_ref` fields are resolved through `SecretBroker` using that binding's grant, and an audit row is recorded per secret resolution
- **AND** a resolution failure on one rule binding redacts only that binding without breaking secret delivery for the other binding

#### Scenario: Rotating rule-binding grants do not cause spurious config version churn
- **GIVEN** a consolidated assignment whose `template.rule_bindings` grants are re-minted with new grant IDs and expiry timestamps while the target list and non-broker parameters are unchanged
- **WHEN** `AgentConfigGenerator` computes the assignment's stable config version hash
- **THEN** the resulting config version hash remains identical
