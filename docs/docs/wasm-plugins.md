---
sidebar_position: 8
title: Wasm Plugins
---

# Wasm Plugins

ServiceRadar supports sandboxed WebAssembly (Wasm) plugins for custom checkers and integrations. Plugins are uploaded or imported through the web UI, reviewed for capabilities and allowlists, and then assigned to agents. Agents run plugins in an embedded Wasm runtime (`wazero`) with strict resource limits and a capability-based host ABI.

This page is an operator-facing conceptual overview. For the full plugin SDK and authoring reference — manifest fields, config and result schemas, the host ABI, code examples, and build instructions — see the developer portal at [developer.serviceradar.cloud](https://developer.serviceradar.cloud).

## Why Wasm Plugins

Wasm plugins let ServiceRadar extend its checking capabilities without trusting arbitrary native code on the edge:

- **Sandboxed.** Each plugin runs inside an isolated Wasm runtime. It cannot touch the host filesystem, network, or processes directly.
- **Capability-based.** A plugin can only do what its manifest explicitly declares and an operator explicitly approves. Every host call is mediated and enforced.
- **Resource-limited.** The agent enforces per-plugin budgets for memory, CPU time, and open connections.
- **Portable.** Plugins compile to a single `wasm32-wasi` artifact that runs identically across agent platforms.

The current edge model is push-based: the agent streams results to `agent-gateway`. External "pull" checkers are not part of the primary architecture; prefer Wasm plugins or first-party collectors that publish into the normal pipelines.

Wasm is also how ServiceRadar ships certain first-party checks. For example, the Dusk checker runs as a Wasm plugin executed by `serviceradar-agent` rather than as a standalone service. Wasm plugins are one part of the edge runtime — the agent also runs embedded engines (sync integrations, SNMP polling, discovery/mapping, mDNS) alongside plugins.

## Package Format

Each plugin package is made up of:

- `plugin.yaml` — the manifest (plugin identity, capabilities, permissions, resource requests)
- `plugin.wasm` — the compiled Wasm binary
- optional sidecars such as a config JSON Schema, result display contract, or
  log/event signal display contracts

The importer rejects `plugin.yaml` over 256 KiB or YAML that exceeds the decoder's heap limit, 15-second timeout or 1 MiB decoded size limit.

The control plane stores the manifest and config schema in the database and stores the Wasm binary in the configured package storage backend.

When a `secretRef` property has a matching runtime field marked
`x-serviceradar-ui-hidden: true`, supply the reference and leave the runtime
field unset. Assignment validation rejects nonempty values supplied directly
in that field. For policy assignments, Core also checks schema-declared
properties in the `serviceradar.plugin_inputs.v1` template against the package
config schema. Template values take precedence over matching top-level values.

The exact manifest fields, the supported config JSON Schema subset, and the `serviceradar.plugin_result.v1` result schema are documented in full on the [developer portal](https://developer.serviceradar.cloud).

### Package-declared integrations

External inventory plugins own their provider-specific configuration, operator
documentation, credential profile, schedule binding, inventory source label,
and source metadata display fields. Put the documentation under `docs/`, define
the configuration controls in `config.schema.json`, and publish the bounded
declarative contract under `integrations` in `plugin.yaml`:

```yaml
producer_schedules:
  - schedule_id: example-inventory.refresh
    label: Refresh example inventory
    action_id: example-inventory.refresh
    command_type: plugin.run_action
    default_cadence_seconds: 86400
    min_cadence_seconds: 3600
    max_cadence_seconds: 2592000
    credential_requirements:
      inventory_account:
        required: true
        resolution_location: agent
        grants: []

integrations:
  documentation:
    title: Example inventory configuration
    path: docs/configuration.md
  credential_profiles:
    - provider: example-inventory
      label: Example Inventory
      auth_methods:
        - id: username_password
          credential_kind: username_password
      purposes: [device_inventory]
      scope_types: [agent]
      provisioning:
        mode: producer_schedule
        schedule_id: example-inventory.refresh
        credential_requirement: inventory_account
  inventory_sources:
    - source: example-inventory
      label: Example Inventory
      metadata_fields:
        - key: site
          label: Site
```

#### One credential rule, several schedules

A `producer_schedule` profile may bind more than one schedule of the same
package, so one vendor account drives, say, an inventory refresh every 15
minutes and a telemetry poll every minute. Replace `schedule_id` with
`schedule_ids`:

```yaml
producer_schedules:
  - schedule_id: example-inventory.refresh
    default_cadence_seconds: 900
    credential_requirements:
      inventory_account: {required: true, resolution_location: agent, grants: []}
    # ...label, action_id, command_type, bounds as above
  - schedule_id: example-inventory.telemetry
    default_cadence_seconds: 60
    min_cadence_seconds: 30
    credential_requirements:
      inventory_account: {required: true, resolution_location: agent, grants: []}
    # ...

integrations:
  credential_profiles:
    - provider: example-inventory
      # ...
      provisioning:
        mode: producer_schedule
        schedule_ids:
          - example-inventory.refresh
          - example-inventory.telemetry
        credential_requirement: inventory_account
```

Rules the importer enforces:

- Declare exactly one of `schedule_id` or `schedule_ids`. `schedule_id` keeps
  working unchanged.
- `schedule_ids` is a non-empty list of at most 8 distinct ids. Every id must
  name a schedule in the same package's `producer_schedules`, and every listed
  schedule must declare the profile's `credential_requirement`.

What one rule then provisions:

- **One assignment per agent**, as before. Every listed schedule is bound to
  that assignment with the same plugin config and the same credential
  reference. The dispatcher runs each schedule independently.
- **Per-schedule cadence.** The first listed id is the primary schedule. The
  rule form's cadence field is bounded by the primary's
  `min_cadence_seconds`/`max_cadence_seconds` and overrides the primary only.
  Every other schedule runs at its own `default_cadence_seconds`; the override is
  never copied onto a schedule with a different cadence contract.
- **Shared on/off.** The rule's recurring-refresh switch arms and disarms all of
  its schedules together. Disabling or deleting the rule disables its
  assignments immediately; revoking the package or removing an id from
  `schedule_ids` in a new package version disables the affected schedules on
  the next credential reconciliation.
- **Run Now** on the credential rules page dispatches the primary schedule.

Each assignment has its own schedule row for each declared schedule id, so
multiple rules for the same package retain independent credential bindings and
settings. Unbound templates remain unique per package and schedule id. Repeated
reconciliation reuses the assignment's rows; an unchanged pass reports
`schedules_bound: 0`. Package contract synchronization updates the label,
description, and contract on every matching row while preserving operator
settings.

ServiceRadar validates this data while importing the signed package and builds
the credentials UI, assignment reconciliation, schedule binding, and discovery
source display from it. Adding another provider does not require a core catalog
entry, provider module, documentation page, or workflow. The protected
`external-wasm-plugin.yml` workflow accepts any repository matching the
configured external plugin namespace and packages conventional `docs/`,
`display/`, and `schemas/` resources with the module.

Provider code is never loaded into the control plane. Core consumes only the
validated descriptor, JSON Schema, generic discovery envelope, and nested
`source_metadata`; duplicate provider/source claims and attempts to replace a
reserved built-in provider are rejected.

### Northbound actions on discovered devices

For both launch and poll, the dispatcher selects among enabled assignments for
the provider's package. If any are credential-rule-owned, exactly one must have
an enabled rule whose target query and edge scope (agent, gateway, or partition)
cover every target device. That assignment takes precedence over manual
assignments. Zero or multiple matches return `ambiguous_plugin_assignment` and
log a warning without dispatching; invocations without device target snapshots,
including event-only invocations, cannot select a rule-owned assignment.

When no rule-owned candidates exist, a sole enabled assignment is selected as
before. With multiple candidates, exactly one must run on a preferred agent
from the invocation's target snapshots; otherwise dispatch returns the same
ambiguity error instead of choosing the first assignment.

A package that declares `inventory_sources` and northbound `actions` receives,
on every device and interface target, `attributes.integration_ids`: the
target device's `integration_id` identifiers whose `<source>:` prefix is one of
the package's own declared sources, sorted and deduplicated. Identifiers of
other sources are never included. These system-supplied identifiers remain in
the dispatch payload even when the action declares a target-field allowlist
that omits `attributes`.

An action credential requirement can take its secret from the package's own
provisioned credentials instead of naming one:

```yaml
actions:
  - action_id: example-inventory.move_device
    label: Move device between accounts
    scopes: [device]
    safety_classification: destructive
    requires_confirmation: true
    input_schema:
      type: object
      properties:
        destination_rule_id: {type: string}
    credential_requirements:
      source_account:
        credential_source: assignment_schedule
        requirement: inventory_account
        required: true
        allow: {methods: [POST], hosts: [api.example.com]}
      destination_account:
        credential_source: package_rule
        rule_input: destination_rule_id
        required: true
        allow: {methods: [POST], hosts: [api.example.com]}
```

`assignment_schedule` uses the secret bound under `credential_refs[<requirement>]`
of the enabled producer schedule on the plugin assignment the action runs on;
`requirement` must be the `provisioning.credential_requirement` of one of the
package's `producer_schedule` credential profiles. `package_rule` uses the
credential rule whose id the operator selects in the `rule_input` field, which
must name a string property in the action's `input_schema`. The package must
declare a `producer_schedule` credential profile. Only enabled rules
provisioned for the same package and provider are candidates; when the action
requirement declares `purpose`, the rule's purpose must match it exactly.

The action form lists candidate rules by name. Selecting a rule for a
user-launched action requires `settings.credentials.manage` as well as the
permission to launch the action. At grant preparation, the selected rule must
cover the dispatch assignment's agent and every target device through its
agent, gateway, or partition scope and its device target query. Invalid queries
and unsupported query filters are rejected rather than ignored; supported
filters are defined by `ServiceRadar.SRQLDeviceMatcher.filters_supported?/1`.
The form's candidate list does not guarantee that a rule covers the selected
targets; launch and poll grant preparation enforce that boundary.

If there are no candidate rules, or the lookup fails, the form displays that
state and disables submission when the credential input is required. An
optional `package_rule` credential can be omitted, in which case no grant is
issued for it. `required: true` on a `package_rule` requirement makes its input
required even when the input schema does not list it in `required`.

Neither source may be combined with `credential_secret_id`, `secret_ref` or any
secret input key, so an action input can never select arbitrary credential
material. An unresolved schedule binding,
an invalid supplied rule, or a missing required rule fails grant preparation
before the command is dispatched.

### Pre-production validation

Validate a new inventory integration in a non-production partition before
enabling its recurring schedule:

1. Run the plugin repository's complete verification target, including unit
   tests, static analysis, TinyGo compilation, deterministic bundle
   reproduction, and vulnerability scanning.
2. Publish an exact release tag through the protected generic workflow. Import
   and approve the signed package, then confirm that its configuration fields,
   credential profile, documentation, source labels, and disabled schedule all
   come from the package descriptor.
3. Assign the package to one test agent with a least-privilege credential rule
   and use **Run Now**. Confirm that the command status contains only bounded
   identifiers, counts, and hashes and that logs, results, and audit events do
   not contain credentials or bearer tokens.
4. Compare the source-inventory API result with a current provider export.
   Verify row counts, stable source object and integration IDs, declared
   metadata, and canonical DIRE matches. Replaying the same collection while all
   members are live must be a no-op; a member deleted since activation must be
   revived on the next replay. A later complete collection may mark omitted
   observations absent but must not delete canonical devices.
5. Run two collections at a shortened approved cadence, then restore the
   intended cadence. Verify recurring and Run Now executions use the same
   assignment, credential, RBAC, audit, timeout, and result-ingestion path.
6. Exercise rollback by disabling the schedule or revoking the package and
   confirming that no further command can be dispatched while existing source
   observations remain auditable.

Plugins that emit OCSF events or OTEL-style logs must also declare
`signal_schemas` in `plugin.yaml`. Each signal schema points at a payload JSON Schema
and a declarative display contract shipped with the same package version. See
[Telemetry Display Contracts](./telemetry-display-contracts.md) for the operator
review model and fallback behavior.

Use the `emit_telemetry` capability for first-class plugin events, logs, or
metric batches that should be ingested independently of the check result. Metric
time-series must use the canonical `serviceradar.metric.v1` telemetry payload;
`serviceradar.plugin_result.v1` metrics are no longer a metric ingestion path.
Check-scoped annotations can still use the `events` field in
`serviceradar.plugin_result.v1`, but those events are coupled to `submit_result`
and are not a streaming telemetry surface.

### Condition events and condition scopes

For a cursor-based feed that already emits individual condition transitions,
set `metadata.condition_mode` to `transition` on each OCSF telemetry record
and supply a stable `event_id` for retries. The agent forwards each record
without retaining the condition or generating clears. The producer supplies
any explicit recovery events. This setting belongs on the telemetry record
envelope. The OCSF payload keeps its usual condition and correlation fields.

A Wasm plugin keeps no state between runs, so a check that reports a resource's
health emits the same condition every run. The agent de-duplicates these for
the plugin. An `ocsf_event` telemetry record is a condition event when its
`unmapped` object carries:

- `condition_key` (string): a stable key for the condition, for example
  `example:<device_ref>:<alert_name>`.
- `level` (string): `ok`, `warning`, or `critical`. When `unmapped` also carries
  numeric `ratio`, `warn`, and `crit`, the agent applies hysteresis so a value
  parked at a threshold does not flap between levels.

Per assignment and key, the agent forwards a condition event the first time it
sees the key, when the level changes, and at most once every 15 minutes while
the level is unchanged. Other repeats are accepted and dropped. State for a key
that is not observed for an hour is forgotten.

Those rules forward the first `ok` of every key. A plugin that mirrors a
vendor's list of active alerts would have to emit `ok` for every possible alert
on every device each run, or emit only active alerts and never deliver the
clear. Condition scopes solve this. Add `unmapped.condition_scope` (string, for
example `example:<source_instance>:alerts`) to each condition event, emit only
the active (non-ok) conditions, and close each run with one scope-complete
marker record for the scope:

```json
{
  "class_uid": 1008,
  "category_uid": 1,
  "type_uid": 100801,
  "activity_id": 1,
  "severity_id": 1,
  "message": "condition scope snapshot",
  "unmapped": {
    "condition_scope_complete": "example:source-01:alerts",
    "active_condition_keys": ["example:dev-01:thermal_throttle"]
  }
}
```

`active_condition_keys` lists every key in the scope that the plugin currently
considers non-ok; it is required and may be empty. The marker may be emitted in
the same `emit_telemetry` call as the conditions or in a later call of the same
run. For scoped conditions the agent:

- Forwards non-ok levels with the rules above and remembers the last forwarded
  record for each key.
- Never forwards or refreshes `ok` for a key it has not seen at a non-ok level.
- Forwards `ok` once for a key it remembers at a non-ok level, then forgets the
  key.
- On a marker, synthesizes one `ok` event for each remembered non-ok key in the
  scope that the marker does not list, then forgets those keys. The clear
  copies the class, device, and `unmapped` fields of the last forwarded event,
  with `level` set to `ok`, informational severity, the message
  `Condition cleared: <condition_key>`, a new event id and time, and
  `unmapped.condition_cleared_by` set to `condition_scope_complete`. Clears are
  placed directly after the marker, sorted by `condition_key`.
- Ignores marker keys it has never seen, and forwards the marker itself
  unchanged.

Emit the marker only when the run observed the whole scope. A run that
collected partially must omit the marker: no marker means no clears. Scoped
state is in memory and is forgotten after an hour without observations, and
forgetting a key never synthesizes a clear. An alert that clears while the
agent is restarting is therefore not cleared by the agent. Events without
`condition_scope` keep the unscoped behavior.

## Gateway-Mediated Artifacts

Wasm plugins can produce more than small health-check results. A plugin that
needs durable snapshots, SBOM evidence, or other large
artifacts should use the host SDK artifact APIs. Those calls are logical
ServiceRadar operations such as opening an artifact, writing chunks, committing
with metadata, aborting, and reporting the committed object identity in the
plugin result.

The plugin never receives NATS JetStream Object Store credentials and never talks
to web-ng directly. The agent brokers the host call through agent-gateway, and
agent-gateway writes through the normal internal object-storage path. Native
add-ons follow the same boundary. Choose a native add-on only when the producer
needs OS or runtime capabilities outside the Wasm sandbox, not because it needs
durable artifact staging.

For threat-intelligence or dataset feeds, the producer is responsible for
provider-specific download, schema validation, checksum verification, archive
handling, and normalization. Core no longer stores or matches vulnerability
advisory batches from plugins or add-ons; submitted advisory batches are
dropped with a logged reason (see
[Plugins that publish advisories](./endpoint-software-security.md#plugins-that-publish-advisories)).

Scheduled feed or diagnostic producers declare `producer_schedules` in the
plugin package manifest. ServiceRadar persists those declarations, renders
operator-owned settings for cadence, credentials, and assignment, and dispatches
due runs through the existing agent commandbus with `plugin.run_action`. The
scheduled invocation payload uses `serviceradar.producer_schedule_run.v1`; the
plugin remains responsible for provider-specific fetch and normalization.
Operator-selected credentials are converted into scoped `credential_brokers` in
the command payload. Raw `credential_refs` remain platform state and are not sent
directly to the agent.

```yaml
capabilities:
  - get_config
  - submit_result
  - http_request
  - artifact-staging:v1
  - producer-schedule:v1

producer_schedules:
  - schedule_id: daily_dataset_refresh
    label: Refresh dataset
    action_id: dataset.refresh
    command_type: plugin.run_action
    default_cadence_seconds: 86400
    min_cadence_seconds: 3600
    max_cadence_seconds: 2592000
    jitter_seconds: 120
    dispatch_scope: assignment
    payload_template:
      feed_key: primary
```

### Import network configurations

For one-way imports, declare both `ncm-config-ingest:v1` and
`artifact-staging:v1` in the package manifest. Core matches the approved
package to the host's attestation and checks that both capabilities are
declared and granted. Use the existing artifact and result calls.

Stage each UTF-8 configuration separately. Return only metadata and artifact
references in `Result.details` because viewers can read status details.
Set both result labels, `kind=ncm_config_batch` and
`schema=serviceradar.ncm_config_batch.v1`. Put each configuration in the
`details.entries` array with the following information.

- Supply the entry's `device_uid` or a `device_lookup` that identifies one
  active device, for example an `external_source` and `external_device_id`
  pair. Core refuses missing or ambiguous matches.
- Set `config_kind` to `running`, `startup`, or `scoped_gnmi`. Use the committed
  `artifact.object_key` in the form
  `agent-artifacts/<agent_id>/<assignment_id>/ncm-config/<config_kind>/<32-lowercase-hex-digits>`
  and the hex digest of the staged bytes in `artifact.sha256`.
- Set `secrets_masked` to the boolean `true` if the provider masked secrets.
  It defaults to `false` for these batches. Include `external_revision_id`
  and an ISO 8601 `retrieved_at` when available. For YANG snapshots, specify
  `config_format`, `yang_models`, and `scope_paths` instead of relying on the
  default `cli_text` format.

Use a fresh object key for each new observation, even when the bytes are
unchanged. If a batch is redelivered, Core reuses the existing capture for
the same object key, resolved device UID, configuration kind, and digest.

Core records the host-attested plugin as `wasm:<plugin_id>` and the transport
as `external_ncm`. Legacy OpenText NOM `running_config` results retain their
existing artifact keys and default to masked. Without provenance, the legacy
source remains `opentext-nom`. See the [SRQL reference](./srql-language-reference.md#queryable-entities)
for capture filters.

## Capability and Permission Model

Capabilities and permissions are the core of the plugin security model. They are declared in the manifest and approved during import review. The agent enforces both the capability list and the permission allowlists on every host call.

- **Capabilities** authorize host functions such as retrieving plugin configuration, writing runtime logs, emitting telemetry, submitting results, making HTTP requests, or opening TCP/UDP connections. A plugin cannot call a host function it did not declare. Core also checks capabilities for operations such as [network configuration imports](#import-network-configurations).
- **Permissions** are the allowlists that scope those capabilities — for example, the set of HTTP hostnames, CIDR networks, and ports a plugin may reach. Network access is denied by default and only widened by explicit allowlist entries.

Because capabilities and permissions are visible in the manifest, reviewers can see a plugin's full blast radius before approving it. Always confirm them during import review, especially for plugins assigned to customer edge agents or networks that can reach sensitive systems.

The full list of capability names and permission keys lives on the [developer portal](https://developer.serviceradar.cloud).

### Host compatibility in mixed fleets

Core checks the package manifest for `grpc_request`, `get_target_page`,
`http_request_batch` and `emit_inventory_batch` against the capabilities
each agent advertises. Agents that advertise `get_target_page` also support
both batch functions, even if they omit those names. Wasm resolves static
imports before plugin code runs, so withholding a grant or providing a
runtime fallback cannot compensate for a missing host function.

Credential rules select the newest compatible approved version per agent.
If approved versions exist but none are compatible, Core records
`incompatible_agent_capabilities` for that rule and continues with other
providers. Keep a compatible version approved until older agents are upgraded.

Automatic rollouts mark agents that cannot run the candidate as
`missing_required_agent_capability`. Core omits an assignment from the
agent's configuration if its effective package, including any rollout
override, fails the compatibility check.

### Concurrent HTTP requests (`http_request_batch`)

Declare `http_request_batch` in `plugin.yaml` and approve it during import
review. Granting `http_request` alone does not enable batching. Each request
uses the same domain, network and port allowlists, TLS trust, redirect rules,
conditional ETag handling and credential broker checks as `http_request`.

Pass a JSON object with a `requests` array of 1 to 128 `http_request` objects.
The entire input must fit within 2 MiB. Set `max_concurrency` to limit how many
requests the agent runs at once. The default is 32 for omitted or nonpositive
values. The agent caps concurrency at 128 or the request count, whichever is lower.

The returned `results` array follows input order. Check each item separately.

- When `ok` is true, inspect `response.status` for the HTTP outcome, including
  4xx and 5xx responses. Batch responses always use JSON with `body_base64`,
  even when an item requests `status_body`.
- When `ok` is false, `error_code` and `error` describe the host failure.
  An invalid item, denied destination or timeout leaves other results intact.

The 34 MiB response body limit applies per item. Size the guest output buffer
for the entire JSON response, including base64 expansion. If it does not fit,
the host returns `-3` without partial results. Requests may already have run.

### Streaming inventory descriptor batches (`emit_inventory_batch`)

Declare `emit_inventory_batch` in `plugin.yaml` and approve it during import
review. Use this capability for fleet-scale camera discovery so a
single check run can stream bounded batches of descriptors mid-execution and
keep the final `submit_result` payload compact (well below the 2 MiB
`pluginMaxPayloadBytes` ceiling). Existing plugins that return
`camera_descriptors` inside `submit_result` continue working unchanged.

#### Host ABI contract (`serviceradar-sdk-go`)

```go
//go:wasmimport env emit_inventory_batch
func hostEmitInventoryBatch(ptr uint32, size uint32) int32
```

Pass one UTF-8 JSON object up to 2 MiB. The agent automatically splits a
batch across `EdgeRecordV1` records at descriptor boundaries to fit the
durable record size limit. Each descriptor must fit in a single record.

Send only non-secret stream origins. The agent spools descriptor JSON
before Core reduces stream addresses, so omit credentials, media paths
and alias tokens from the batch.

```json
{
  "schema": "serviceradar.camera_descriptor.v1",
  "observed_at": "2026-12-21T12:00:00Z",
  "camera_descriptors": [
    {
      "device_uid": "sr:camera-0001",
      "vendor": "axis",
      "camera_id": "cam-0001",
      "display_name": "North Gate",
      "source_origin": "rtsp://192.0.2.10:554",
      "availability_status": "available",
      "stream_profiles": [
        {
          "profile_name": "main",
          "vendor_profile_id": "main-h264",
          "source_origin": "rtsp://192.0.2.10:554",
          "rtsp_transport": "tcp",
          "codec_hint": "h264"
        }
      ]
    }
  ]
}
```

- `camera_descriptors` is required, must contain 1 to 256 JSON objects per
  call, and `schema` defaults to `serviceradar.camera_descriptor.v1` when
  omitted. The payload must be exactly one JSON document; trailing data is
  rejected.
- Camera availability comes only from each descriptor's `availability_status`
  for streamed batches. Omitting it preserves stored availability even when
  the batch succeeds.
- To report camera capabilities, include a top-level `ptz` object in the
  descriptor with three boolean fields, `pan_tilt`, `zoom`, and `presets`.
  Set all three to `false` to clear stored capabilities. If support is unknown,
  omit `ptz`. Core keeps the previous capabilities when the report is missing,
  partial, or malformed and still processes the camera.
- To report what the device senses with, set the descriptor's top-level
  `sensor_kind` to `camera` or `radar`. Omit it when the kind is unknown: Core
  keeps the stored kind when the value is missing or not one of the two, and a
  source without a stored kind is treated as a camera.
- Return codes follow the standard host ABI: `0` when every durable spool part
  has been admitted, `-1` for invalid/empty/over-count payloads, `-2` when
  `emit_inventory_batch` is not granted, `-3` when the payload exceeds 2 MiB
  or an individual descriptor exceeds the durable edge record bound, and `-5`
  when the durable spool or standing output grant is unavailable.
- The contract for `github.com/carverauto/serviceradar-sdk-go/v2/sdk` calls
  for `sdk.EmitCameraDescriptors(descriptors)` to serialize the slice in an
  `InventoryBatch` envelope with the camera schema above and call
  `env.emit_inventory_batch(ptr, size)`. Check that your SDK version provides
  the helper. The in-tree `build/wasm_plugins/testsdk` package is a test double.
- **Authoritative provenance and no-secret invariants**: The agent overwrites
  and stamps authoritative provenance (`assignment_id`, `plugin_id`,
  `package_id`, `package_version`, `content_hash`, `agent_id`, `partition`,
  and `generation`) before spooling onto the durable
  `serviceradar.plugin_results.batch` lane. Any guest-supplied provenance or
  `discovery_assignment_id` claim is ignored, and Core drops descriptor-level
  agent and gateway routing claims (`assigned_agent_id`, `agent_id`,
  `assigned_gateway_id`, `gateway_id` and their camelCase forms), assigning each
  camera to the authenticated producing agent. See the
  [data pipeline](./data-pipeline.md) for Core routing.

### Paginated target feeds (`get_target_page`)

Legacy policy-driven assignments deliver inline `serviceradar.plugin_inputs.v1`
chunks capped at 100 targets per assignment by default (up to 500 targets and
1 MB per payload). For fleet-scale plugins that manage hundreds or thousands of
targets per edge agent, declare `get_target_page` in `plugin.yaml`. Import
review highlights this capability because it grants access to assigned
targets. A blank approval list accepts all requested capabilities. If you
specify a list, include `get_target_page` to enable pagination.

Agents that support the host call advertise `get_target_page`. With that
grant, target policies use 5,000 targets per chunk by default, ignoring
the policy's inline chunk size. Per-rule assignments can override that default
with `chunk_size` in rule metadata. The planner limits each input to
10,000 targets and each assignment payload to 16 MB. It reserves 256 bytes
of the 2 MiB page for response metadata when checking an individual target.
Agents without `get_target_page` can receive inline chunks only with a
[compatible package](#host-compatibility-in-mixed-fleets). Core skips
paginated assignments for those agents.

For policy assignments, the agent keeps targets in the host-only
`serviceradar.plugin_target_pages.v1` envelope (`host_params_json`).
The control plane limits the compact configuration to 2 MiB, and the agent
refuses `get_config` for a plugin granted `get_target_page` when the final
configuration, including merged run overrides, exceeds 2 MiB. In `get_config`,
`delivery: "paginated"` and `item_count` describe each input. Its empty
`items` array does not mean the feed is empty.

The agent compares each compact input with its host block in order, checking
the name, entity, query, chunk index, chunk total, chunk hash and item count.

For actions granted `get_target_page`, the agent moves the items from
`action_invocation.target_items` into a feed named `targets` for that invocation.
When `delivery` is `"paginated"`, use `item_count` for the number delivered
and read pages with `input_name: "targets"`. The action feed takes precedence
over assignment feeds. Without the grant, action items stay inline.

TinyGo guests can import the host call with this signature.

```go
//go:wasmimport env get_target_page
func hostGetTargetPage(reqPtr, reqLen, respPtr, respLen uint32) int32
```

Pass a JSON request such as `{"cursor":"","limit":100,"input_name":""}`.
Set `reqLen` to zero to use the defaults. An empty input name selects all inputs.
An omitted or zero limit selects 100 items. The host caps positive limits
at 500 and rejects negative limits.

The return value gives the number of JSON bytes written. The response
includes `cursor`, `limit`, `items`, `next_cursor`, `total` and `has_more`.
The host returns as many consecutive items as fit within both `respLen` and
2 MiB, up to the requested limit. Even a short page can have more results.
While `has_more` is true, pass `next_cursor` unchanged as the next `cursor`
and keep the same input selection.

| Return code | Meaning |
| --- | --- |
| `-1` | Invalid request, cursor or memory range |
| `-2` | Capability denied |
| `-3` | Request too large or insufficient space for even one item or the empty response |
| `-5` | Target store unavailable, including a missing or rejected host envelope |

The host can also page inline `serviceradar.plugin_inputs.v1` items.
In the Go test SDK, `Targets.EachPage` uses `FallbackConfigJSON` for inline
data. Use `NewTargetPageClient(fetch)` to supply a host fetcher. Only an
unsupported first call triggers inline fallback during iteration. Compact
metadata alone cannot supply the targets.

### Target ownership across agents

For multi-target credential rules scoped to a gateway or partition, the
planner distributes targets among connected agents with a live control
session where the rule wins for that query and the agent can run an
approved version of the plugin. This applies to both inline and paginated
delivery. Single-target integrations require agent scope.
The planner prefers the explicit recording or relay agent, then the longest
matching recording subnet, site and zone affinity, and finally the native
owner. Rendezvous hashing selects among equally eligible agents and keeps
assignments stable across reconciliations.

For an ordinary target policy with the `get_target_page` grant, the planner
keeps each target's native owner. It distributes unowned targets among agents
that already own targets in the same policy. It then chooses inline or
paginated delivery for each agent, so a change in an agent's pagination
support alone does not move its targets.

### Consolidated credential rules

For each agent, a compatible approved package can combine rules for the
same plugin and purpose into one assignment. Set `consolidate_rules: true`
on the `per_target` provisioning consumer. A companion package without its
own credential profile lists supported purposes under
`integrations.consolidated_rule_purposes`. Agents whose selected package
lacks this opt-in keep per-rule assignments, even with `get_target_page`.
A plugin can consolidate only one purpose, and every consumer of that plugin
must opt in. A companion package lists exactly one purpose.

In `serviceradar.plugin_inputs.v1`, use each inline or paginated target's
`credential_rule_id` to look up its settings in `template.rule_bindings`.
Only rules that [win targets](./credentials.md#priority) on that agent
have entries. The assignment uses the shortest interval and longest timeout
across the valid rules. Each rule binding that carries a brokered credential
reserves 16,896 bytes of the 2 MiB Wasm config limit for the grant and secret
added at delivery, so a replacement that could not be delivered is refused
before the per-rule assignments are retracted.
If the combined targets exceed the payload limits,
narrow the queries or distribute targets across agents. The planner cannot
split a consolidated assignment using `chunk_size`.

### AXIS camera fleets

For an 8,000-camera deployment, split discovery across site edge agents using
[scoped AXIS credential rules](./credentials.md#axis) and
[Bulk Import Cameras](./device-configuration.md#bulk-import-cameras).
Start with 500-2,000 cameras per discovery-only agent or 100-250 per recording
agent and adjust for site capacity. The edge agent handles continuous
RTSP/H.264/H.265 recording through `camera_relay_rtsp`.

`axis-camera` 0.3.0 or later and `axis-camera-stream` 0.2.0 or later support
[consolidated credential rules](#consolidated-credential-rules). Expect
separate inventory and streaming assignments on each agent. A missing
binding fails only the affected camera. Streaming stops if the relay
source cannot be matched to an assigned camera.

Before deploying, check the
[host requirements and fallback behavior](https://github.com/carverauto/serviceradar/blob/staging/go/cmd/wasm-plugins/axis/README.md#config).
Grant `get_target_page`, `http_request_batch` and `emit_inventory_batch` for
paginated discovery, concurrent polling and streamed inventory.

Choose `event_mode` for each inventory rule:

- `pull_websocket` is the default mode. Turn on **Collect events** in the
  credential rule (`collect_events: true` in its metadata) to enable collection
  when cameras cannot connect to a broker. With the default `collect_events: false`,
  the plugin skips WebSocket connections. When enabled,
  authentication, connection setup, configuration and reads share each camera's
  event window. The plugin reserves part of the polling budget for PTZ discovery,
  so it may skip event collection if earlier requests use up that window.
- `listen_websocket` also needs **Collect events**. Choose it in the rule as
  **Event delivery: Live**. The agent then keeps one connection to
  `/vapix/ws-data-stream` open per camera, outside the polling budget. See
  [Live AXIS events](#live-axis-events).
- `mqtt_push` skips WebSocket polling. Cameras publish directly to a hub or
  site leaf broker. Configure the [native NATS MQTT listener](./helm-configuration.md#native-nats-mqtt)
  and use a publish-only credential scoped to the site's
  [AXIS event topics](./data-pipeline.md#axis-camera-events). For large
  fleets, use `mqtt_qos: 0`.
- `disabled` skips WebSocket collection and MQTT checks. It leaves existing
  camera publishing settings intact.

In `mqtt_push` mode the plugin checks `getClientStatus` without changing
customer-managed settings by default. To let the plugin reconcile the client
(`/axis-cgi/mqtt/client.cgi`) and event publication (`/axis-cgi/mqtt/event.cgi`),
enable `manage_camera_mqtt_config`, supply
`mqtt_broker_host` and set `mqtt_site_id` to match the credential's site.
See the [managed configuration example](https://github.com/carverauto/serviceradar/blob/staging/go/cmd/wasm-plugins/axis/README.md#config).
Firmware responses of HTTP 404, 405 or 501 on the MQTT endpoints produce a
non-fatal warning and allow inventory discovery to continue.

In the batch summary, compare `details.metadata.mqtt_active` with
`mqtt_connected`. An active client can still be disconnected from its broker.
Each camera descriptor also carries `metadata.event_mode` (and MQTT status when
in `mqtt_push` mode, or `event_listener` in `listen_websocket` mode) so `/cameras/:camera_source_id` displays the camera's
event-ingestion badge. A `pull_websocket` or
`listen_websocket` camera with `collect_events: false` reports `disabled`, since no events are collected for it. View incoming VAPIX and MQTT events from **Camera Events**
on `/cameras`, **Events** on `/cameras/:camera_source_id`, or the **Camera Events**,
**Axis VAPIX**, and **Axis MQTT** quick filters on `/observability/events` (see
[SRQL Cookbook: Camera inventory and camera events](./srql-cookbook.md#camera-inventory-and-camera-events)).

However an AXIS event arrives, its message ends in `(active)` or `(cleared)`
when the camera says which it is. MQTT events from earlier versions had no such
ending: change an alert rule that compares the whole message text. An active motion, analytics or input event is
stored as Low, and active tampering, video loss or hardware failure as High.
Everything else, and every cleared event, is Informational. The camera stamps an
event with the time its state last changed, so reading the same state twice
stores one event.

### Live AXIS events

`listen_websocket` needs an agent that supports it and `axis-camera` 0.8.0 or
later. With an older plugin the rule does not offer live delivery. With an older
agent, no events are collected and every camera of the rule shows a warning.

- On the first connection only active states are stored. After that every change
  is stored. After a reconnect only states that changed in the meantime are
  stored. The camera keeps no backlog, so an alarm that starts and ends while it
  is disconnected is lost.
- A lost connection is retried after 1 second, then with growing delays of up to
  a minute. After a refused login the agent waits 5 minutes, so that it does not
  lock the account.
- A camera without a connection turns its check to `WARNING`, with the reason, and
  shows **Live Events Disconnected** on `/cameras/:camera_source_id`. It does not
  affect other cameras.
- Connections count against the agent's limit of open plugin connections, and
  leave free what the assigned plugins asked for. An agent without such a limit
  keeps at most 2,048. A camera above the limit is reported as disconnected.
- A connection costs the agent a socket and some tens of kilobytes. The plugin is
  not kept running for it.
- Changing the rule, its credential or the list of matched devices reconnects the
  cameras of that rule. This repeats no events.

### AXIS radars

The `axis-camera` plugin also polls AXIS radars. A device whose product type is
`Security Radar` is inventoried as a radar: it has a Radar label, uses the live
view, stills, walls and permissions of a camera, and matches
`in:cameras sensor_kind:radar`.

1. **Account.** Create a dedicated account on the radar and store it as an
   [AXIS credential](./credentials.md#axis). Viewer is enough for live view.
   Operator also reads the full device information. AXIS requires Administrator
   for the MQTT client and event publication calls, so set up MQTT on the radar
   yourself if you do not want to store that role.
2. **Stream.** Live view needs an H.264 stream profile. ServiceRadar refuses to
   relay a profile set to H.265.
3. **Detection.** Choose the radar's profile and draw its scenarios on the radar.
   ServiceRadar does not change them. Area monitoring suits people and slow
   vehicles; road monitoring suits faster vehicles and lanes.
4. **Events.** Choose an `event_mode`:
   - `mqtt_push` delivers every alarm as it happens. The radar must be able to
     reach the broker.
   - `pull_websocket` with `collect_events: true` needs no outgoing connection
     from the radar, but only takes a short sample on each poll. It can miss an
     alarm that starts and ends between two polls.
   - `listen_websocket` with `collect_events: true` also needs no outgoing
     connection from the radar, and receives every alarm while connected.

| Event | WebSocket topic | Value |
| --- | --- | --- |
| Scenario alarm | `tnsaxis:RadarSource/MotionAlarm/Channel<X>Profile<Y>` | `active` |
| Any scenario | `tnsaxis:RadarSource/MotionAlarm/Channel<X>ProfileANY` and `.../ChannelANY` | `active` |
| Radar fault | `tns1:Device/tnsaxis:HardwareFailure/RadarFailure` | `disruption`, `reason` |

MQTT topics can use the prefixes `axis:` and `onvif:` in place of `tnsaxis:` and
`tns1:`. One alarm can arrive on all three alarm topics, and ServiceRadar stores
each of them. Select the scenario topic to count an alarm once.

With `event_topic_filters` empty, both WebSocket modes ask a radar only for
`tnsaxis:RadarSource//.` and the fault topic. A filter you set replaces that
default. The default does not apply to `mqtt_push`, which publishes every topic
unless you set a filter.

An active alarm is stored as Low and an active radar fault as High. Both are
Informational when they clear.

### Host-proxied unary gRPC (`grpc_request`)

A plugin that declares the `grpc_request` capability can call the `grpc_unary`
host function to make one unary gRPC call. The guest passes an already-serialized
request message and receives the serialized response message; the agent does not
need the service's `.proto` definition. Streaming RPCs are not supported.

The agent applies the same checks as `http_request`, before it dials:

- The destination host must be permitted by `allowed_domains` (hostnames) or
  `allowed_networks` (IP literals), and the port must be listed in
  `allowed_ports`. Otherwise the call is denied and nothing is dialed.
- Plaintext HTTP/2 (`transport: h2c`) is only allowed when the destination
  resolves to an address inside `allowed_networks`; the call is pinned to that
  address. Use `transport: tls` for anything else. TLS verifies against the same
  trust roots the agent uses for plugin HTTPS.
- The call counts against `max_open_connections` while it runs.
- The default timeout is 10 seconds and covers DNS lookup, dial, and the RPC
  together. The response message is capped at 4 MiB, or lower when the request
  sets `max_response_bytes`.
- Request metadata keys are lowercased. Pseudo-headers, `grpc-*` keys, and
  transport headers such as `content-type` and `te` are rejected. Keys ending in
  `-bin` carry base64 values.

A completed RPC, including a non-OK gRPC status, returns the status code,
message, headers, and trailers to the plugin. A connection that fails before
any gRPC status is reported as `UNAVAILABLE` (14).

```yaml
capabilities:
  - get_config
  - submit_result
  - grpc_request
permissions:
  allowed_networks:
    - 192.0.2.0/24
  allowed_ports:
    - 9200
```

Agents that support this capability advertise `grpc_request`.

## SDKs and Authoring

Plugins compile to `wasm32-wasi` and export a zero-argument entrypoint that matches the manifest. ServiceRadar publishes SDKs that provide a higher-level API over the host ABI so you do not have to work with raw host imports.

See the [SDKs & Plugin Development](./sdks.md) overview for a summary of the available SDKs, and the [developer portal](https://developer.serviceradar.cloud) for the complete authoring reference, code examples, and build instructions.

## Upload and Import Workflow

The plugin lifecycle is operator-facing and gated by an approval step:

1. Upload or import a plugin package in the admin UI.
2. The package is staged and must be approved before it can be used (some first-party updates are approved automatically; see [First-party plugin import](#first-party-plugin-import)).
3. During review, confirm the requested capabilities, permissions, and resource budget.
4. Approved packages can be assigned to agents.
5. Agents download packages only from the ServiceRadar control plane — never directly from GitHub.

**Scheduled inventory plugins are the exception to step 4.** A package that
declares `producer_schedules` and a credential profile with
`provisioning.mode: producer_schedule` (OpenText NOM today) is **not** enabled
from **Assign to Agent**. Import and approve it, then create the service-account
credential and rule under **Settings -> System -> Security -> Credentials and Rules**. The
rule's Scope Value is the agent that runs the Wasm module; saving the rule
creates the assignment. See [OpenText NOM Inventory](./opentext-nom.md).

Plugin blob upload and download tokens are transported only in explicit headers or POST bodies. Query-string bearer tokens are not supported.

### Publishing from the CLI

A developer can push a build straight to an instance with
`@carverauto/serviceradar-cli`, instead of uploading through the admin UI. The
package still lands staged and still needs an administrator's approval -- the CLI
replaces the upload step, not the review.

```
npx @carverauto/serviceradar-cli plugin init my-probe --template go
cd my-probe
tinygo build -target=wasi -no-debug -o plugin.wasm ./
npx @carverauto/serviceradar-cli plugin validate
npx @carverauto/serviceradar-cli auth login --instance https://serviceradar.example.com --scope plugin.publish
npx @carverauto/serviceradar-cli plugin publish --instance https://serviceradar.example.com
```

`plugin init` scaffolds against the language SDKs: `--template go` builds with
TinyGo against `serviceradar-sdk-go`, `--template rust` targets `wasm32-wasip1`
against `serviceradar-sdk-rust`. `plugin validate` checks `plugin.yaml` against
the same manifest contract the server enforces and makes no network calls.

First-party Go plugins and the `plugin init --template go` scaffold include a
`vendor/` tree for offline builds. Before updating dependencies, follow the
[Go SDK setup and vendoring instructions](./sdks.md#serviceradar-sdk-go)
for standalone modules or camera plugin workspaces. The Bazel plugin build
and CI workflows use the same `GOPRIVATE` and `GONOSUMDB` settings.

Publishing does three calls: it stages the package, requests a short-lived
storage token, then uploads the `plugin.wasm` bytes with that token. Track the
result with `plugin status --id <package-id>`, which reports the approval state
and, once approved, the capabilities that were actually granted -- an
administrator can approve a narrower set than the manifest requested.

With `allow_unsigned_uploads` enabled by default, publishers can upload
unsigned Wasm. The server still needs a [token signing secret](#token-signing-secret).
During staged review, administrators compare requested and approved capabilities.

**Token scope.** `auth login --scope plugin.publish` mints a token that can reach
the plugin publish endpoints and nothing else; a token minted for
`dashboard.publish` is refused there, and vice versa. Request both with
`--scope "dashboard.publish plugin.publish"` if you publish both kinds of
package. The scope only makes an operation *requestable* -- the account still
needs the `plugins.stage` permission, and an operator controls which scopes the
CLI may request at all in Settings -> CLI auth policy.

Assigned health-result plugins, including first-party plugins such as UniFi and AlienVault OTX, appear in `/services` with a stable `plugin` service identity. When an assignment is created, the control plane seeds a pending service row; the next agent-reported plugin result updates that row with the plugin status and summary.

Core assigns the service name per plugin assignment on an agent. The
earliest-created enabled assignment keeps the package name; later coexisting
assignments use `<package name>#<assignment_id>`. Once a suffixed name appears
in state or history, that assignment keeps it even if the primary assignment is
disabled or deleted. Existing rows and history are not migrated.

Placeholders use the same naming rule as ingested results. Core remaps results
using host-stamped assignment provenance, including results from older agents
that report the bare package name. A naming lookup failure retries ingestion
without storing an unresolved result and skips placeholder creation. Results
without provenance, or whose assignment no longer resolves, retain their
reported name; assignment eligibility still governs their current state.

The plugin fleet view selects evidence belonging to the assignment and only
falls back to legacy evidence with no assignment identity. A late result from
a different assignment can remain in history without replacing or deactivating
the assignment that owns the current service state.

### Authenticated partition binding and legacy recovery

An operator selects an **agent**, not a partition. Before an assignment is saved,
ServiceRadar displays the agent's **Authenticated partition** when a live mTLS
control session can prove it. The server derives the assignment partition from
that session again when it writes the assignment. Do not expect a partition
drop-down or attempt to add `partition_id` to an API request: an operator-supplied
value is never authority to route a plugin into an edge partition.

If the agent is offline, enrolled in more than one currently-live partition, or
its control-session identity cannot be verified, the assignment fails closed.
Bring the intended agent online and resolve the identity condition before trying
again. A displayed partition is informational; it is checked again on save so a
reconnect between viewing the form and confirming it cannot redirect the work.

Older deployments may contain a disabled assignment marked **Unbound legacy
assignment -- reapproval required**. This is expected after the partition-binding
migration: ServiceRadar intentionally did not infer an old assignment's partition
from current inventory metadata.

Recovery is per assignment, from the package page's assignment list: an unbound
legacy row carries its own recovery action. A successfully reapproved or
reconciled historical row keeps only its safe completion state in package
detail. Treat recovery as a reviewed, one-row-at-a-time action, not a bulk repair
tool: there is no bulk enable action and no `default` partition assumption.

1. Open the package, confirm the target agent is connected, and verify the
   package is still approved.
2. For a manually owned assignment, use **Reapprove** and explicitly confirm the
   replacement. ServiceRadar creates a new, partition-bound assignment and leaves
   the historical row disabled for audit.
3. For a policy- or credential-rule-owned assignment, use **Reconcile policy**.
   Do not manually clone its old configuration. Reconciliation re-evaluates the
   currently enabled owner, target scope, package, schema, and live agent
   identity before it can materialize a new assignment. The status refreshes while
   it is queued or running and then shows a safe terminal outcome; refresh the
   package detail if the browser session ends before it completes.
4. Wait for the agent's next plugin result, then verify the restored service in
   `/services` and the assignment detail view.

Manual recovery requires plugin-assignment permission. Policy recovery requires
current authority for its owning source; credential-rule recovery also requires
credential-management permission. If that credential permission is absent, the
reconciliation action is disabled and rejects a direct browser submission with
the same missing-permission explanation. The control plane rechecks all
authority before executing, so browser state never grants access by itself. The
recovery UI shows only a safe state: `Reapproved` for a completed manual row, or
a normalized policy state and replacement count for a policy row. Raw recovery
audits and durable recovery requests remain internal; the UI does not show
request parameters, principals, owner metadata, replacement IDs, secret values,
tokens, or private material. Do not re-enable unbound rows with direct database
updates.
Do not alter or delete them through raw database access; use the audited recovery
actions so the historical row remains available for investigation.

### Assignments whose owner went away

Disabling or deleting a credential rule or plugin target policy, or narrowing
its scope, disables the assignments it materialized for the agents it no longer
covers, in the same save. Each disabled assignment records the reason
(`owner_disabled`, `owner_deleted` or `owner_scope_narrowed`), the operator and
the time; enabling the assignment again clears them. A target policy whose
inputs resolve no rows retracts nothing.

For a consolidated assignment, each bound rule is an owner. If any owner
stops covering the agent, the whole assignment is disabled. The next
reconciliation rebuilds it from the remaining eligible rules, if any.

Assignments orphaned before this behavior existed are not disabled
automatically. Operators with `settings.plugins.manage` see them in a **Needs
attention** panel on the Plugins index, with the owner and its state, and can
**Retract** one or **Retract all**. Each is disabled with the reason
`orphaned_owner_cleanup`; a row whose owner covers it again by then is left
unchanged.

Revoking a plugin package disables all of its assignments in the same save, the
ones a credential rule or target policy owns included, with the reason
`package_revoked`. If one of them cannot be disabled, the package stays
approved.

### First-party plugin import

ServiceRadar ships first-party Wasm plugins as signed artifacts published by release automation. The Plugins UI can sync a first-party plugin index, verify the referenced signed bundle, mirror the Wasm payload into ServiceRadar-managed plugin storage, and stage the package for normal capability review. Imported first-party packages are not assignable until they are approved.

A new version of a first-party plugin is approved automatically, and audited as an automatic approval, when every one of these holds:

- it was imported from the built-in first-party repository (third-party repositories and uploads never qualify);
- its signature verified;
- the plugin already has an approved version (a plugin's first version always needs an operator);
- it requests no capability, allowed domain, network or port, or resource budget beyond the grant of the plugin's latest approved version. Coverage is compared literally, so a wildcard or CIDR that would contain the new value still counts as a widening.

The automatic approval grants exactly what the new version requests. Any other package stays staged, and the reason (including which fields widened) is recorded on the package. Set the Helm value `webNg.firstPartyPluginImport.autoApproveWithinGrant` to `false` to require a manual decision for every import.

Approval itself never rewrites an assignment. A manual assignment or target policy whose update policy is `track_latest_approved` (the default for first-party packages) targets the newest approved stable version of its plugin through a health-gated rollout subject to [host compatibility](#host-compatibility-in-mixed-fleets). A pinned owner stays on its version. The plugin's page shows the update policy of every assignment and why one is not updating; **Pin** and **Enable auto-update** change it for a manual assignment, or for the whole target policy that owns the assignment. Assignments of a credential rule always follow the latest approved version. Upgrading an owner to the newest approved version keeps its update policy; moving it to any other version pins it. A new version is rolled back only for a health problem the previous version did not already have, so a plugin that was failing before the update (for example one nobody configured) still updates. The rollout reconcile runs every 30 seconds, so an owner that is already behind can start a rollout on the next pass. Set the Helm value `core.wasmPluginAutomaticRollouts` to `false` to keep tracking owners on their current version until an operator starts a rollout.

### Third-party plugin repositories

The Plugins UI imports from a **plugin repository**: a record naming a GitHub
repository, the release asset holding its plugin index, and the ed25519 key its
bundles must verify against. The built-in `carverauto/serviceradar` source is
seeded as one of these records; it can be disabled but not edited or removed.

Adding a repository requires the `plugins.repositories.manage` permission, which
is separate from `plugins.stage` on purpose: staging imports from a source the
platform already trusts, while adding a repository decides *which sources are
trusted*. Every add, edit, enable, disable and removal is written to the audit
log with the actor, the repository URL and its signing key id.

#### What a repository must publish

A release carries:

- the plugin index asset (default `serviceradar-wasm-plugin-index.json`), whose
  entries name each plugin's id, version, `bundle_url`, `bundle_digest` and
  `upload_signature_url`;
- the bundle zip for each entry;
- an ed25519 upload-signature document per bundle.

Bundles are signed with `build/wasm_plugins/upload_signature_tool.go`, a
dependency-free Go binary that cross-compiles to macOS, Windows and Linux and
reads its key from an environment variable or a file. **Cosign is not required**
for a third-party repository. Cosign applies only to the first-party OCI artifact
path. ServiceRadar verifies those artifacts against the release public key it ships
with and does not contact the public Sigstore services, so the import works on an
installation with no internet access beyond the artifact registry.

A first-party signature also carries its transparency-log receipt: proof that the
signature was recorded in ServiceRadar's Rekor transparency log. ServiceRadar checks the receipt
offline against the Rekor keys shipped in the web-ng image, never by contacting the
log, so an installation does not depend on reaching it. ServiceRadar requires it for
every first-party artifact except those published before receipts were introduced,
whose digests ServiceRadar lists explicitly. Each imported package records the
outcome in its verification metadata as `transparency_receipt`: `verified`, with
the log index and integration time, or `absent_allowlisted` for such an older
artifact. An artifact without a valid receipt that is not on that list is
rejected.

The repository record stores the matching `key_id` and base64 public key, and a
bundle is verified against *that repository's* key -- so a bundle signed by one
publisher cannot be imported through another's catalog. A repository cannot be
saved without a key: a source with no trust anchor could never import anything,
so the failure belongs where a human can fix it.

#### Private repositories

Attach a GitHub personal access token to the repository. A fine-grained token
with read-only Contents access to that one repository is enough. The token is
stored encrypted in the credential store, is never returned by any read of the
repository, and never appears in an audit record -- the UI shows only whether one
is attached.

See [repository credentials](./credentials.md#repository-credentials) for when
you also need `settings.credentials.manage`. If you submit a token without
that permission, the page saves neither the token nor the other edits.

Leave the token field blank to keep the current token. Repository managers
can use **Remove stored token** without credential management permission.
Removing or replacing a token disables rotation of the previous credential
unless another record or a live broker grant still uses it. The inventory
shows the credential as disabled when rotation stops. This does not revoke
the token at GitHub.

Two behaviours worth knowing:

- GitHub answers **404, not 403**, for a private repository a token cannot see.
  A missing or expired token therefore looks identical to a missing release, so
  the error messages name both possibilities.
- Private release assets download through the API endpoint, which redirects to a
  short-lived pre-signed URL. ServiceRadar does not forward the token to that
  redirect target: the pre-signed URL carries its own authorization, and sending
  the token would disclose it to a host that has no need for it.

#### Sync

Each enabled repository syncs independently. One unreachable source -- an expired
token, a repository that moved -- does not stop the others from importing; its
error is recorded on the repository row and written to the audit log at high
severity.

Background sync runs hourly, and once at startup when the deployed release tag
has not been synced yet. For the built-in Wasm repository, background sync
skips GitHub only if the last run succeeded for the exact deployed tag,
recorded a complete, nonempty list of packages with bundle digests, and no
entry needs importing now. A fallback scan cannot qualify for this skip.

Native add-on sync skips GitHub for the built-in repository when the deployed
release tag was imported cleanly and every package is still present. It
also re-runs while a package from that release is still awaiting the automatic
approval it qualifies for. A failed background sync retries twice, after 2 and
then 10 minutes. If the final attempt also fails, the next hourly sync is still
scheduled.

The following release-tag and retry rules cover Wasm repositories and the
primary native add-on catalog. See [additional trusted catalogs](./native-addons.md#additional-trusted-catalogs)
for other native sources.

Background catalog sync prefers the deployed release tag. If GitHub returns 404
for that tag, it falls back to recent releases and can import packages from those
releases. Without a configured tag, it also scans recent releases. If you
select a specific tag in the Plugins UI and that release is missing, the
import reports an error and imports nothing.

In the Wasm catalog, **All releases** groups recent releases into one row per
plugin ID and version. **Import All** uses the pending entries shown when you
start the import. If a release index becomes unavailable during the scan, the
summary counts the missing requested entries as failures.

Scheduled sync and **Import All** keep reviewed packages and staged packages
from other repositories when the same ID and version have different contents.
To replace a staged package from another repository, select the release and
choose **Import** on its row. When the same repository republishes identical
Wasm and bundle bytes, an import updates the release details without changing
the review decision, even if the OCI manifest digest changed.

A recent-release scan, used by the Wasm plugin and native add-on catalogs,
skips draft releases. A draft is mutable and its assets never resolve. The scan
also reads one release at a time, so a release whose index cannot be loaded
does not hide the others: the catalog lists the remaining releases and shows a
warning naming each failed release and its index asset. The scan reports an
error only when every release that publishes the index failed.

For both Wasm and native add-on background sync, a release that exists but lacks
the required index asset does not trigger fallback. Missing catalogs (including
a 404 from the fallback feed) and missing index assets do not trigger Oban retries:
unless another repository has a retryable failure, the job completes and automatic
sync tries again on its normal schedule (hourly by default). Other discovery
failures, including a GitHub API rate limit, HTTP 401, HTTP 5xx, and
invalid settings, still fail the job for retry. A rate limit is HTTP 429, or
HTTP 403 with `x-ratelimit-remaining: 0` or `retry-after`. The recorded error
names a numeric `retry-after` wait when GitHub sends one, and otherwise the
hourly reset when `x-ratelimit-reset` is present. It mentions attaching a
token only when none is configured, and only as a way to raise the limit.
HTTP 401, and HTTP 403 without those headers, still ask for credentials.
GitHub's private-repository 404 also follows the missing-catalog policy; check
repository access when it occurs.

A completed job therefore does not prove that packages were imported. Inspect the
Wasm repository's recorded sync error; permanent native add-on discovery failures
are reported in error-level logs.

### GitHub imports and verification

For GitHub imports, the control plane fetches `plugin.yaml`, `plugin.wasm`, and
an optional config schema. It records GitHub's commit verification. For catalog
imports, it checks the bundle signature against the selected repository's
current signing key. Disabling the repository blocks imports even from an
already open catalog page.

The package creation API ignores `gpg_key_id`, `gpg_verified_at`,
`verification_status`, and `verification_error` supplied by clients. The review
page shows **Verified** only for GitHub or first-party packages with a
verification timestamp. Direct uploads show **Not verified**, even if the
admin API returns legacy GPG fields.

Uploading identical Wasm preserves verification. Uploading different bytes to
a staged GitHub or first-party package clears verification and sets
`verification_status` to `replaced_by_upload`. If the Wasm, its release bundle
or its verification changes while you review a package, the page asks you to
review it again before approval and keeps the values you submitted.

Uploading the original bytes again does not restore verification. While the
package is staged, choose **Import** on its catalog row or import the GitHub
reference again from the Plugins page. Scheduled sync and **Import All** keep
the replacement and exclude it from pending imports, even when another
release or repository offers the same plugin ID and version.

## Deployment and Storage Configuration

Wasm packages are served by the web-ng API and stored in the NATS JetStream object store. Plugin blob authorization is token-gated, with bearer tokens carried in request headers or POST bodies rather than embedded in request URLs.

### Token signing secret

Configure web-ng, core and the agent gateway with the same nonblank
`PLUGIN_STORAGE_SIGNING_SECRET`, directly or via
`PLUGIN_STORAGE_SIGNING_SECRET_FILE`. This secret signs tokens for plugins,
native add-ons and agent artifacts. A service missing the secret cannot issue
or accept these tokens. It logs a startup warning (on the gateway, only when
edge listeners are enabled).

Without the secret, web-ng hides the package upload and download links.
Requests to the package `upload-url` and `download-url` endpoints return
HTTP 503 with `signing_secret_not_configured`.

### Package storage

web-ng stores every plugin blob in the JetStream object store, so NATS
JetStream must be available to web-ng. `PLUGIN_STORAGE_BACKEND` accepts
`filesystem` (the default) and `jetstream`, and both select the JetStream
object store. `PLUGIN_STORAGE_PATH` does not place blobs on a filesystem, and
a volume mounted at that path in the `web-ng` container holds no plugin blobs.
Back up the JetStream data with normal platform operations.

For core plugin blob delivery, set:

- `PLUGIN_STORAGE_PUBLIC_URL` — base URL for web-ng (your deployment's web-ng endpoint)
- `AGENT_PLUGIN_STORAGE_PUBLIC_URL` — optional agent-facing override minted into agent download URLs ahead of `PLUGIN_STORAGE_PUBLIC_URL`; use it when agents reach artifacts through a different address (for example the in-cluster gateway service when the load balancer has no hairpin NAT)
- `PLUGIN_STORAGE_DOWNLOAD_TTL_SECONDS` — default `86400`

Agents receive a plain plugin blob endpoint plus a separate short-lived token, so plugin config never contains a tokenized URL.

### JetStream object store settings

- `PLUGIN_STORAGE_BUCKET=serviceradar_plugins`
- `PLUGIN_STORAGE_JS_MAX_BUCKET_BYTES` (default `2147483648`, 2 GiB)
- `PLUGIN_STORAGE_JS_MAX_CHUNK_BYTES`
- `PLUGIN_STORAGE_JS_REPLICAS`
- `PLUGIN_STORAGE_JS_STORAGE` (`file` or `memory`)
- `PLUGIN_STORAGE_JS_TTL_SECONDS`

Allow space for both versions during a replacement. If JetStream refuses the
write, the API returns HTTP 503 with `storage_unavailable`. The previous blob
remains readable until JetStream stores the new blob and its metadata.

The bucket is discard-new: once it reaches `PLUGIN_STORAGE_JS_MAX_BUCKET_BYTES` it refuses new uploads instead of evicting plugin blobs. An unset or blank value uses the default; a non-positive or non-integer value fails boot. web-ng applies the cap to an existing unlimited bucket on first use only when the stored bytes fit strictly below it. Otherwise the bucket's `max_bytes` is left unchanged and the configured, stored and current values are logged; reads and writes of the existing bucket keep working. Raise the value before the next start to converge such a bucket.

### GitHub access and verification policy

- `GITHUB_TOKEN` or `GH_TOKEN` for private repos
- `PLUGIN_REQUIRE_GPG_FOR_GITHUB=true` requires a verified commit from a trusted
  signer at import and approval. A GitHub package that loses verification
  [after an upload](#github-imports-and-verification) cannot be approved.
- `PLUGIN_ALLOW_UNSIGNED_UPLOADS=false` to require signatures for uploads

### AlienVault OTX Threat Intel

ServiceRadar ships a first-party `alienvault-otx-threat-intel` Wasm plugin for edge-side OTX collection. Use **Settings -> System -> Security -> Threat Intel** to assign the approved package to an agent, set the OTX base URL, page size, timeout, and a secret reference for the API key. The key is used by the plugin through the normal secret-ref flow and is not displayed back in the UI. The edge plugin needs outbound HTTPS egress to the configured OTX host, normally `otx.alienvault.com:443`.

The collector emits each accepted OTX page immediately as a separate plugin-result chunk. Submission waits for admission to the agent's bounded result queue before the plugin advances, while the gateway can forward admitted chunks as the Wasm invocation fetches later pages. The collector therefore does not assemble the full subscribed corpus in memory or silently drop a page under queue pressure. Core upserts each accepted page in transactional batches and advances the edge cursor only after persistence succeeds; a failed batch leaves the contiguous cursor safe for an idempotent retry.

Page size, pages per invocation, request timeout, retry attempts, the pull-wide attempt and wall-time budgets, and the host payload admission limit remain enforced. If a run reaches one of those bounds, core persists the continuation page and effective page size; the next scheduled invocation resumes there. Core-worker collection also queues the provider continuation instead of restarting at page one, then stores a completion high-water with a two-day overlap for the next root sync. Retrospective NetFlow matching walks the imported corpus with an internal UUID keyset batch and stores progress on the retrohunt run.

There is no separate `Max IOCs` completeness cap. Legacy `max_iocs`, `max_indicators`, and `otx_max_indicators` values are accepted and ignored. Assignment edits preserve unrelated configuration while removing the obsolete keys. The legacy database column remains inert for rollback compatibility during this release window and can be removed by a later cleanup migration after older supported releases no longer read it.

Core-hosted OTX sync polls from the control plane when **Settings -> System -> Security -> Threat Intel** has OTX enabled, **Execution Mode** set to **Core Worker**, and a **Core OTX credential** selected. Create or rotate an **AlienVault OTX (core)** API token in **Settings -> System -> Security -> Credentials and Rules**. The singleton feed supplies the scope; this core-owned descriptor does not provision device-query rules or edge assignments. The saved reference has a restrictive foreign key, appears in credential usage with a link back to Threat Intel settings, and prevents deletion while selected.

Upgrades move a previously saved OTX key into the canonical CNPG credential inventory without key re-entry. The migration copies encrypted scalar material inside CNPG and clears the legacy settings copy; it never prints or decrypts the key. The worker resolves its token through a persisted, audited broker grant restricted to GET requests to `otx.alienvault.com:443`. OTX API-key environment and file secrets are no longer consumed. The core endpoint is `https://otx.alienvault.com`; runtime settings can tune page size, timeout, retries, backoff, partition and the initial modified-since cursor without carrying authentication.

The NetFlow security scheduler keeps one sync chain on the configured interval, which is at least one hour. **Edge Plugin** mode leaves the core worker off. Use **Sync Now** and verify Sync Health shows a new successful run. **Sync Now** says the sync is already queued when a job is waiting. Sync Health shows the last attempt, last success, last failure, counts, and the `modified_since` cursor. A **Stale** badge means there has been no successful sync, or the last success is older than twice the longer of the configured interval and one day. A failed fetch records only the error kind and keeps the last success, counts, and cursor.

When raw payload archival is enabled in Threat Intel settings, core stores decoded OTX page payload snapshots in NATS Object Store. Archival is optional; if NATS Object Store is unavailable, normalized indicator ingest continues and the archive failure is logged. The core defaults are:

- `SERVICERADAR_OTX_RAW_BUCKET=serviceradar_threat_intel`
- `SERVICERADAR_OTX_RAW_TTL_SECONDS=0`
- `SERVICERADAR_OTX_RAW_MAX_BUCKET_BYTES` (default `1073741824`, 1 GiB; same discard-new reconcile rule as the plugin bucket)
- `SERVICERADAR_OTX_RAW_MAX_CHUNK_BYTES`
- `SERVICERADAR_OTX_RAW_REPLICAS=1`
- `SERVICERADAR_OTX_RAW_STORAGE=file`

## Operational Tips

- Keep per-agent engine limits conservative and override down in assignments if needed.
- Use the **Settings -> Agent capacity** view to confirm headroom before assignments.
- Store plugin source details in the manifest `source` section for auditability.
- Review `signal_schemas` for plugins that emit events or logs; missing contracts
  force the UI back to generic JSON rendering.
- Plugin result payloads should use canonical statuses `OK`, `WARNING`, `CRITICAL`, or `UNKNOWN`. The agent maps common failure aliases (`failed`, `fail`, `error`) to `CRITICAL` so a failed execution is visible as unhealthy.
