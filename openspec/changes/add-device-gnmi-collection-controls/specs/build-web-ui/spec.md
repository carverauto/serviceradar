## ADDED Requirements

### Requirement: Device Details ad-hoc gNMI collection controls
The web UI SHALL render per-device gNMI collection controls on Device Details (**Interfaces** tab) so operators can enable gNMI on any device, inspect inherited profile settings, layer overrides, pause/resume collection, and revert overrides back to fleet defaults using the shared `ServiceRadarWebNG.Gnmi.DeviceCollection` service.

#### Scenario: Enable gNMI directly on a device without a matching profile
- **WHEN** an operator with `settings.networks.manage` opens Device Details for `switch-core-01` (`192.0.2.10`) which has no matching `GnmiProfile`
- **THEN** the gNMI card offers an enable action pre-filled with endpoint/port/TLS from capabilities probe or passive candidate metadata (defaulting to port `6030`), collector pool picker, unified `gnmi` credential selector, preset selector, and sample/heartbeat intervals
- **AND** saving creates the standalone override and updates sync status in place

#### Scenario: Display inherited profile and layered overrides
- **WHEN** `switch-core-01` matches profile `core-switches`
- **THEN** the gNMI card displays `"From profile: core-switches"`, highlights any overridden intervals or extra subscriptions, offers capability-aware quick-picks derived from `capabilities_cache` (optics/DOM, BGP, QoS, system CPU/memory), and provides Pause/Resume and Revert to profile defaults actions

### Requirement: Per-interface gNMI controls with SNMP Interfaces UX parity
The web UI SHALL provide per-interface gNMI toggle, bulk enable/disable, and counter selection (`in_octets`, `out_octets`, `in_errors`, `out_errors`, `in_discards`, `out_discards`, `fcs_errors`, `mtu`, `oper_status`) in Device Details (**Interfaces** tab, bulk toolbar, and Interface detail view) backed by the same `DeviceCollection` service as the HTTP API.

#### Scenario: Bulk enable and counter selection for gNMI interfaces
- **WHEN** an operator selects `Ethernet1` and `Ethernet1/1` in Device Details -> **Interfaces**, disables `Ethernet2` via the bulk toolbar, and toggles `fcs_errors` and `mtu` on `Ethernet1/1`
- **THEN** the UI clearly indicates `:selected` interface scoping mode, persists the changes through `DeviceCollection`, triggers one targeted reconcile, and shows the option to return to All Interfaces (`:all`) wildcard mode

### Requirement: Compiled Target Assignments hostname display
The `/settings/networks/gnmi` Compiled Target Assignments table and `GET /api/admin/gnmi-assignments` API SHALL display each target device's hostname alongside its UID and link directly to Device Details.

#### Scenario: Assignment row links with hostname and UID
- **WHEN** an operator views `/settings/networks/gnmi` containing an assignment for `switch-core-01` (`dev-192-0-2-10`)
- **THEN** the Device column displays `switch-core-01` with `dev-192-0-2-10` alongside it, links to `/devices/dev-192-0-2-10`, and shows an `Override` badge when driven by a `GnmiDeviceOverride`
