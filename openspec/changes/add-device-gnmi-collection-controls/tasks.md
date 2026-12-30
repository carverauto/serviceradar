## 1. Schema & Core Domain (`elixir/serviceradar_core`)
- [ ] 1.1 Add `ServiceRadar.Gnmi.GnmiDeviceOverride` Ash resource (`platform.gnmi_device_overrides`) with unique `device_uid`, transport/interval/preset overrides, `extra_subscriptions`, `extra_metric_mappings`, `interface_scope_mode` (`:all | :selected`), `enabled`, `revision`, and `on_delete: :restrict` FKs to `network_credential_secrets` and `network_credential_rules`.
- [ ] 1.2 Update `ServiceRadar.Gnmi.GnmiTargetAssignment` to make `profile_id` nullable, add nullable `override_id` FK, and enforce `profile_id IS NOT NULL OR override_id IS NOT NULL`.
- [ ] 1.3 Add optional `metric_source` (`:snmp | :sysmon | :gnmi`) attribute to `ServiceRadar.Inventory.InterfaceSettings` and generate the Ash migration via `mix ash.codegen add_device_gnmi_collection_controls`.
- [ ] 1.4 Register `GnmiDeviceOverride` in `ServiceRadar.Gnmi`, `ServiceRadar.Credentials.CredentialUsage` (`:gnmi_device_override` consumer), and `ServiceRadar.Credentials.Changes.GuardCredentialRuleLifecycle`.
- [ ] 1.5 Add `ServiceRadar.Gnmi.CapabilitySuggestions` mapping probed `capabilities_cache["supported_models"]` (optics/DOM, BGP, QoS, system CPU/memory) to curated subscription and `metric_mappings` quick-picks.

## 2. Compiler Merge & Incremental Reconcile (`elixir/serviceradar_core`)
- [ ] 2.1 Update `ServiceRadar.Gnmi.DesiredStateCompiler` to deterministically merge (1) optional highest-priority `GnmiProfile`, (2) `GnmiDeviceOverride`, and (3) gNMI `InterfaceSettings` (`:all` wildcard vs `:selected` keyed paths `/interfaces/interface[name=<if_name>]/state/...` with verbatim slash-containing interface names and filtered `metric_mappings`).
- [ ] 2.2 Add `DesiredStateCompiler.reconcile_device/2` and `DesiredStateSync.reconcile_device/1` for targeted single-device KV publish, stale pool key deletion, and monotonic revisions without full fleet recompilation.
- [ ] 2.3 Verify `serviceradar.gnmi.desired_target.v1` output stays 100% compatible with existing `rust/gnmi-collector/src/desired.rs` (zero Rust changes).

## 3. Shared Service, HTTP/JSON API, NarrowScopes & Audit (`elixir/web-ng`)
- [ ] 3.1 Implement `ServiceRadarWebNG.Gnmi.DeviceCollection` shared domain service backing both API and LiveView (effective config view, upsert/delete override, single/bulk interface gNMI updates with automatic `:all` -> `:selected` seeding, batched reconcile, `AuditWriter` OCSF `1008` events, raw-credential rejection).
- [ ] 3.2 Add `ServiceRadarWebNGWeb.Api.DeviceGnmiController` and routes:
  - `GET /api/devices/:uid/gnmi/collection`
  - `PUT /api/devices/:uid/gnmi/collection`
  - `DELETE /api/devices/:uid/gnmi/collection`
  - `PUT /api/devices/:uid/interfaces/:interface_uid/gnmi` (preserving URL-encoded slash-containing names)
  - `POST /api/devices/:uid/interfaces/gnmi/bulk`
- [ ] 3.3 Register all 5 routes in `ServiceRadarWebNGWeb.Auth.NarrowScopes` under `"gnmi.manage"` (with positive and negative coverage in `confine_narrow_scope_test.exs`).
- [ ] 3.4 Enrich `ServiceRadarWebNG.Gnmi.list_assignments/2` and `GnmiAssignmentController` with batch-loaded `device_hostname` alongside `device_uid` (and `override_id`).

## 4. UI: Device Details, Interfaces Tab & Settings Table (`elixir/web-ng`)
- [ ] 4.1 Update Device Details gNMI panel (`interface_components.ex`) to enable ad-hoc gNMI on any device, display inherited profile badge ("From profile: `<name>`"), edit transport/pool/credential/preset/intervals/extra subscriptions with capability-aware quick-picks, pause/resume, and revert override back to profile defaults.
- [ ] 4.2 Wire Device Details **Interfaces** tab, bulk toolbar, and Interface detail view (`interface_data.ex`, `interface_table.ex`, `interface_components.ex`, `interface_live/show/`) to `ServiceRadarWebNG.Gnmi.DeviceCollection` for per-interface gNMI toggle, bulk enable/disable, and counter selection (`in_octets`, `out_octets`, `in_errors`, `out_errors`, `in_discards`, `out_discards`, `fcs_errors`, `mtu`, `oper_status`), displaying `:all` vs `:selected` scoping state clearly.
- [ ] 4.3 Update `/settings/networks/gnmi` Compiled Target Assignments table (`profiles_panel.ex`) to display device hostname alongside UID with a link to `/devices/:uid` and an override indicator badge.

## 5. Verification & Tests
- [ ] 5.1 Unit tests for `DesiredStateCompiler` 3-layer precedence, `:all` vs `:selected` keyed paths (including `Ethernet1/1`), standalone overrides, pause/revert retirement, incremental single-device reconcile, and credential fallback order using synthetic RFC 5737 data (`192.0.2.x`, `switch-core-01`).
- [ ] 5.2 Core tests for `GnmiDeviceOverride` policies, `CredentialUsage` reporting, `GuardCredentialRuleLifecycle` blocking, and `CapabilitySuggestions`.
- [ ] 5.3 Controller and `NarrowScopes` tests for all 5 endpoints (RBAC, raw credential rejection, URL-encoded slash-containing `interface_uid`, audit emission, positive/negative narrow-scope assertions).
- [ ] 5.4 LiveView tests for Device Details gNMI override/standalone flows, per-interface/bulk gNMI controls, and Compiled Target Assignments hostname rendering.
- [ ] 5.5 Verify `serviceradar.gnmi.desired_target.v1` JSON fixtures generated by Elixir deserialize and pass `DesiredTarget::validate` in `rust/gnmi-collector`.
