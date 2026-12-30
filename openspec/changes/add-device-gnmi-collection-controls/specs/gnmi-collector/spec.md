## ADDED Requirements

### Requirement: Per-device ad-hoc gNMI enablement and layered overrides
The platform SHALL persist per-device gNMI settings in `ServiceRadar.Gnmi.GnmiDeviceOverride` (`platform.gnmi_device_overrides`) so operators can enable gNMI collection on an unmatched device or layer overrides on top of a matched fleet `GnmiProfile` without editing the fleet profile.
Overrides MUST reference credentials exclusively through `platform.network_credential_secrets` or `platform.network_credential_rules` (`on_delete: :restrict`) and MUST reject raw credential fields (`username`, `password`, `secret`, `private_key`, `client_key`).

#### Scenario: Enable gNMI standalone on an unmatched device
- **WHEN** an operator with `settings.networks.manage` enables gNMI on `switch-core-01` (`192.0.2.10`) with no matching `GnmiProfile`, selecting collector pool `pool-core-01`, port `6030`, preset `standard_interface`, and an existing `gnmi` credential secret ID
- **THEN** the system creates a `GnmiDeviceOverride` record with `mode: :standalone`, creates a `GnmiTargetAssignment` with `profile_id: nil` and `override_id` set, and publishes a valid `serviceradar.gnmi.desired_target.v1` document to `serviceradar-gnmi-desired` with an expiring `CredentialBrokerGrant`

#### Scenario: Layer interval and subscription overrides onto a fleet profile
- **WHEN** `switch-core-01` matches enabled profile `core-switches` (`sample_interval_seconds: 10`) and an operator saves an override with `sample_interval_seconds: 5` and an extra `ON_CHANGE` BGP subscription
- **THEN** the effective compiled target preserves `core-switches`'s base transport and subscriptions while rewriting `SAMPLE` intervals to `5s`, appending the deduplicated BGP subscription, and retaining the inherited profile attribution

#### Scenario: Pause and revert a device override without editing the fleet profile
- **WHEN** an operator sets `enabled: false` on `switch-core-01`'s override and later deletes the override
- **THEN** pausing retires `switch-core-01`'s target entry from `serviceradar-gnmi-desired` and marks the assignment `:disabled` while leaving `core-switches` unchanged for every other device
- **AND** deleting the override immediately re-reconciles `switch-core-01` back to `core-switches`'s defaults (or retires the target if no profile matches)

#### Scenario: Reject raw credentials and protect in-use credentials from deletion
- **WHEN** a caller submits a `password` or `private_key` field to `PUT /api/devices/:uid/gnmi/collection`, or an admin attempts to delete a credential secret or rule referenced by a `GnmiDeviceOverride`
- **THEN** the API rejects raw credentials with HTTP `400` (`raw_credentials_not_allowed`)
- **AND** `CredentialUsage` reports the `:gnmi_device_override` consumer and deletion fails closed while the binding exists

### Requirement: Per-interface gNMI scoping modes and counter selection
The platform SHALL compile gNMI interface subscriptions using an explicit `interface_scope_mode` (`:all` or `:selected`) combined with `InterfaceSettings` records scoped to `metric_source: :gnmi` without changing the `serviceradar.gnmi.desired_target.v1` wire contract.
Supported selectable counters are `in_octets`, `out_octets`, `in_errors`, `out_errors`, `in_discards`, `out_discards`, `fcs_errors`, `mtu`, and `oper_status`.

#### Scenario: Default all-interfaces mode preserves wildcard paths
- **WHEN** `switch-core-01` has `interface_scope_mode: :all` (the default)
- **THEN** `DesiredStateCompiler` emits wildcard OpenConfig paths `/interfaces/interface[name=*]/state/counters` and `/interfaces/interface[name=*]/state/oper-status` matching the profile or preset

#### Scenario: Selected-interfaces mode emits keyed paths and preserves slashes
- **WHEN** an operator explicitly enables `gnmi:Ethernet1/1` with counters `["in_octets", "out_octets", "fcs_errors", "oper_status"]` and disables `gnmi:Ethernet2`
- **THEN** the system transitions `interface_scope_mode` to `:selected`, emits keyed paths `/interfaces/interface[name=Ethernet1/1]/state/counters` (`SAMPLE`) and `/interfaces/interface[name=Ethernet1/1]/state/oper-status` (`ON_CHANGE`), omits `Ethernet2` completely, and filters interface `metric_mappings` to only the selected counters
- **AND** non-interface subscriptions (QoS, optics DOM, BGP, WJH, and custom extra YANG paths) remain intact

#### Scenario: First explicit interface exclusion seeds sibling interfaces
- **WHEN** `switch-core-01` is in `:all` mode with discovered interfaces `gnmi:Ethernet1` and `gnmi:Ethernet2` and an operator disables only `gnmi:Ethernet2`
- **THEN** the system transitions to `:selected` while seeding `gnmi:Ethernet1` as enabled so disabling `Ethernet2` does not unexpectedly stop collecting `Ethernet1`

#### Scenario: Zero-change collector wire compatibility
- **WHEN** `DesiredStateCompiler` emits a standalone override or `:selected` keyed-path target document
- **THEN** the serialized JSON satisfies `serviceradar.gnmi.desired_target.v1` validation in `rust/gnmi-collector` with no collector schema changes required

### Requirement: Deterministic compiler merge precedence and targeted incremental reconcile
The system SHALL deterministically merge gNMI configuration in order `(1) highest-priority matching GnmiProfile (optional)`, `(2) GnmiDeviceOverride`, and `(3) gNMI InterfaceSettings`, and SHALL perform an immediate targeted single-device reconcile after any device or interface gNMI mutation.

#### Scenario: Immediate single-device KV publish after save
- **WHEN** an operator updates `switch-core-01`'s override or bulk-updates interfaces on `switch-core-01`
- **THEN** `DesiredStateCompiler.reconcile_device/2` compiles and publishes only `switch-core-01`'s target entry in `serviceradar-gnmi-desired` with a strictly incremented revision within seconds (without waiting for the periodic full reconcile)
- **AND** if `pool_id` changed, the compiler deletes the stale entry from the previous pool and marks the previous pool assignment `:disabled`

#### Scenario: Credential resolution precedence
- **WHEN** a device matches both a `GnmiProfile` and a `GnmiDeviceOverride`
- **THEN** credential resolution checks `override.credential_secret_id`, then `override.credential_rule_id`, then `profile.credential_secret_id`, then `profile.credential_rule_id`, and finally scoped `NetworkCredentialRule` matching (`:device`, `:pool`, `:partition`)

### Requirement: API-first device and interface gNMI collection endpoints with RBAC, NarrowScopes, and audit
The platform SHALL expose authenticated HTTP/JSON endpoints backed by the shared `ServiceRadarWebNG.Gnmi.DeviceCollection` domain service, register them in `ServiceRadarWebNGWeb.Auth.NarrowScopes`, and emit OCSF `1008` audit events via `ServiceRadar.Events.AuditWriter` for every mutation.

#### Scenario: Device-level gNMI collection API lifecycle
- **WHEN** a caller invokes `GET /api/devices/:uid/gnmi/collection`, `PUT /api/devices/:uid/gnmi/collection`, or `DELETE /api/devices/:uid/gnmi/collection`
- **THEN** `GET` requires `devices.view` or `settings.networks.manage` and returns matched profile, override, effective config, `interface_scope_mode`, interfaces, capabilities, capability suggestions, assignments, and credential source
- **AND** `PUT` and `DELETE` require `settings.networks.manage`, emit redacted audit events, and trigger targeted single-device reconcile

#### Scenario: Per-interface and bulk gNMI API with URL-encoded slash names
- **WHEN** a caller with `devices.update` or `settings.networks.manage` invokes `PUT /api/devices/switch-core-01/interfaces/gnmi%3AEthernet1%2F1/gnmi` or `POST /api/devices/switch-core-01/interfaces/gnmi/bulk`
- **THEN** the endpoint preserves the verbatim slash-containing interface name `Ethernet1/1`, updates `InterfaceSettings` (`metric_source: :gnmi`), emits an audit record, and triggers one targeted reconcile for the device

#### Scenario: Narrow-scope token confinement
- **WHEN** a bearer token carries only `gnmi.manage`
- **THEN** `NarrowScopes.allowed?/3` permits all five device and interface gNMI collection routes
- **AND** tokens carrying only `gnmi.probe`, `snmp.read`, `dashboard.publish`, or `mobile` are denied access to all five routes

### Requirement: Capability-aware YANG subscription quick-picks
The platform SHALL derive curated additive gNMI subscription and `metric_mappings` suggestions from a device's cached `capabilities_cache["supported_models"]` payload.

#### Scenario: Suggest quick-picks from probed OpenConfig models
- **WHEN** `switch-core-01`'s `capabilities_cache` advertises `openconfig-platform-transceiver`, `openconfig-bgp`, `openconfig-qos`, and `openconfig-system`
- **THEN** `GET /api/devices/switch-core-01/gnmi/collection` returns quick-pick suggestions for optics/DOM, BGP session state, RoCEv2 QoS, and system CPU/memory paths that operators can add to `extra_subscriptions` and `extra_metric_mappings`
