## Context

ServiceRadar's gNMI control plane currently compiles fleet-wide `GnmiProfile` records (`elixir/serviceradar_core/lib/serviceradar/gnmi/gnmi_profile.ex`) into `platform.gnmi_target_assignments` rows and `serviceradar.gnmi.desired_target.v1` JSON documents in the `serviceradar-gnmi-desired` NATS JetStream KV bucket. `rust/gnmi-collector/src/desired.rs` watches that bucket, enforces 128-block fenced leases, redeems scoped `CredentialBrokerGrant` references into RAM, and reconciles streams whenever `stream_config_eq/2` detects a change in `endpoint`, `enabled`, `tls`, or `profile` (`subscriptions`, `metric_mappings`).

Three operational gaps remain:
1. Operators cannot turn on gNMI collection for a single device (for example `switch-core-01` at `192.0.2.10`) without authoring a fleet `GnmiProfile` targeting it.
2. Operators cannot pause, adjust intervals, or add device-specific YANG subscriptions (optics/DOM, BGP, QoS, system CPU/memory) on one device without editing a shared fleet profile.
3. Device Details -> **Interfaces** already shows gNMI interfaces (`interface_uid` formatted as `gnmi:<if_name>`) and SNMP-style selection helpers (`ServiceRadarWebNGWeb.InterfaceLive.MetricsQuery`), but `DesiredStateCompiler` never reads `InterfaceSettings`, so toggling an interface or choosing counters only affects UI charting rather than what the collector subscribes to.

## Goals / Non-Goals

- Goals:
  - Enable standalone ad-hoc gNMI collection and layered per-device overrides via `GnmiDeviceOverride` and the shared `ServiceRadar.Gnmi.DeviceCollection` API-first domain service.
  - Achieve 1-to-1 UX parity with SNMP per-interface controls (per-interface toggle, bulk enable/disable, counter selection, Interface detail view) backed by `InterfaceSettings` and reflected in compiled gNMI subscriptions and `metric_mappings`.
  - Provide deterministic 3-layer compiler precedence (`GnmiProfile` -> `GnmiDeviceOverride` -> `InterfaceSettings`) and sub-few-second single-device incremental KV reconciliation.
  - Keep `rust/gnmi-collector` and `serviceradar.gnmi.desired_target.v1` completely unchanged.
  - Enforce unified `network_credential_secrets` custody, `CredentialUsage` / guarded deletion, RBAC, `NarrowScopes`, and OCSF `1008` audit logging across both API and LiveView.
  - Improve `/settings/networks/gnmi` Compiled Target Assignments readability with device hostname and Device Details links.
- Non-Goals:
  - Modifying the `rust/gnmi-collector` binary, protobufs, or `serviceradar.gnmi.desired_target.v1` wire format.
  - Adding consumer-local credential columns or allowing raw passwords/keys on any API endpoint.
  - Supporting direct collector-to-database writes (all telemetry stays JetStream-first).
  - Replacing fleet-wide `GnmiProfile` authoring or SRQL target queries.
  - Changing SNMP or sysmon polling behavior or `interface_settings` rows belonging to those sources.

## Decisions

### 1. Data model: `GnmiDeviceOverride` (`platform.gnmi_device_overrides`)

Add an Ash resource `ServiceRadar.Gnmi.GnmiDeviceOverride` in domain `ServiceRadar.Gnmi`, keyed uniquely by `device_uid`:

| Attribute | Type | Notes |
| --- | --- | --- |
| `id` | `uuid_v7` | Primary key |
| `device_uid` | `string` (not null, unique) | Target device UID |
| `mode` | `:atom` (`:override \| :standalone`) | Derived/stored intent; `:standalone` enables without a matching profile, `:override` layers on a profile |
| `enabled` | `boolean` (default `true`) | `false` pauses collection on this device without editing any fleet profile |
| `preset` | `:atom` (nullable) | Optional preset override (`:standard_interface`, `:spectrum_x_roce`, `:arista_sonic_optics`, `:custom`) |
| `pool_id` | `string` (nullable) | Optional collector pool override; required if no profile matches (defaulted from probe/candidate/known pool) |
| `partition_id` | `string` (nullable) | Optional partition override |
| `port` | `integer` (nullable, `1..65535`) | Optional port override (pre-filled from passive candidate / probe / `6030`) |
| `connection_mode` | `:atom` (nullable) | `:dial_in \| :dial_out_grpctunnel` |
| `tls_mode` | `:atom` (nullable) | `:verified_tls \| :mtls \| :skip_verify` |
| `require_alpn_h2` | `boolean` (nullable) | Optional ALPN override |
| `ca_pem_ref` | `string` (nullable) | Optional trust-root reference override |
| `server_name_override` | `string` (nullable) | Optional TLS SNI override |
| `sample_interval_seconds` | `integer` (nullable, `1..3600`) | Overrides profile/preset `SAMPLE` interval |
| `heartbeat_interval_seconds` | `integer` (nullable, `1..86400`) | Overrides profile/preset heartbeat interval |
| `max_in_flight` | `integer` (nullable, `1..256`) | Optional concurrency override |
| `extra_subscriptions` | `{:array, :map}` (default `[]`) | Additive subscriptions merged onto effective list (deduplicated by normalized `path` + `mode`) |
| `extra_metric_mappings` | `{:array, :map}` (default `[]`) | Additive metric/event mappings merged onto effective list (deduplicated by `gnmi_path_pattern`) |
| `interface_scope_mode` | `:atom` (`:all \| :selected`, default `:all`) | `:all` preserves wildcard interface paths; `:selected` emits keyed paths for enabled interfaces only |
| `credential_secret_id` | `uuid` (nullable, FK `:restrict`) | Optional direct binding to `platform.network_credential_secrets` |
| `credential_rule_id` | `uuid` (nullable, FK `:restrict`) | Optional direct binding to `platform.network_credential_rules` |
| `revision` | `integer` (default `1`, min `1`) | Monotonically incremented on update |
| `inserted_at`, `updated_at` | timestamps | Audit metadata |

Alternatives considered:
- Creating a synthetic single-device `GnmiProfile` with `uid:"..."` target query: rejected because it pollutes fleet profile lists, breaks clear inheritance display ("From profile: `<name>`"), and loses clean revert semantics.
- Storing overrides in `devices.metadata` JSONB: rejected because Ash policies, `on_delete: :restrict` credential FKs, `CredentialUsage` queries, and revisions require a typed Ash resource.

### 2. `GnmiTargetAssignment` support for standalone overrides

In `elixir/serviceradar_core/lib/serviceradar/gnmi/gnmi_target_assignment.ex`:
- Make `profile_id` nullable (`allow_nil? true`).
- Add nullable `override_id` (`uuid`, FK to `platform.gnmi_device_overrides`, `on_delete: :nilify` or handled during incremental reconcile so deleting an override retires or falls back cleanly before removal).
- Add a database check constraint `gnmi_target_assignments_source_present` requiring `profile_id IS NOT NULL OR override_id IS NOT NULL`.
- In `build_desired_payload/4`, keep `serviceradar.gnmi.desired_target.v1` unchanged:
  - When a `GnmiProfile` is matched, `"profile"."profile_id"` is `to_string(profile.id)` and `"profile"."name"` is `profile.name`.
  - When standalone (`profile == nil`), `"profile"."profile_id"` is `"override:#{override.id}"` and `"profile"."name"` is `"device-override:#{device_uid}"`.
  - `rust/gnmi-collector/src/desired.rs` treats both `profile_id` and `name` as optional opaque strings, so zero Rust changes are needed.

### 3. `InterfaceSettings` explicit gNMI source tracking

Currently `InterfaceSettings` (`platform.interface_settings`) tracks `metrics_enabled` and `metrics_selected` and passes `metric_source: :gnmi` only via Ash changeset context (`SyncSnmpInterfaceConfig`, `NormalizeInterfaceMetricsConfig`).
- Add optional `metric_source` (`:atom`, constraints `one_of: [:snmp, :sysmon, :gnmi]`, nullable for backward compatibility with legacy SNMP/sysmon rows).
- Per-interface gNMI writes set `metric_source: :gnmi` and store canonical gNMI counter/field keys (`in_octets`, `out_octets`, `in_errors`, `out_errors`, `in_discards`, `out_discards`, `fcs_errors`, `mtu`, `oper_status`) mapped cleanly to/from `gnmi.interface.*` metric names in `MetricsQuery`.
- The compiler selects gNMI interface settings where `metric_source == :gnmi` OR `interface_uid` starts with `"gnmi:"` (without touching SNMP or sysmon rows).
- Mapping from `interface_uid` to OpenConfig interface key: strip only the single leading `"gnmi:"` prefix via `String.trim_leading/2` (using `binary_part` or single-prefix strip so a literal interface name containing `"gnmi:"` is preserved verbatim), never trimming whitespace or rewriting slashes (e.g., `"gnmi:Ethernet1/1"` -> `"Ethernet1/1"`).

### 4. Deterministic 3-layer merge precedence in `DesiredStateCompiler`

For a device `d`, compilation computes the effective config in this exact order:

1. **Base (`GnmiProfile`, optional)**: highest-priority enabled `GnmiProfile` whose `target_query` matches `d` (lowest `priority`, then earliest `inserted_at`).
2. **Override (`GnmiDeviceOverride`, optional)**:
   - If neither profile nor override exists: device is not compiled (retire any stale KV key/assignment).
   - If override exists and `override.enabled == false`: emit no active collection (retire KV key or publish `enabled: false` and mark assignment `:disabled` with `override_id` retained so UI clearly shows "Paused by device override"). Publishing `enabled: false` or deleting the KV key cleanly tears down the stream on `rust/gnmi-collector`; deleting the KV key aligns with existing profile-disable retirement in `DesiredStateCompiler`.
   - Non-nil transport/interval fields on override (`pool_id`, `partition_id`, `port`, `connection_mode`, `tls_mode`, `require_alpn_h2`, `ca_pem_ref`, `server_name_override`, `max_in_flight`, `sample_interval_seconds`, `heartbeat_interval_seconds`) replace the profile values.
   - If `override.preset` is set, base subscriptions and `metric_mappings` come from that preset instead of the profile's list; otherwise they start from the profile's list (or preset defaults if empty).
   - Sample and heartbeat intervals on override rewrite `sample_interval_ns` and `heartbeat_interval_ns` on matching `SAMPLE` / `ON_CHANGE` subscriptions (preserving `0` for `ON_CHANGE` `sample_interval_ns`).
   - `extra_subscriptions` are appended and deduplicated by `{path, mode}` (override wins on interval conflict); `extra_metric_mappings` are appended and deduplicated by `gnmi_path_pattern`.
   - Credential resolution order: `override.credential_secret_id` -> `override.credential_rule_id` -> `profile.credential_secret_id` -> `profile.credential_rule_id` -> scoped `NetworkCredentialRule` matching (`:device` -> `:pool` -> `:partition`).
   - Effective `revision`: `max(profile_revision, 0) + override_revision` (or a monotonic composite revision derived from `max(existing_assignment.revision, 0) + 1` whenever stream config changes) so `rust/gnmi-collector` always observes a strictly newer KV revision on edits.
3. **Interface scoping (`interface_scope_mode` + `InterfaceSettings`)**:
   - When `interface_scope_mode == :all` (default): leave wildcard `/interfaces/interface[name=*]/state/counters`, `/interfaces/interface[name=*]/state/oper-status`, and any `/interfaces/interface[name=*]/state/mtu` subscriptions untouched.
   - When `interface_scope_mode == :selected`:
     - Collect all gNMI `InterfaceSettings` rows for `d` with `metrics_enabled == true` and at least one selected counter.
     - Replace wildcard `/interfaces/interface[name=*]/state/*` subscriptions with keyed subscriptions per enabled interface name:
       - `/interfaces/interface[name=<if_name>]/state/counters` (`SAMPLE`) when any counter in `{in_octets, out_octets, in_errors, out_errors, in_discards, out_discards, fcs_errors}` is selected on that interface.
       - `/interfaces/interface[name=<if_name>]/state/mtu` (`SAMPLE`) when `mtu` is selected on that interface.
       - `/interfaces/interface[name=<if_name>]/state/oper-status` (`ON_CHANGE`) when `oper_status` is selected on that interface.
     - Filter interface-scoped `metric_mappings` to the union of selected counters across enabled interfaces so unused counter mappings are dropped while non-interface subscriptions (QoS, optics, BGP, WJH, extra YANG paths) remain intact.
     - If `interface_scope_mode == :selected` and zero interfaces are enabled, omit interface subscriptions entirely (if no other subscriptions remain, treat as paused/empty-subscription state with clear status rather than emitting an invalid wildcard).
   - Automatic transition to `:selected`: when an operator explicitly disables an interface or selects specific counters via the per-interface/bulk API or UI while `interface_scope_mode` is `:all`, the domain service creates/updates the `GnmiDeviceOverride` with `interface_scope_mode: :selected`, seeding existing discovered gNMI interfaces' enabled flags so disabling one interface does not unexpectedly silence every other interface.
   - Reverting `interface_scope_mode` back to `:all` (or deleting the override) restores wildcard subscriptions immediately.

### 5. Immediate targeted incremental reconcile

Add `DesiredStateCompiler.reconcile_device(device_uid, opts \\ [])` and `DesiredStateSync.reconcile_device(device_uid)`:
- Loads only enabled `GnmiProfile`s matching `device_uid` (reusing `SRQLDeviceMatcher`), `GnmiDeviceOverride` for `device_uid`, gNMI `InterfaceSettings` for `device_uid`, and existing `GnmiTargetAssignment` rows for `device_uid`.
- Computes the single target entry (if active), upserts `GnmiTargetAssignment`, publishes `$KV.serviceradar-gnmi-desired.pool.<pool_id>.target.<b64url(device_uid)>`, and updates `pool.<pool_id>.meta` only when pool membership changed.
- Deletes any prior KV key and disables any prior `GnmiTargetAssignment` for `device_uid` in a different `pool_id` (or the same pool if now paused/unmatched).
- Invoked immediately after every device override or interface gNMI mutation via `DesiredStateSync.reconcile_device/1` (synchronous best-effort publish from `DeviceCollection` with async fallback if `DesiredStateSync` is handling another task, returning sync status in the HTTP response without blocking on a full fleet compile).
- Note: a bulk interface update (`POST .../interfaces/gnmi/bulk`) writes all rows first and calls `reconcile_device/1` exactly once (mirroring `InterfaceData.persist_metrics_rows/4` SNMP batching).

### 6. API-first contract, RBAC, NarrowScopes, and audit

All HTTP endpoints and LiveViews call `ServiceRadarWebNG.Gnmi.DeviceCollection`. Core owns persistence, merge logic, and compilation (`ServiceRadar.Gnmi.GnmiDeviceOverride`, `ServiceRadar.Gnmi.DesiredStateCompiler`, `ServiceRadar.Gnmi.CapabilitySuggestions`), while `web-ng` owns scope authorization, view shaping, and audit calls in one shared boundary.

Routes (under `/api`, matching existing `DeviceSNMPController` / `DeviceClassificationController` paths):
- `GET /api/devices/:uid/gnmi/collection`
  - Permissions: `devices.view` or `settings.networks.manage`
  - Response: `{data: {device_uid, hostname, matched_profile, override, effective_config, interface_scope_mode, interfaces, capabilities, capability_suggestions, assignments, credential_source}}`
- `PUT /api/devices/:uid/gnmi/collection`
  - Permissions: `settings.networks.manage`
  - Rejects raw credential fields (`username`, `password`, `secret`, `private_key`, `client_key`) with `400 raw_credentials_not_allowed` (matching `GnmiCapabilitiesController`).
  - Validates port (`1..65535`), intervals (`1..3600`, `1..86400`), `interface_scope_mode` (`all|selected`), subscription modes (`SAMPLE|ON_CHANGE`), mapping signals (`metric|ocsf_event`), and credential UUID references.
  - Emits `AuditWriter` event (`resource_type: "gnmi_device_override"`, action `:create`/`:update`/`:pause`), triggers `reconcile_device/1`, returns updated effective config.
- `DELETE /api/devices/:uid/gnmi/collection`
  - Permissions: `settings.networks.manage`
  - Destroys the device's `GnmiDeviceOverride`, emits `AuditWriter` event (`action: :delete`), triggers `reconcile_device/1` (reverting to matched fleet profile or retiring the target), and returns `200` with `{data: effective_config}` so UI/CLI callers see immediately whether the device reverted to a profile or retired.
- `PUT /api/devices/:uid/interfaces/:interface_uid/gnmi`
  - Permissions: `devices.update` or `settings.networks.manage`
  - Accepts URL-encoded `:interface_uid` (e.g. `gnmi%3AEthernet1%2F1`) preserving slashes verbatim.
  - Body: `{enabled: boolean, counters: [string]}` where counters are drawn from `in_octets`, `out_octets`, `in_errors`, `out_errors`, `in_discards`, `out_discards`, `fcs_errors`, `mtu`, `oper_status`.
  - Updates `InterfaceSettings` (`metric_source: :gnmi`), transitions `interface_scope_mode` to `:selected` if needed (seeding existing enabled interfaces so unrelated ports stay on), emits `AuditWriter` event, triggers `reconcile_device/1`.
- `POST /api/devices/:uid/interfaces/gnmi/bulk`
  - Permissions: `devices.update` or `settings.networks.manage`
  - Body: `{interface_uids: [string], enabled: boolean, counters?: [string]}`.
  - Updates all matching interfaces in a single batched flow, emits one `AuditWriter` summary event, triggers `reconcile_device/1` once.

`NarrowScopes` (`elixir/web-ng/lib/serviceradar_web_ng_web/auth/narrow_scopes.ex`):
- Add all 5 anchored regex routes to `"gnmi.manage"` (matching device UID pattern used by `"snmp.read"` and URL-encoded `:interface_uid` pattern `[A-Za-z0-9](?:[A-Za-z0-9:._~-]|%[0-9A-Fa-f]{2})*`).
- Do **not** add them to `"gnmi.probe"`, `"snmp.read"`, `"dashboard.publish"`, or `"mobile"`, keeping least privilege.
- Add positive and negative route tests in `elixir/web-ng/test/phoenix/plugs/confine_narrow_scope_test.exs`.

### 7. Capability-aware YANG quick-picks

Add a pure helper `ServiceRadar.Gnmi.CapabilitySuggestions.from_capabilities/1` that inspects `capabilities_cache["supported_models"]` (as populated by `CapabilitiesProbe`) and emits curated additive subscription + mapping quick-picks:
- `openconfig-platform` / `openconfig-platform-transceiver` -> Optics / Transceiver DOM (`/components/component[name=*]/transceiver/state`)
- `openconfig-network-instance` / `openconfig-bgp` -> BGP Neighbor Session State (`ON_CHANGE`)
- `openconfig-qos` -> RoCEv2 / Lossless QoS (`/qos/interfaces/interface[interface-id=*]/state`)
- `openconfig-system` -> System CPU & Memory (`/system/cpus/cpu[index=*]/state`, `/system/memory/state`)

Quick-picks are advisory UI/API suggestions; operators can inspect and edit paths before saving.

### 8. Credential usage & guarded deletion

- Add `belongs_to :credential_secret` and `belongs_to :credential_rule` with `on_delete: :restrict` on `GnmiDeviceOverride`.
- Add `load_gnmi_device_overrides/1` to `ServiceRadar.Credentials.CredentialUsage` reporting consumer kind `:gnmi_device_override` with label `"#{row.device_uid} (device override)"`.
- Add `require_no_gnmi_device_override_bindings/1` to `ServiceRadar.Credentials.Changes.GuardCredentialRuleLifecycle`.

### 9. Compiled Target Assignments hostname display

In `ServiceRadarWebNG.Gnmi.list_assignments/2` and `ProfilesPanel`:
- Batch-load device `hostname` (and `name` fallback) from `ServiceRadar.Inventory.Device` for the returned assignment `device_uid`s (avoiding N+1).
- Expose `device_hostname` in `GnmiAssignmentController` JSON responses alongside `device_uid`.
- Render hostname as the primary link text to `/devices/:uid` with `device_uid` in muted monospace beside/below it, plus a small `Override` badge when `override_id` is set.

## Risks / Trade-offs

- **Keyed OpenConfig subscription fan-out on high-radix switches** -> A switch with 128 ports in `:selected` mode emits up to `128 * 2 = 256` subscription entries in `serviceradar.gnmi.desired_target.v1`. Mitigation: `:all` stays default; enforce a configurable cap / payload-size guard against NATS KV `max_msg_size` and surface a clear validation error if exceeded.
- **Accidental silencing when toggling one interface off** -> Transitioning from `:all` to `:selected` without seeding other discovered gNMI interfaces would drop them. Mitigation: automatically seed all currently discovered gNMI interfaces on the device as enabled when creating the first explicit exclusion.
- **URL-encoded slashes in `:interface_uid`** -> Reverse proxies or routers may decode `%2F` before route matching. Mitigation: support `?interface_uid=...` fallback or verify Plug/Cowboy/Bandit path handling in controller tests, keeping verbatim `gnmi:Ethernet1/1` intact without trimming or splitting.
- **Concurrent full reconcile vs single-device reconcile** -> A periodic full reconcile could read slightly stale state while a single-device reconcile writes. Mitigation: serialize KV writes per `device_uid` (or through `DesiredStateSync`) and compute monotonic revisions in `GnmiTargetAssignment`.
- **Standalone override + profile deletion or new profile match** -> If a fleet profile later starts matching a device with a `:standalone` override, the operator expects override settings to take precedence without losing their customization. Mitigation: evaluate `GnmiProfile` (optional) underneath `GnmiDeviceOverride` consistently regardless of whether `mode` was originally `:standalone` or `:override`.

## Migration Plan

1. Add Ash migration creating `platform.gnmi_device_overrides` (unique index on `device_uid`, restrictive FKs on `credential_secret_id` and `credential_rule_id`).
2. Alter `platform.gnmi_target_assignments` to make `profile_id` nullable, add nullable `override_id` FK (`on_delete: :nilify`), and add check constraint `profile_id IS NOT NULL OR override_id IS NOT NULL`.
3. Alter `platform.interface_settings` to add nullable `metric_source` column (indexed with `device_id` for fast compiler reads).
4. Rollback: drop `metric_source` column, delete standalone assignments (`profile_id IS NULL`) before restoring `NOT NULL` on `profile_id`, and drop `platform.gnmi_device_overrides`.

## Open Questions

- Should `PUT /api/devices/:uid/gnmi/collection` expose a dry-run preview mode (`?dry_run=true`) so UI and CLI callers can inspect the exact compiled `serviceradar.gnmi.desired_target.v1` subscriptions before committing?
- For switches advertising `openconfig-system` CPU/memory, should default system CPU/memory `metric_mappings` be added to `ServiceRadar.Gnmi.Presets` as a shared helper or live exclusively in `CapabilitySuggestions` until a fleet preset adopts them?
