# Change: Add per-device and per-interface gNMI collection controls

## Why

Today gNMI telemetry collection is configured strictly through fleet-wide `GnmiProfile` records under `/settings/networks/gnmi`. Operators inspecting a specific device cannot enable gNMI ad hoc without authoring a fleet profile, cannot pause or tune intervals/subscriptions on one device without risking fleet-wide blast radius, and cannot scope interface collection to specific ports or counters with the same workflow they already use for SNMP interfaces.

## What Changes

- Add a `GnmiDeviceOverride` Ash resource (`platform.gnmi_device_overrides`) and shared API-first `ServiceRadar.Gnmi.DeviceCollection` domain service supporting:
  - Standalone ad-hoc gNMI enablement on any device even when no fleet-wide `GnmiProfile` matches it, using unified `network_credential_secrets` / `network_credential_rules` references (`on_delete: :restrict`).
  - Layered overrides on top of a matched fleet-wide `GnmiProfile` (interval overrides, extra OpenConfig subscriptions and `metric_mappings` with capability-aware quick-picks from `capabilities_cache`, device-level pause/disable, and revert/delete back to fleet-profile defaults).
- Add per-interface gNMI collection controls with 1-to-1 parity with the SNMP Interfaces UX:
  - Toggle gNMI collection per interface, bulk enable/disable selected interfaces, and select individual counters (`in_octets`, `out_octets`, `in_errors`, `out_errors`, `in_discards`, `out_discards`, `fcs_errors`, `mtu`, `oper_status`) backed by `InterfaceSettings` (`metric_source: :gnmi`).
  - Introduce explicit `interface_scope_mode` (`:all` default preserving wildcard `/interfaces/interface[name=*]/state/counters`, `:selected` emitting keyed paths `/interfaces/interface[name=<if_name>]/state/counters` and `/interfaces/interface[name=<if_name>]/state/oper-status` for only enabled interfaces plus filtered metric mappings).
- Update `DesiredStateCompiler` and `DesiredStateSync`:
  - Deterministically merge (1) highest-priority matching `GnmiProfile` (optional), (2) `GnmiDeviceOverride`, and (3) gNMI `InterfaceSettings`.
  - Allow standalone overrides by making `gnmi_target_assignments.profile_id` nullable alongside a new `override_id` foreign key and check constraint.
  - Add targeted single-device incremental reconcile (`reconcile_device/2`) writing only the affected device's KV key (and deleting any stale pool key on pool change) in `serviceradar-gnmi-desired` within seconds of save.
  - Require **zero** wire-contract changes to `rust/gnmi-collector` (`serviceradar.gnmi.desired_target.v1`).
- Expose authenticated, RBAC-protected HTTP/JSON endpoints (shared with LiveView) and register them in `ServiceRadarWebNGWeb.Auth.NarrowScopes`:
  - `GET /api/devices/:uid/gnmi/collection`
  - `PUT /api/devices/:uid/gnmi/collection`
  - `DELETE /api/devices/:uid/gnmi/collection`
  - `PUT /api/devices/:uid/interfaces/:interface_uid/gnmi`
  - `POST /api/devices/:uid/interfaces/gnmi/bulk`
- Register `GnmiDeviceOverride` in `CredentialUsage` and `GuardCredentialRuleLifecycle`, and emit OCSF `1008` audit records via `ServiceRadar.Events.AuditWriter` for all device and interface gNMI mutations.
- Update Device Details (**Interfaces** tab, gNMI card, bulk toolbar, Interface detail view) and `/settings/networks/gnmi` Compiled Target Assignments table (display device hostname alongside UID with link to Device Details and override source badge).

## Impact

- Affected specs: additive deltas on `gnmi-collector` and `build-web-ui` (no modifications to existing requirements in `openspec/specs/` or pending `openspec/changes/add-gnmi-collector/`).
- Affected code:
  - `elixir/serviceradar_core/lib/serviceradar/gnmi/` (`gnmi_device_override.ex`, `gnmi_target_assignment.ex`, `desired_state_compiler.ex`, `desired_state_sync.ex`, `capability_suggestions.ex`)
  - `elixir/serviceradar_core/lib/serviceradar/inventory/interface_settings.ex` (and Ash migration for `gnmi_device_overrides`, `gnmi_target_assignments`, `interface_settings`)
  - `elixir/serviceradar_core/lib/serviceradar/credentials/` (`credential_usage.ex`, `changes/guard_credential_rule_lifecycle.ex`)
  - `elixir/web-ng/lib/serviceradar_web_ng/gnmi/device_collection.ex` (and `gnmi.ex`)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/controllers/api/device_gnmi_controller.ex`, `router.ex`, `auth/narrow_scopes.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/device_live/` (`interface_components.ex`, `interface_data.ex`, `interface_table.ex`, `interface_runtime.ex`), `live/interface_live/`, and `live/settings/gnmi_profiles_live/index/profiles_panel.ex`
  - `rust/gnmi-collector`: **no changes required**; existing `serviceradar.gnmi.desired_target.v1` schema already accepts arbitrary keyed paths and multiple subscriptions per target.
- Security/credentials: no consumer-local plaintext or ciphertext columns; all credentials stay in `platform.network_credential_secrets` and travel to collectors exclusively via expiring `CredentialBrokerGrant` tokens.
