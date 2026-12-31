## ADDED Requirements

### Requirement: Fleet-Wide Passive Visibility HTTP/JSON API
The system SHALL expose RBAC-protected HTTP/JSON endpoints under `/api/v1/visibility/` and `/api/v1/devices/:uid/visibility` backed by a shared domain service for fleet-wide passive visibility inventory.
All endpoints MUST enforce authenticated access, partition scoping, bounded pagination (default limit 50, max limit 200), and the `devices.view` permission (plus `visibility_profiles:read` for assigned profile details). Responses MUST NOT expose raw packet payloads, full HTTP URIs, raw DNS query names, or unredacted process command lines.

#### Scenario: Operator lists observed L7 protocols across the fleet
- **WHEN** an authenticated actor with `devices.view` requests `GET /api/v1/visibility/protocols` scoped to a partition
- **THEN** the API returns HTTP 200 with protocol entries containing `protocol`, `category`, `device_count`, `observation_count`, `avg_confidence`, `last_observed_at`, and a `drilldown_query` targeting `in:devices dpi_protocol:<protocol>`
- **AND** records from other partitions or soft-deleted devices are excluded

#### Scenario: Unauthorized actor is rejected
- **WHEN** an actor without `devices.view` requests `GET /api/v1/visibility/summary` or `GET /api/v1/devices/:uid/visibility`
- **THEN** the API returns HTTP 403 without leaking inventory counts or fingerprint values

#### Scenario: Narrow-scoped token enforcement
- **WHEN** a narrow-scoped token attempts to access `/api/v1/visibility/*`
- **THEN** access is permitted only when the route is explicitly registered in `ServiceRadarWebNGWeb.Auth.NarrowScopes` for that token's scope

### Requirement: Observed L7 Protocol Inventory and Drill-Down
The system SHALL aggregate observed `metadata.dpi` protocols dynamically across active devices, categorize known protocols (`it`, `management`, `iot_media`, `ot_ics`, `discovery`, `other`), and provide one-click drill-down queries to matching devices.
New protocol identifiers (including dotted names such as `gnmi.candidate`) MUST appear automatically without requiring UI code changes.

#### Scenario: Dotted and OT protocols appear with category and drill-down
- **WHEN** active devices carry `metadata.dpi` entries for `tls`, `gnmi.candidate`, and `modbus_tcp`
- **THEN** the protocol inventory returns all three with accurate device counts and categories (`it`, `management`, `ot_ics`)
- **AND** each row provides a drill-down query matching `dpi_protocol:<protocol>` for that exact protocol key

#### Scenario: Unknown future protocol degrades gracefully
- **WHEN** an active device reports a validated protocol key not present in the static protocol catalog
- **THEN** the inventory includes the protocol under category `other` with a sanitized label and working drill-down query

### Requirement: Passive Asset Classification Coverage and Evidence-Family Breakdown
The system SHALL report fleet-wide classification coverage showing classified versus unclassified device counts, confidence tiers (`high`, `medium`, `low`, `none`), active `ClassificationRulePack` version, and device counts grouped by evidence family (`ot_identity`, `rtsp_onvif`, `dhcp`, `mdns`, `ssdp`, `tls_ja4`, `ssh_hassh`, `tcp_p0f`, `oui`).

#### Scenario: Coverage matrix counts classified and unclassified devices
- **WHEN** a partition contains classified devices backed by `ot_identity`, `dhcp`, and `tcp_p0f` signals alongside devices with `type_id = 0` or `Unknown`
- **THEN** `GET /api/v1/visibility/classification` reports exact classified and unclassified totals, confidence-tier counts, and per-evidence-family counts with SRQL drill-down queries

#### Scenario: Randomized MAC does not claim OUI classification authority
- **WHEN** a device carries a locally administered MAC address flagged by the passive census
- **THEN** the classification evaluator SHALL NOT treat `oui` as authoritative classification evidence for that device

### Requirement: Fleet-Wide JA4, HASSH, and Passive OS Fingerprint Pivot
The system SHALL expose a pivot endpoint and workbench table listing observed `JA4` TLS fingerprints, `HASSH` SSH fingerprints, and passive OS families with affected device counts, sensor counts, observation timestamps, and one-click pivots to matching devices.
Consistent with the license-clean fingerprint stack, only `JA4` (base, BSD-3-Clause) and `HASSH` (BSD-3-Clause) SHALL be required from ServiceRadar encoders; `JA4S` MAY be displayed and pivoted only when already present in stored metadata from legacy or external sources.

#### Scenario: Analyst pivots from a shared JA4 fingerprint to affected devices
- **WHEN** multiple active devices share a synthetic `JA4` fingerprint `t13d0000h2_000000000001_000000000002`
- **THEN** the fingerprint pivot lists that `JA4` with its exact `device_count` and a drill-down link to `/devices` filtered by `ja4:t13d0000h2_000000000001_000000000002`

#### Scenario: Analyst pivots from a HASSH fingerprint or passive OS family
- **WHEN** devices carry `metadata.passive_fingerprint.ssh.hassh` or passive OS family values
- **THEN** switching the pivot kind to `hassh` or `passive_os` returns grouped values, counts, and matching `in:devices` drill-down queries

#### Scenario: Legacy JA4S values are read-if-present without adding an encumbered encoder
- **WHEN** no device stores `metadata.passive_fingerprint.tls.ja4s`
- **THEN** the UI does not report an error or missing-encoder warning, and no FoxIO License 1.1 `JA4S` encoder is required

### Requirement: Sensor Vantage Coverage Reporting
The system SHALL report which agents run `netprobe`, their assigned `VisibilityProfile` names, their allowlisted `capture_interfaces` (classified by type such as `bridge`, `physical`, `vlan`, `bond`), their capture mode (`hypervisor_bridge`, `span_mirror`, `host_local`), last report timestamp, and observed device/protocol counts.

#### Scenario: Hypervisor bridge sensor appears with vantage metadata
- **WHEN** agent `agent-pve-01` runs `netprobe` with allowlisted interface `vmbr0` and capture mode `hypervisor_bridge`
- **THEN** `GET /api/v1/visibility/sensors` lists `agent-pve-01`, `vmbr0` classified as `bridge`, capture mode `hypervisor_bridge`, and its observed device and protocol counts

#### Scenario: Uncovered partition displays an informative gap state
- **WHEN** no active `netprobe` sensor reports for a partition
- **THEN** the sensor vantage response returns an empty sensor list with zero errors and surfaces deployment guidance for bridge and SPAN capture

### Requirement: Passive Change and New-Protocol Detection via JetStream
The system SHALL detect passive posture changes on known devices and publish OCSF-formatted events to NATS JetStream (`events.security.passive_visibility`, covered by the `EVENTS` stream `events.>`) without writing events directly to telemetry tables or blocking device-inventory upserts.
Change detection MUST support `passive.new_protocol`, `passive.fingerprint_changed` (`JA4`, `HASSH`, or passive OS family), and `passive.unexpected_protocol` (OT or sensitive management protocols observed on segments not permitted by policy). Baseline state MUST be stored in `platform.device_passive_baselines` with silent first-seen seeding, a configurable warmup window, and a per-device/change-kind cooldown.

#### Scenario: First observation seeds baseline silently
- **WHEN** a device with no row in `platform.device_passive_baselines` is observed speaking `tls` and `dns` with a `JA4` fingerprint
- **THEN** a baseline row is created recording those protocols and fingerprint
- **AND** zero passive change events are published to JetStream

#### Scenario: Known device emits a newly observed protocol after warmup
- **WHEN** a device with an established baseline older than the warmup window is observed speaking `ssh` for the first time
- **THEN** a `passive.new_protocol` OCSF event is published to `events.security.passive_visibility` with device UID, protocol, sensor agent ID, interface, and timestamp
- **AND** repeated observations of `ssh` do not re-emit the event

#### Scenario: Changed JA4 or passive OS respects cooldown
- **WHEN** a known device's `JA4` fingerprint changes from its baseline value and then oscillates back within the cooldown window
- **THEN** exactly one `passive.fingerprint_changed` event is emitted during that cooldown window containing both previous and new values

#### Scenario: Unexpected OT protocol on a non-OT segment raises elevated severity
- **WHEN** a device in a segment not allowlisted for OT traffic emits `modbus_tcp` or `bacnet_ip`
- **THEN** a `passive.unexpected_protocol` OCSF event is published with elevated severity (`High`) for downstream Alerts, Causal, and Security pipelines

#### Scenario: JetStream publish failure never blocks device inventory ingestion
- **WHEN** publishing a passive change event to NATS JetStream fails transiently
- **THEN** the `ocsf_devices` upsert still succeeds and the failure is logged with telemetry metrics
