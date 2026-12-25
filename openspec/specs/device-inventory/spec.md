# device-inventory Specification

## Purpose
Maintain the authoritative network device inventory aligned with OCSF device schemas, managing lifecycle, discovery, identities, and device state.
## Requirements
### Requirement: OCSF Device Schema

The system SHALL store device inventory in a schema aligned with OCSF v1.7.0 Device object, supporting the following core fields:
- `uid` (TEXT, PRIMARY KEY): Unique device identifier (sr: prefixed UUID from DIRE)
- `type_id` (INTEGER, NOT NULL): OCSF device type enum (0-15, 99)
- `type` (TEXT): Human-readable device type name
- `name` (TEXT): Administrator-assigned device name
- `hostname` (TEXT): Device hostname
- `ip` (TEXT): Primary IP address
- `mac` (TEXT): Primary MAC address
- `vendor_name` (TEXT): Device manufacturer
- `model` (TEXT): Device model identifier
- `domain` (TEXT): Network domain
- `zone` (TEXT): Network zone or LAN segment

#### Scenario: Device with all core fields populated
- **GIVEN** a device discovered via Armis sync with full metadata
- **WHEN** the device is processed by DIRE
- **THEN** all core OCSF fields SHALL be populated from available metadata

#### Scenario: Device with minimal identification
- **GIVEN** a device discovered via integration ingestion (non-sweep) with only IP address
- **WHEN** the device is processed by DIRE
- **THEN** the device SHALL have `uid`, `ip`, and `type_id` (0=Unknown) populated
- **AND** other fields SHALL be NULL until enriched

---

### Requirement: OCSF Device Type Classification

The system SHALL classify devices using the OCSF type_id enum:
| type_id | type | Description |
|---------|------|-------------|
| 0 | Unknown | Type is unidentified |
| 1 | Server | Server system |
| 2 | Desktop | Desktop computer |
| 3 | Laptop | Laptop computer |
| 4 | Tablet | Tablet device |
| 5 | Mobile | Mobile phone |
| 6 | Virtual | Virtual machine |
| 7 | IOT | Internet of Things device |
| 8 | Browser | Web browser |
| 9 | Firewall | Networking firewall |
| 10 | Switch | Network switch |
| 11 | Hub | Network hub |
| 12 | Router | Network router |
| 13 | IDS | Intrusion detection system |
| 14 | IPS | Intrusion prevention system |
| 15 | Load Balancer | Load balancing device |
| 99 | Other | Unmapped type |

#### Scenario: Explicit type from integration
- **GIVEN** a device with category "Firewall" from Armis
- **WHEN** the device is processed by DIRE
- **THEN** the device SHALL have `type_id = 9` and `type = "Firewall"`

#### Scenario: Inferred type from discovery signals
- **GIVEN** a device discovered via SNMP with sysDescr containing "Cisco IOS Router"
- **WHEN** the device is processed by DIRE
- **THEN** the device SHALL have `type_id = 12` and `type = "Router"`

#### Scenario: Unknown type fallback
- **GIVEN** a device with no type indicators
- **WHEN** the device is processed by DIRE
- **THEN** the device SHALL have `type_id = 0` and `type = "Unknown"`

---

### Requirement: OCSF Operating System Object

The system SHALL store operating system information as a JSONB `os` column containing:
- `name` (TEXT): OS name (e.g., "Windows 11", "Ubuntu")
- `type` (TEXT): OS family (e.g., "Windows", "Linux", "macOS")
- `type_id` (INTEGER): OCSF OS type enum
- `version` (TEXT): OS version string
- `build` (TEXT): OS build number
- `edition` (TEXT): OS edition (e.g., "Enterprise", "Pro")
- `kernel_release` (TEXT): Kernel version for Linux/Unix
- `cpu_bits` (INTEGER): Architecture bits (32 or 64)
- `sp_name` (TEXT): Service pack name
- `sp_ver` (TEXT): Service pack version
- `lang` (TEXT): OS language

#### Scenario: Windows device with full OS info
- **GIVEN** a device with Armis OS metadata "Windows 11 Enterprise 22H2"
- **WHEN** the device is processed by DIRE
- **THEN** the `os` JSONB SHALL contain `{"name": "Windows 11", "type": "Windows", "edition": "Enterprise", "version": "22H2"}`

#### Scenario: Linux device with kernel info
- **GIVEN** a device with SNMP sysDescr "Linux 5.15.0-generic"
- **WHEN** the device is processed by DIRE
- **THEN** the `os` JSONB SHALL contain `{"type": "Linux", "kernel_release": "5.15.0-generic"}`

---

### Requirement: OCSF Hardware Info Object

The system SHALL store hardware information as a JSONB `hw_info` column containing:
- `cpu_architecture` (TEXT): CPU architecture (e.g., "x86_64", "arm64")
- `cpu_bits` (INTEGER): CPU bits (32 or 64)
- `cpu_cores` (INTEGER): Number of CPU cores
- `cpu_count` (INTEGER): Number of physical CPUs
- `cpu_speed_mhz` (DOUBLE): CPU speed in MHz
- `cpu_type` (TEXT): CPU model name
- `ram_size` (BIGINT): Total RAM in bytes
- `serial_number` (TEXT): Device serial number
- `chassis` (TEXT): Chassis type
- `bios_manufacturer` (TEXT): BIOS manufacturer
- `bios_ver` (TEXT): BIOS version
- `bios_date` (TEXT): BIOS release date
- `uuid` (TEXT): Hardware UUID

#### Scenario: Server with hardware inventory
- **GIVEN** a server device with hardware info from sysmon agent
- **WHEN** the device is processed by DIRE
- **THEN** the `hw_info` JSONB SHALL contain CPU, RAM, and serial number fields

---

### Requirement: OCSF Temporal Fields

The system SHALL track device lifecycle timestamps:
- `first_seen_time` (TIMESTAMPTZ): When device was first discovered
- `last_seen_time` (TIMESTAMPTZ): When device was last observed
- `created_time` (TIMESTAMPTZ): When device record was created
- `modified_time` (TIMESTAMPTZ): When device record was last modified

#### Scenario: New device discovery
- **GIVEN** a new device discovered via sync integration ingestion or manual inventory entry (non-sweep)
- **WHEN** the device is processed by DIRE
- **THEN** `first_seen_time`, `created_time`, and `last_seen_time` SHALL be set to the discovery timestamp
- **AND** `modified_time` SHALL be set to the current timestamp

#### Scenario: Device re-sighting
- **GIVEN** an existing device sighted again via network sweep
- **WHEN** the device update is processed by DIRE
- **THEN** `last_seen_time` and `modified_time` SHALL be updated
- **AND** `first_seen_time` and `created_time` SHALL remain unchanged

---

### Requirement: OCSF Risk and Compliance Fields

The system SHALL store risk and compliance status:
- `risk_level_id` (INTEGER): Normalized risk level (0=Info, 1=Low, 2=Medium, 3=High, 4=Critical, 99=Other)
- `risk_level` (TEXT): Risk level caption
- `risk_score` (INTEGER): Numeric risk score from source system
- `is_managed` (BOOLEAN): Device is managed by MDM/endpoint management
- `is_compliant` (BOOLEAN): Device meets compliance requirements
- `is_trusted` (BOOLEAN): Device is trusted for network access

#### Scenario: High-risk device from Armis
- **GIVEN** a device with Armis risk score 85
- **WHEN** the device is processed by DIRE
- **THEN** `risk_score` SHALL be 85
- **AND** `risk_level_id` SHALL be 3 (High) based on score threshold
- **AND** `risk_level` SHALL be "High"

#### Scenario: Managed compliant device
- **GIVEN** a device flagged as managed and compliant in NetBox
- **WHEN** the device is processed by DIRE
- **THEN** `is_managed` SHALL be TRUE
- **AND** `is_compliant` SHALL be TRUE

---

### Requirement: OCSF Network Interfaces Array
The system SHALL treat `ocsf_devices.network_interfaces` as a non-canonical cache and SHALL NOT depend on it for interface presentation.

#### Scenario: Interface presentation uses SRQL
- **GIVEN** a device with interface observations stored in the time-series table
- **WHEN** the device details UI requests interfaces
- **THEN** the UI SHALL query SRQL `in:interfaces` and NOT rely on `ocsf_devices.network_interfaces`

### Requirement: OCSF Device Export

The system SHALL provide an API endpoint to export device inventory in OCSF-compliant JSON format.

#### Scenario: Export all devices
- **GIVEN** a user with appropriate permissions
- **WHEN** they request `GET /api/devices/ocsf/export`
- **THEN** the response SHALL be a JSON array of OCSF Device objects
- **AND** each object SHALL conform to OCSF v1.7.0 Device schema

#### Scenario: Export filtered by type
- **GIVEN** a user requesting only router devices
- **WHEN** they request `GET /api/devices/ocsf/export?type_id=12`
- **THEN** the response SHALL contain only devices with `type_id = 12`

#### Scenario: Export with time range
- **GIVEN** a user requesting devices seen in the last 24 hours
- **WHEN** they request `GET /api/devices/ocsf/export?last_seen_after=<timestamp>`
- **THEN** the response SHALL contain only devices with `last_seen_time` >= the specified timestamp

---

### Requirement: DIRE Identity Resolution Integration

The system SHALL use DIRE's existing `device_identifiers` table for identity resolution, with `ocsf_devices.uid` set to the canonical device ID that DIRE resolves.

#### Scenario: Device with Armis ID
- **GIVEN** a device with Armis device ID "armis-12345"
- **WHEN** the device is processed by DIRE
- **THEN** DIRE SHALL resolve a deterministic `uid` from the Armis ID via `device_identifiers`
- **AND** the `ocsf_devices` record SHALL be created/updated with that `uid`

#### Scenario: Device identified by MAC
- **GIVEN** a device identified only by MAC address "AA:BB:CC:DD:EE:FF"
- **WHEN** the device is processed by DIRE
- **THEN** DIRE SHALL resolve a deterministic `uid` from the MAC via `device_identifiers`
- **AND** the `ocsf_devices` record SHALL be created/updated with that `uid`

#### Scenario: New device without strong identifier
- **GIVEN** a device discovered via manual inventory entry or integration ingestion (non-sweep) with only IP address
- **WHEN** the device is processed by DIRE
- **THEN** DIRE SHALL generate a new `uid` and register it in `device_identifiers`
- **AND** the `ocsf_devices` record SHALL be created with that `uid` and `type_id = 0` (Unknown)

### Requirement: Sync ingestion transitions emit OCSF events
The system SHALL record OCSF Event Log Activity entries when an integration source sync ingestion starts and finishes.

#### Scenario: Sync ingestion start and finish events
- **GIVEN** a sync ingestion run for an integration source
- **WHEN** the ingestion transitions to running and then completes
- **THEN** the tenant `ocsf_events` table SHALL include start and finish entries
- **AND** the events SHALL include the integration source ID and result

### Requirement: Device Tags Map

The system SHALL store user-defined device tags in `ocsf_devices.tags` as a JSONB map of key/value pairs.

#### Scenario: Persist tag keys and values
- **GIVEN** a user applies tags `env=prod` and `critical` to a device
- **WHEN** the device record is saved
- **THEN** `ocsf_devices.tags` SHALL include `env` with value `"prod"`
- **AND** tags without values SHALL be stored with an empty string value

---

### Requirement: Bulk Tag Application

The system SHALL allow users to apply tags to multiple devices via bulk edit.

#### Scenario: Bulk apply tags to selected devices
- **GIVEN** a user selects multiple devices in the inventory list
- **WHEN** they use the bulk editor to add tags
- **THEN** the selected devices SHALL receive those tags

---

### Requirement: Tags Exposed for Sweep Targeting

The system SHALL expose device tags for sweep group targeting and query evaluation.

#### Scenario: Target devices by tag in sweep group
- **GIVEN** a sweep group targeting rule `tags.env = 'prod'`
- **WHEN** the group is compiled for a sweep config
- **THEN** only devices with `ocsf_devices.tags.env = 'prod'` SHALL be included

### Requirement: Conflict-Safe Sync Upserts
The system SHALL upsert device inventory records for sync updates so concurrent batches do not drop updates when devices already exist.

#### Scenario: Duplicate device across concurrent batches
- **WHEN** two sync batches include updates for the same device UID
- **THEN** device ingestion SHALL complete without duplicate key errors
- **AND** the device record SHALL be updated using the latest ingested fields

### Requirement: Discovery Source Propagation

The system SHALL populate the `discovery_sources` field in `ocsf_devices` with the integration source type(s) that discovered each device.

#### Scenario: Device discovered by Armis integration
- **GIVEN** a device update received from the Armis sync integration with `source: "armis"`
- **WHEN** the device is processed by the SyncIngestor
- **THEN** the `ocsf_devices` record SHALL have `discovery_sources` containing `["armis"]`

#### Scenario: Device discovered by NetBox integration
- **GIVEN** a device update received from the NetBox sync integration with `source: "netbox"`
- **WHEN** the device is processed by the SyncIngestor
- **THEN** the `ocsf_devices` record SHALL have `discovery_sources` containing `["netbox"]`

#### Scenario: Device discovered by multiple sources
- **GIVEN** a device first discovered by Armis with `source: "armis"`
- **AND** the same device is later discovered by NetBox with `source: "netbox"`
- **WHEN** both updates are processed by the SyncIngestor
- **THEN** the `ocsf_devices` record SHALL have `discovery_sources` containing `["armis", "netbox"]`
- **AND** the array SHALL contain no duplicate entries

#### Scenario: Device update with missing source field
- **GIVEN** a device update received without a `source` field
- **WHEN** the device is processed by the SyncIngestor
- **THEN** the `ocsf_devices` record SHALL have `discovery_sources` containing `["unknown"]`

### Requirement: Interface Available Metrics Storage

The system SHALL store discovered available metrics for each interface in a JSONB `available_metrics` column on the `discovered_interfaces` table.

#### Scenario: Store discovered metrics from mapper
- **GIVEN** an interface discovered via SNMP with available metrics
- **WHEN** the interface is ingested via MapperResultsIngestor
- **THEN** the `available_metrics` JSONB column SHALL contain an array of metric objects
- **AND** each metric object SHALL include `name`, `oid`, `data_type`, and `supports_64bit` fields

#### Scenario: Interface with no metric discovery
- **GIVEN** an interface discovered without OID probing (legacy discovery)
- **WHEN** the interface is ingested via MapperResultsIngestor
- **THEN** the `available_metrics` column SHALL be NULL
- **AND** the interface SHALL remain queryable and displayable

#### Scenario: Query interfaces by available metrics
- **GIVEN** interfaces with various available metrics stored
- **WHEN** a query filters interfaces that support ifHCInOctets (64-bit counters)
- **THEN** only interfaces with `available_metrics` containing `supports_64bit: true` for ifInOctets SHALL be returned

### Requirement: Available Metrics Schema

The `available_metrics` JSONB array SHALL contain objects with the following structure:

```json
{
  "name": "ifInOctets",
  "oid": ".1.3.6.1.2.1.2.2.1.10",
  "data_type": "counter",
  "supports_64bit": true,
  "oid_64bit": ".1.3.6.1.2.1.31.1.1.1.6"
}
```

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| name | string | yes | Human-readable metric name (e.g., "ifInOctets") |
| oid | string | yes | SNMP OID in dotted notation |
| data_type | string | yes | One of: "counter", "gauge" |
| supports_64bit | boolean | yes | Whether 64-bit (HC) counter is available |
| oid_64bit | string | no | 64-bit OID if supports_64bit is true |

#### Scenario: Metric with 64-bit support
- **GIVEN** an interface that supports both ifInOctets and ifHCInOctets
- **WHEN** available_metrics is stored
- **THEN** the entry SHALL have `supports_64bit: true` and `oid_64bit` populated

#### Scenario: Metric without 64-bit support
- **GIVEN** an interface that only supports ifInErrors (no 64-bit variant)
- **WHEN** available_metrics is stored
- **THEN** the entry SHALL have `supports_64bit: false` and `oid_64bit` SHALL be omitted or null

### Requirement: UI Metrics Selection

The interface details UI SHALL display available metrics for selection when enabling metrics collection.

#### Scenario: Show available metrics dropdown
- **GIVEN** an interface with `available_metrics` containing ifInOctets, ifOutOctets, ifInErrors
- **WHEN** the user views the interface details page and clicks "Enable Metrics"
- **THEN** a dropdown SHALL show only these three metrics as selectable options

#### Scenario: Indicate 64-bit counter availability
- **GIVEN** an interface with ifInOctets supporting 64-bit counters
- **WHEN** the metrics dropdown is displayed
- **THEN** ifInOctets SHALL be visually marked as supporting 64-bit (e.g., "ifInOctets (64-bit)")

#### Scenario: Handle interfaces without discovered metrics
- **GIVEN** an interface with `available_metrics` set to NULL
- **WHEN** the user views the interface details page
- **THEN** a message SHALL indicate "Metric availability unknown"
- **AND** the user SHALL be offered the option to manually configure OIDs or refresh discovery

### Requirement: Device-level SNMP credential overrides
The system SHALL allow per-device SNMP credential overrides that supersede profile credentials during discovery and polling.

#### Scenario: Persist per-device overrides
- **GIVEN** an admin saves SNMP credentials on a device
- **WHEN** the device is updated
- **THEN** the credentials SHALL be stored encrypted and associated with the device

#### Scenario: Override applied to polling
- **GIVEN** a device with a stored SNMP credential override
- **WHEN** SNMP polling config is generated
- **THEN** the override SHALL be used for that device

### Requirement: Device Dashboard Stats Cards

The system SHALL display summary statistics cards above the devices table on the devices dashboard page.

The stats cards section SHALL include:
- Total Devices card: Shows total device count
- Available Devices card: Shows available count with success styling
- Unavailable Devices card: Shows unavailable count with error styling when > 0
- Device Types card: Shows breakdown of device types (top 5)
- Top Vendors card: Shows breakdown by vendor (top 5)

#### Scenario: Stats cards display on page load
- **GIVEN** a user navigates to the devices dashboard
- **WHEN** the page loads
- **THEN** stats cards SHALL be displayed above the devices table
- **AND** cards SHALL show current statistics via SRQL queries

#### Scenario: Stats cards show loading state
- **GIVEN** a user navigates to the devices dashboard
- **WHEN** statistics are being fetched
- **THEN** stats cards SHALL display skeleton placeholders

#### Scenario: Unavailable devices highlighted
- **GIVEN** there are unavailable devices in the inventory
- **WHEN** the stats cards are displayed
- **THEN** the Unavailable Devices card SHALL use error styling (red tone)
- **AND** the count SHALL be prominently displayed

#### Scenario: Stats cards are clickable filters
- **GIVEN** the stats cards are displayed
- **WHEN** a user clicks on the "Unavailable Devices" card
- **THEN** the devices table SHALL filter to show only unavailable devices

#### Scenario: Stats loaded via parallel SRQL queries
- **GIVEN** the devices dashboard is loading
- **WHEN** stats are fetched
- **THEN** multiple SRQL queries SHALL execute in parallel
- **AND** each card SHALL load independently

### Requirement: Interface Observations Time-Series
The system SHALL store interface observations in a single time-series table covering routers and servers.

Interface observations SHALL include at minimum:
- `timestamp` (TIMESTAMPTZ) - observation time
- `device_id` (TEXT) - canonical device UID
- `device_ip` (TEXT) - device IP at observation time
- `if_index` (INTEGER, nullable) - interface index (SNMP ifIndex)
- `if_name` (TEXT, nullable)
- `if_descr` (TEXT, nullable)
- `if_alias` (TEXT, nullable)
- `if_type` (INTEGER, nullable) - numeric interface type identifier
- `if_type_name` (TEXT, nullable) - human-readable type (e.g., ethernetCsmacd)
- `interface_kind` (TEXT, nullable) - classification (physical, virtual, loopback, tunnel, bridge, etc.)
- `mac` (TEXT, nullable)
- `ip_addresses` (TEXT[] or JSON array)
- `speed_bps` (BIGINT, nullable)
- `mtu` (INTEGER, nullable)
- `admin_status` (INTEGER, nullable)
- `oper_status` (INTEGER, nullable)
- `duplex` (TEXT, nullable)
- `metadata` (JSONB, optional)

#### Scenario: Router interface observation
- **GIVEN** a router discovered by SNMP with `ifType`, speed, and MAC
- **WHEN** mapper publishes interface results
- **THEN** the time-series table SHALL store the observation with type fields, MAC, IPs, and speed

#### Scenario: Server interface observation
- **GIVEN** a Linux server with `eth0` and loopback interfaces
- **WHEN** mapper/sysmon publishes interface results
- **THEN** the time-series table SHALL store both interfaces with `interface_kind` set appropriately

### Requirement: Plugin-discovered camera stream enrichment
The system SHALL persist plugin-discovered camera stream metadata as device enrichment tied to canonical device identity.

#### Scenario: Stream metadata attached to canonical device
- **GIVEN** a plugin result containing a valid `device_enrichment.streams` payload and identity hints
- **WHEN** ingestion resolves the canonical device
- **THEN** the stream metadata SHALL be stored as enrichment for that device
- **AND** previous stream observations from the same source SHALL be updated atomically

### Requirement: Stream authentication metadata without secret leakage
The system SHALL store stream authentication requirements and credential reference IDs without storing plaintext secrets in device inventory or enrichment rows.

#### Scenario: Credential reference stored safely
- **GIVEN** a discovered RTSP stream requiring authentication
- **WHEN** enrichment is persisted
- **THEN** the record SHALL include auth mode and credential reference ID only
- **AND** SHALL NOT include raw usernames or passwords in persisted enrichment payloads

### Requirement: Device UI exposure for discovered streams
The device details experience SHALL expose discovered stream metadata (protocol, endpoint, profile, auth mode, freshness) sourced from enrichment records.

#### Scenario: Device details shows discovered AXIS stream entries
- **GIVEN** a device with current stream enrichment data
- **WHEN** a user opens the device details view
- **THEN** the UI SHALL show stream entries and freshness timestamps
- **AND** it SHALL indicate when credentials are required but not configured

### Requirement: Vendor-Scoped Enrichment Rule Matching
The system SHALL only apply vendor-specific device enrichment rules when the input payload contains evidence that is scoped to that vendor.

#### Scenario: Aruba switch does not match Ubiquiti rule
- **GIVEN** a device payload with Aruba fingerprint signals and no Ubiquiti-specific evidence
- **WHEN** enrichment rules are evaluated
- **THEN** Ubiquiti-specific rules SHALL NOT match
- **AND** the resulting classification SHALL NOT set `vendor_name` to `Ubiquiti`

#### Scenario: Ubiquiti classification still works with explicit evidence
- **GIVEN** a device payload that includes Ubiquiti-specific evidence required by a Ubiquiti rule
- **WHEN** enrichment rules are evaluated
- **THEN** the matching Ubiquiti rule SHALL classify the device with `vendor_name=Ubiquiti`
- **AND** vendor/type output SHALL remain consistent with existing Ubiquiti router/switch/AP expectations

### Requirement: Aruba Switch Classification Guardrail
The system SHALL classify Aruba switch fingerprints as Aruba switch devices when Aruba-specific evidence is present and no higher-priority vendor-specific rule applies.

#### Scenario: Aruba switch fingerprint classification
- **GIVEN** a device payload with Aruba switch fingerprint signals
- **WHEN** enrichment rules are evaluated
- **THEN** the winning rule SHALL set `vendor_name=Aruba`
- **AND** the winning rule SHALL set `type=Switch` and `type_id=10`

### Requirement: Protect plugin-discovered camera enrichment
The system SHALL persist UniFi Protect plugin-discovered camera and stream metadata as device enrichment tied to canonical device identity.

#### Scenario: Protect stream metadata attached to canonical device
- **GIVEN** a plugin result containing valid Protect `camera_descriptors` payloads and identity hints
- **WHEN** ingestion resolves the canonical device
- **THEN** the Protect camera and stream metadata SHALL be stored as enrichment for that device
- **AND** previous observations from the same plugin source SHALL be updated atomically

### Requirement: Protect metadata exposed in device views
The device details experience SHALL expose UniFi Protect-discovered camera stream metadata sourced from enrichment records.

#### Scenario: Device details shows discovered Protect stream entries
- **GIVEN** a device with current Protect camera enrichment data
- **WHEN** a user opens the device details view
- **THEN** the UI SHALL show stream entries and freshness timestamps
- **AND** it SHALL indicate when controller-managed credentials or session bootstrap are required

### Requirement: Management Device Relationship

The system SHALL support a `management_device_id` field on devices to indicate that a device is reachable for management operations (e.g., SNMP polling) through another device rather than directly at its own IP address.

#### Scenario: Device created from discovered interface IP has management device set
- **GIVEN** the mapper discovers interfaces on device `sr:parent` at IP `192.168.1.1`
- **AND** an interface on that device has IP `203.0.113.5`
- **WHEN** DIRE creates a new device record for `203.0.113.5`
- **THEN** the new device SHALL have `management_device_id` set to `sr:parent`

#### Scenario: Device without management device retains direct reachability
- **GIVEN** a device with `management_device_id = nil`
- **WHEN** the system determines how to reach the device
- **THEN** the device's own `ip` field SHALL be used

### Requirement: SNMP identity fields are persisted and surfaced
The system SHALL persist SNMP identity metadata (`snmp_name`, `snmp_owner`, `snmp_location`, `snmp_description`) from normalized discovery signals and surface them in device details.

#### Scenario: SNMP identity metadata appears in device details
- **GIVEN** a discovered device with SNMP identity fields present
- **WHEN** a user opens device details
- **THEN** the UI SHALL display the SNMP identity fields with empty values rendered as not available

### Requirement: Inventory fallback uses SNMP fingerprint when enrichment is missing
The inventory UI SHALL use SNMP fingerprint-based fallback display for vendor/type/model when explicit enrichment output is unavailable.

#### Scenario: Type fallback from SNMP signals
- **GIVEN** a device has no explicit enrichment rule match
- **AND** the SNMP fingerprint indicates routing behavior and known vendor/model clues
- **WHEN** the device is rendered in inventory views
- **THEN** the UI SHALL show a fallback vendor/type/model derived from fingerprint mapping
- **AND** indicate that the displayed values are fallback-derived

### Requirement: Device Soft Delete Tombstones
The system SHALL support soft deletion of devices by recording a tombstone timestamp and deletion metadata instead of removing the record immediately.

#### Scenario: Soft delete records tombstone metadata
- **GIVEN** an admin or operator deletes a device
- **WHEN** the delete action is processed
- **THEN** the device SHALL remain in `ocsf_devices`
- **AND** `deleted_at` SHALL be set
- **AND** `deleted_by` SHALL record the deleting actor (if available)
- **AND** `deleted_reason` SHALL be stored when provided

### Requirement: Inventory Filters Exclude Deleted Devices By Default
The system SHALL exclude tombstoned devices from default inventory reads unless explicitly requested.

#### Scenario: Default reads hide deleted devices
- **GIVEN** a device with `deleted_at` set
- **WHEN** a default device list read is executed
- **THEN** the deleted device SHALL NOT be included

#### Scenario: Include deleted devices on demand
- **GIVEN** a device with `deleted_at` set
- **WHEN** a device list read is executed with `include_deleted = true`
- **THEN** the deleted device SHALL be included

### Requirement: Restore Soft-Deleted Devices
The system SHALL support restoring soft-deleted devices, and every restore, whatever path performs it, SHALL clear tombstone metadata, increment `identity_revision`, and leave a `device_revival_audit` row. A device soft-deleted because it was merged into another device SHALL NOT be restored by discovery.
A device soft-deleted with `deleted_reason` `source_retired` SHALL be restored only by the
corroborated return of its retired source identifier or by an operator, and a device
soft-deleted with `deleted_reason` `seed_released` only by an operator; no sweep, address-only
or MAC-only sighting SHALL restore either. A sweep SHALL restore a tombstone only
when the address it matched answered. It SHALL then restore a `stale_ephemeral` tombstone
whatever the device's discovery sources, and a tombstone with any other permitted reason only
when the device has a discovery source other than the sweep.
No sweep write SHALL change the availability or last-seen time of a tombstone that the sweep
does not restore.

#### Scenario: Restore clears tombstone metadata
- **GIVEN** a device with `deleted_at` set
- **WHEN** an admin or operator restores the device
- **THEN** `deleted_at` SHALL be cleared
- **AND** `deleted_by` and `deleted_reason` SHALL be cleared
- **AND** `identity_revision` SHALL be incremented
- **AND** the device SHALL appear in default inventory reads

#### Scenario: Discovery restores a deleted device
- **GIVEN** a device with `deleted_at` set, a `deleted_reason` other than `merged`, `source_retired` or `seed_released`, and a discovery source other than the sweep
- **WHEN** an integration sync or agent check-in matches the device identity, or a sweep that matches it finds its address answering
- **THEN** the device SHALL be restored automatically
- **AND** `identity_revision` SHALL be incremented
- **AND** availability/last_seen metadata SHALL be updated from the discovery result

#### Scenario: Discovery does not restore a merged-away device
- **GIVEN** a device soft-deleted with `deleted_reason` `merged`
- **WHEN** a sweep, integration sync, or agent check-in matches it
- **THEN** the match SHALL resolve to the device it was merged into
- **AND** the merged-away device SHALL remain deleted

#### Scenario: A sweep restores an expired sweep-only device
- **GIVEN** a device discovered only by sweeps was soft-deleted with `deleted_reason` `stale_ephemeral` while holding address `192.0.2.20`
- **AND** no live device holds `192.0.2.20`
- **WHEN** a sweep finds `192.0.2.20` answering
- **THEN** the device SHALL be restored
- **AND** `identity_revision` SHALL be incremented and a `device_revival_audit` row SHALL record the `stale_ephemeral` tombstone it cleared
- **AND** its availability and last-seen time SHALL be updated from the sweep result

#### Scenario: A sweep does not write to a tombstone it does not restore
- **GIVEN** a device discovered only by sweeps was soft-deleted by an operator while holding address `192.0.2.21`
- **AND** no live device holds `192.0.2.21`
- **WHEN** a sweep finds `192.0.2.21` answering
- **THEN** the device SHALL remain deleted
- **AND** its availability and last-seen time SHALL NOT change

#### Scenario: A sweep that finds the address down does not restore a deleted device
- **GIVEN** a device with a discovery source other than the sweep was soft-deleted by an operator while holding address `192.0.2.22`
- **AND** no live device holds `192.0.2.22`
- **WHEN** a sweep finds `192.0.2.22` not answering
- **THEN** the device SHALL remain deleted
- **AND** its availability and last-seen time SHALL NOT change

#### Scenario: Evidence does not restore a source-retired device
- **GIVEN** a device soft-deleted with `deleted_reason` `source_retired` after its Armis device id 1001 was retired
- **WHEN** a sweep, an address-only sighting or a sighting matching only its MAC `00:00:5e:00:53:01` arrives
- **THEN** the device SHALL remain deleted

#### Scenario: A returning source id restores a source-retired device
- **GIVEN** a device soft-deleted with `deleted_reason` `source_retired` after its Armis device id 1001 was retired
- **WHEN** Armis reports id 1001 again with the archived MAC and hostname
- **THEN** the device SHALL be restored and SHALL hold Armis device id 1001
- **AND** `identity_revision` SHALL be incremented and a `device_revival_audit` row SHALL be written

### Requirement: Device Deletion Authorization
Only admin and operator roles SHALL be permitted to delete devices.

#### Scenario: Viewer cannot delete device
- **GIVEN** a viewer attempts to delete a device
- **WHEN** the delete action is processed
- **THEN** the operation SHALL be rejected

### Requirement: Bulk Device Deletion
The system SHALL support bulk soft deletion for a list of device IDs.

#### Scenario: Bulk delete tombstones multiple devices
- **GIVEN** an admin selects multiple devices
- **WHEN** they perform a bulk delete
- **THEN** each selected device SHALL be soft deleted with tombstone metadata

### Requirement: Rule-Driven Vendor and Type Enrichment
The system SHALL derive device `vendor_name`, `model`, `type`, and `type_id` through configurable enrichment rules that evaluate SNMP and mapper metadata.

#### Scenario: Ubiquiti router disambiguation using sysDescr/sysName
- **GIVEN** a device with ambiguous `sys_object_id` but `sys_descr` or `sys_name` indicating `UDM`
- **WHEN** enrichment rules are applied
- **THEN** `vendor_name` SHALL be set to `Ubiquiti`
- **AND** `type`/`type_id` SHALL be set to `Router`/`12`

#### Scenario: Ubiquiti switch disambiguation using sysName
- **GIVEN** a device with `sys_object_id` shared across platforms and `sys_name` containing `USW`
- **WHEN** enrichment rules are applied
- **THEN** `vendor_name` SHALL be set to `Ubiquiti`
- **AND** `type`/`type_id` SHALL be set to `Switch`/`10`

#### Scenario: Ubiquiti AP classification using sysDescr/sysName
- **GIVEN** a device with `sys_descr` or `sys_name` containing `U6` or `UAP`
- **WHEN** enrichment rules are applied
- **THEN** `vendor_name` SHALL be set to `Ubiquiti`
- **AND** `type` SHALL be set to an AP classification value

### Requirement: Classification Provenance Visibility in Inventory
The system SHALL store and expose enrichment provenance fields for each device classification decision.

#### Scenario: Provenance fields present after enrichment
- **WHEN** a rule classifies a device
- **THEN** `ocsf_devices.metadata` SHALL contain rule provenance fields
- **AND** API/UI reads of device inventory SHALL expose those provenance values

#### Scenario: Classification updated by higher-priority rule
- **GIVEN** an existing classified device
- **WHEN** a higher-priority matching rule is introduced and ingestion reprocesses the device
- **THEN** classification fields SHALL be updated to the new decision
- **AND** provenance SHALL reference the new winning rule

### Requirement: Camera stream inventory uses normalized platform tables
The system SHALL store camera source identifiers and stream profile metadata in dedicated `platform` schema tables linked to canonical device identity rather than relying only on opaque metadata fields in `ocsf_devices`.

#### Scenario: Protect plugin discovers a camera and stream profiles
- **GIVEN** camera discovery identifies a canonical device and one or more vendor stream profiles
- **WHEN** the discovery payload is ingested
- **THEN** the canonical device SHALL remain represented in `ocsf_devices`
- **AND** camera-specific source and stream profile records SHALL be created or updated in dedicated related tables

### Requirement: Camera inventory tracks edge affinity and freshness
The camera inventory model SHALL track which edge agent or gateway can originate a camera stream session and SHALL retain freshness metadata for discovered camera profiles.

#### Scenario: Camera profile becomes stale
- **GIVEN** a camera stream profile was last observed by discovery at an earlier timestamp
- **WHEN** that profile is no longer refreshed within the configured freshness window
- **THEN** the system SHALL mark the profile stale
- **AND** viewer workflows SHALL be able to surface that state before attempting live playback

### Requirement: Source Identity Conflict Diagnostics
The inventory data layer SHALL persist or expose source identity conflicts so operators can distinguish unreachable devices from devices whose identity evidence is unsafe.

#### Scenario: Conflict is recorded for source identity drift
- **GIVEN** identity reconciliation detects that an active device has conflicting source-authoritative identifiers
- **WHEN** the conflict is detected
- **THEN** inventory diagnostics SHALL include the device UID, source type, source identifier values, current IP, current MAC, conflict category, first detected time, and last detected time
- **AND** the conflict SHALL remain visible until repaired or explicitly dismissed

#### Scenario: Conflict diagnostics are not silently purged
- **GIVEN** an unresolved source identity conflict exists
- **WHEN** routine retention or cleanup workers run
- **THEN** the conflict SHALL NOT be silently deleted solely because it is older than 30 days
- **AND** automated workflows SHALL continue treating the affected identity as unsafe until the conflict is resolved

### Requirement: Inventory Repair Audit Trail
The inventory data layer SHALL record audit information for automated or operator-approved repairs of source identity drift.

#### Scenario: Automated metadata repair
- **GIVEN** a device has one typed Armis identifier and stale metadata with a different Armis ID
- **WHEN** repair tooling updates the stale metadata to match the typed identifier
- **THEN** the system SHALL record the prior value, repaired value, repair actor, repair time, and repair reason

#### Scenario: Ambiguous conflict remains unresolved
- **GIVEN** a conflict involves multiple active devices or multiple plausible source identifiers
- **WHEN** repair tooling cannot prove a safe correction
- **THEN** the tool SHALL leave the conflict unresolved
- **AND** it SHALL record why automatic repair was skipped

### Requirement: A device identity can be resolved from an address
The system SHALL expose device identity resolution from an address as a read, without
probing the device or evaluating any check. It SHALL accept a single address and a batch
of addresses, and SHALL apply the same resolution rules as the existing internal resolver:
the address selects the live device that currently holds it, an optional MAC corroborates
it, and no identity is created. The address is evidence of which device holds it now, not a
device identity.

#### Scenario: A known address resolves
- **GIVEN** an address held by exactly one live device in a partition
- **WHEN** a permitted caller resolves that address
- **THEN** the response SHALL carry that device's uid

#### Scenario: Resolving causes no side effects
- **WHEN** an address is resolved
- **THEN** no probe SHALL be started
- **AND** no validation run SHALL be created
- **AND** no device identity SHALL be created

#### Scenario: A corroborating MAC is accepted
- **GIVEN** an address whose device also holds the MAC supplied with it
- **WHEN** the address is resolved
- **THEN** the response SHALL carry that device's uid

#### Scenario: A MAC pointing at another device is a conflict
- **GIVEN** an address that resolves to one device and a MAC held by a different one
- **WHEN** the address is resolved
- **THEN** the outcome SHALL be reported as a conflict
- **AND** it SHALL name both devices
- **AND** it SHALL NOT be reported as a successful resolution

#### Scenario: A MAC unknown to inventory is ignored
- **GIVEN** an address that resolves, and a MAC held by no device
- **WHEN** the address is resolved
- **THEN** the response SHALL carry the address's uid

#### Scenario: An address held by several devices is ambiguous
- **GIVEN** an address held by more than one live device in a partition
- **WHEN** the address is resolved
- **THEN** the outcome SHALL be reported as ambiguous
- **AND** it SHALL name the candidate uids

#### Scenario: An unknown address is not found
- **WHEN** an address held by no device is resolved
- **THEN** the outcome SHALL be reported as not found
- **AND** it SHALL NOT be reported as a server error

#### Scenario: An unusable address is rejected
- **WHEN** a value that is not a valid address is submitted
- **THEN** the request SHALL be rejected as malformed

### Requirement: A batch resolution reports each address independently
A batch resolution SHALL report an outcome for every address submitted, and one address
that cannot be resolved SHALL NOT prevent the others from being reported.

#### Scenario: A mixed batch reports every outcome
- **GIVEN** a batch holding a resolvable address and an unknown one
- **WHEN** the batch is resolved
- **THEN** the resolvable address SHALL carry its uid
- **AND** the unknown address SHALL carry its reason
- **AND** the request SHALL NOT be reported as failed

#### Scenario: Outcomes can be matched to their inputs
- **WHEN** a batch is resolved
- **THEN** each outcome SHALL identify the address it is for

#### Scenario: An over-long batch is refused
- **WHEN** a batch exceeds the supported number of addresses
- **THEN** the request SHALL be rejected
- **AND** the response SHALL state the limit

#### Scenario: A batch entry with no address is refused, not dropped
- **WHEN** a batch holds an entry carrying no address
- **THEN** the request SHALL be rejected as malformed
- **AND** the entry SHALL NOT be silently discarded

#### Scenario: A blank partition means the one the request supplied
- **GIVEN** a batch naming a partition, holding an entry whose own partition is blank
- **WHEN** the batch is resolved
- **THEN** the entry SHALL be resolved within the partition the request named

### Requirement: Resolving an identity is separately authorized
Resolving a device identity SHALL require its own permission, distinct from the permission
to execute a validation run.

#### Scenario: A caller permitted only to resolve may resolve
- **GIVEN** a caller holding the identity resolution permission and not the permission to
  execute validation runs
- **WHEN** it resolves an address
- **THEN** the request SHALL be permitted

#### Scenario: An unpermitted caller is refused
- **GIVEN** a caller holding neither permission
- **WHEN** it resolves an address
- **THEN** the request SHALL be refused
- **AND** it SHALL NOT reveal whether a device exists at that address

#### Scenario: It defaults with the inventory reads it is weaker than
- **WHEN** the permission catalog is upgraded
- **THEN** identity resolution SHALL default to the roles that may already view the device
  inventory
- **AND** it SHALL NOT default to any role that may not

### Requirement: Interface Config Check Results on Devices
The system SHALL record each interface config check verdict on the target device's metadata as a top-level `config_check_<check>` key holding the status and a `config_check_<check>_detail` key holding `checked_at`, `switch`, `interface`, `reason`, and `missing`, using the atomic metadata merge that never creates devices.
Status SHALL be one of `compliant`, `non_compliant`, or `unknown`. A verdict for a device UID that does not exist SHALL be skipped, and a result SHALL NOT write any metadata key outside `config_check_*`.

#### Scenario: Verdict is recorded
- **GIVEN** an existing device `sr:00000000-0000-4000-8000-000000000001`
- **WHEN** a config check result reports check `nac` as `non_compliant` with missing `authentication port-control auto`
- **THEN** the device metadata has `config_check_nac` = `non_compliant` and `config_check_nac_detail.missing` lists the pattern
- **AND** other metadata keys on the device are unchanged

#### Scenario: Verdict is queryable
- **GIVEN** devices with recorded `nac` verdicts
- **WHEN** an operator runs `in:devices metadata.config_check_nac:non_compliant`
- **THEN** only the non-compliant devices are returned

#### Scenario: Unknown device is not created
- **GIVEN** a config check result for a device UID that does not exist
- **WHEN** the result is ingested
- **THEN** no device is created

### Requirement: Software Vulnerability UI Distinguishes Confirmed Candidate Resolved And Stale Evidence

The device Software UI SHALL distinguish confirmed affected vulnerabilities
from unverified candidates and historical/resolved assessments. Confirmed CVE
totals and vulnerability badges SHALL exclude candidates, fixed, not-affected,
unknown, and resolved evidence.

#### Scenario: Confirmed package vulnerability is shown with authority

- **GIVEN** a package has an active confirmed affected assessment
- **WHEN** an operator opens the package vulnerability details
- **THEN** the UI SHALL show the CVE, severity, winning authority, distro/release, disposition, installed version, fixed version when known, and evidence freshness
- **AND** supporting generic and priority feeds MAY be shown without replacing the winning applicability authority

#### Scenario: Candidate is visibly unverified

- **GIVEN** a package has an active candidate assessment
- **WHEN** an operator views the Software tab or package details
- **THEN** the UI SHALL label it as an unverified candidate rather than Active vulnerable
- **AND** it SHALL explain missing distro evidence, stale evidence, conflicting assertions, or unknown NVD environment terms as applicable

#### Scenario: Candidate is excluded from confirmed count

- **GIVEN** a package has confirmed and candidate CVEs
- **WHEN** the Software tab renders vulnerability totals
- **THEN** confirmed active CVE badges and counts SHALL include only active confirmed affected assessments
- **AND** candidate and history counts SHALL be displayed separately when nonzero

#### Scenario: Stale evidence never claims patched state

- **GIVEN** the assertion that formerly confirmed fixed or not affected is stale
- **WHEN** the operator views package details
- **THEN** the UI SHALL show the source and stale as-of state
- **AND** it SHALL NOT state that the package is patched or not affected based on stale authority

### Requirement: Device Risk Uses Only Confirmed Current Affected Matches

Endpoint software risk SHALL be computed only from active confirmed affected
package assessments. Candidate, resolved, fixed, not-affected,
under-investigation, and unknown assessments SHALL contribute zero endpoint
vulnerability risk.

#### Scenario: Candidate does not increase device risk

- **GIVEN** a device has only generic or under-investigation package candidates
- **WHEN** endpoint inventory risk is recomputed
- **THEN** those candidates SHALL contribute zero to the endpoint-inventory risk source
- **AND** they SHALL NOT set package critical, KEV, or severity summary fields

#### Scenario: KEV floor requires confirmed applicability

- **GIVEN** a package/CVE has KEV metadata
- **WHEN** its applicability is candidate, fixed, not affected, or unknown
- **THEN** the KEV risk floor SHALL NOT apply
- **AND** the floor SHALL apply only after the same package/CVE is active confirmed affected

#### Scenario: Last confirmed vulnerability resolves

- **GIVEN** a device has an active endpoint-inventory risk contribution from confirmed affected packages
- **WHEN** the final active confirmed affected assessment transitions away from that state
- **THEN** the endpoint-inventory risk contribution SHALL be resolved or recomputed to zero
- **AND** candidate evidence SHALL remain queryable without keeping the contribution active

### Requirement: Source-Retired Devices Are Hidden By Default
The system SHALL exclude devices marked `source_retired` from default inventory reads, from SRQL device queries that do not ask for retired devices, and from inventory counts. A read that asks for retired devices SHALL include them, and a device's detail view, opened by its uid, SHALL show a marked device together with the time its grace period ends.

#### Scenario: Default reads hide a source-retired device
- **GIVEN** a live device marked `source_retired`
- **WHEN** a default device list read or inventory count is executed
- **THEN** the device SHALL NOT be included

#### Scenario: Retired devices are included on demand
- **GIVEN** a live device marked `source_retired`
- **WHEN** a device list read asks for retired devices
- **THEN** the device SHALL be included and shown as `source_retired`

#### Scenario: A default SRQL query hides a source-retired device
- **GIVEN** a live device marked `source_retired`
- **WHEN** an SRQL `in:devices` query without a retired filter runs
- **THEN** the device SHALL NOT be returned

#### Scenario: The detail view shows a source-retired device
- **GIVEN** a live device marked `source_retired` 2 days ago, with a 7-day grace period
- **WHEN** an operator opens the device by its uid
- **THEN** the device SHALL be shown as `source_retired`
- **AND** the view SHALL show when the device will be deleted

### Requirement: Expiry Holds Source Identifiers Recorded Only In Metadata
The statement that soft-deletes expired ephemeral devices SHALL itself hold, and so never expire, a device whose metadata carries a non-empty agent id, Armis device id, NetBox device id or integration id, whether the value is a JSON string or a JSON number, even when the device has no identifier row and even when the in-memory evidence check does not read the value.

#### Scenario: A metadata-only source id holds the device in the delete
- **GIVEN** expiry is enabled
- **AND** a device unseen past the expiry window has no identifier row and carries Armis device id 1001 only in its metadata
- **WHEN** the soft delete for that device's batch runs, with the in-memory evidence check skipped
- **THEN** the device SHALL NOT be soft-deleted

#### Scenario: A numeric metadata value still holds the device
- **GIVEN** expiry is enabled
- **AND** a device unseen past the expiry window carries the NetBox device id 1001 in its metadata as a JSON number
- **WHEN** the cleanup runs
- **THEN** the device SHALL NOT be soft-deleted

### Requirement: Expiry Reports What It Counts
An ephemeral expiry pass SHALL judge its mass-expiry guard against the number of devices it would expire after both keep checks, and SHALL report, under distinct names, in its result, its log line and its telemetry: the stage-one candidates, the candidates kept by attribute or metadata evidence, the candidates kept by the exclusion query, the eligible devices, the devices expired, and the eligible devices the delete's re-check refused.
A candidate matched by the exclusion query SHALL be counted as kept by the exclusion query,
and any other kept candidate as kept by evidence. A refused pass SHALL report the eligible and
live counts and SHALL state that the override stays set until an operator clears it.

#### Scenario: Held candidates do not trip the guard
- **GIVEN** expiry is enabled with a maximum fraction of 0.5
- **AND** 60 of 100 live devices are stage-one candidates, of which 50 are kept by metadata evidence
- **WHEN** the cleanup runs without the override
- **THEN** the pass SHALL NOT be refused
- **AND** the 10 eligible devices SHALL be expired

#### Scenario: Each count is reported under its own name
- **GIVEN** a pass with 10 stage-one candidates, of which 3 are kept by evidence and 2 match the exclusion query
- **WHEN** the pass completes
- **THEN** it SHALL report 10 candidates, 3 kept by evidence, 2 kept by the exclusion query and 5 eligible
- **AND** the log line and telemetry SHALL carry the same names and values

#### Scenario: A refusal names the eligible count and the persistent override
- **GIVEN** a pass would expire more than the configured fraction of live devices after both keep checks
- **WHEN** the cleanup runs without the override
- **THEN** no device SHALL be expired
- **AND** the refusal SHALL report the eligible and live counts and state that the override stays set until cleared

### Requirement: Missing Vulnerability Checks Are Visible

The device Software UI SHALL show when the vulnerability service is not
configured, has not been reachable and since when, does not accept the key, or the
subscription ended. It SHALL show when the packages of the device have not been
checked, which packages could not be judged and why, and for which kinds of
packages the data is incomplete. It SHALL show what the service remarks about
complete data. It SHALL state that there are no confirmed
vulnerabilities only when every package was checked against complete data.

#### Scenario: Service is not configured

- **GIVEN** no vulnerability service is configured
- **WHEN** an operator opens the Software tab
- **THEN** the page SHALL state that vulnerabilities are not checked
- **AND** it SHALL NOT state that there are no confirmed vulnerabilities

#### Scenario: Service is not reachable

- **GIVEN** the service answered before and is not reachable now
- **WHEN** an operator opens the Software tab
- **THEN** the page SHALL show since when it is not reachable
- **AND** it SHALL show the results of the last check

#### Scenario: Remark about complete data

- **GIVEN** the service has complete data for a kind of package and gives a reason with it, for example that the publisher lists only vulnerabilities that have a fix
- **WHEN** an operator opens the Software tab
- **THEN** the page SHALL show that reason next to the results of the last check

#### Scenario: Packages without data

- **GIVEN** the service could not judge some packages of the device
- **WHEN** an operator opens the Software tab
- **THEN** the page SHALL show how many packages were not checked and why

### Requirement: High-Scale Bulk Camera and Device Import with SRQL Credential Rule Reconciliation
The system SHALL support bulk importing thousands of camera or device records (via CSV/JSON upload in Web-NG and matching API/CLI endpoints) using chunked background upserts, supporting camera-relevant attributes (`ip`, `hostname`, `mac`, `vendor_name`, `model`, `type`, `zone`, `partition`, `tags`), previewing matching SRQL-scoped credential rules, and automatically triggering credential rule reconciliation upon completion.

#### Scenario: Bulk CSV import of 8,000 cameras links automatically to an SRQL credential rule
- **GIVEN** an operator has created an AXIS credential rule at `/settings/networks/credentials` scoped by SRQL target query `in:devices tags.vendor:axis tags.site:site-alpha`
- **WHEN** the operator uploads a CSV containing 8,000 synthetic camera rows tagged `vendor=axis` and `site=site-alpha`
- **THEN** the system processes the import in bounded background chunks with progress and per-row error reporting
- **AND** previews that the batch matches the existing SRQL credential rule
- **AND** enqueues a single coalesced `PluginCredentialRuleReconcileWorker` run upon completion so the imported cameras are materialized onto the matching edge agents automatically

#### Scenario: Unmatched bulk camera import offers direct SRQL rule creation
- **GIVEN** an operator bulk-imports cameras tagged `vendor=axis` and `site=site-beta` with no matching credential rule yet
- **WHEN** the import preview or summary renders
- **THEN** the UI reports zero matching credential rules
- **AND** provides a direct action to `/settings/networks/credentials` pre-populated with the matching SRQL target query for the imported batch

#### Scenario: Bulk import via serviceradar-cli from JSON or CSV
- **GIVEN** an operator prepares a JSON or CSV camera manifest file with host/IP, display name, site/zone, tags, and optional MAC or vendor metadata
- **WHEN** the operator runs `serviceradar-cli devices import --file cameras.json` (or `cameras.csv`) against an authenticated ServiceRadar endpoint
- **THEN** the CLI submits the manifest to the bulk import API in batches of at most 500 devices, prints progress and per-row validation results, and triggers one coalesced reconciliation with its final batch
- **AND** the SRQL credential rule match summary is reported by the Web-NG import preview (task 6.3); the CLI does not report matching rules until that preview's API defines which rule details an importer may see
