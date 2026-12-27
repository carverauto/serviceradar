## ADDED Requirements

### Requirement: Passive asset classification projection and filtering on devices
The SRQL service SHALL project and allow filtering on `device_class`, `purdue_level`, `vendor_name`, `model`, `firmware_version`, `observed_protocols`, `classification_confidence`, `classification_pack_version`, and `classification_evidence` for `in:devices` queries (backed by `rust/srql/src/models/inventory.rs` and `rust/srql/src/query/devices.rs`).
Filtering MUST preserve the caller's deployment and partition scope and avoid breaking existing Atlas numeric `device_class` bitmap filters that carry OCSF `type_id` values.

#### Scenario: Query unmanaged OT PLCs by class and protocol
- **WHEN** a client executes `in:devices device_class:plc observed_protocols:modbus_tcp classification_confidence:>=70`
- **THEN** SRQL returns only matching devices inside the caller's partition/scope with `device_class`, `purdue_level`, `vendor_name`, `model`, `firmware_version`, `observed_protocols`, `classification_confidence`, `classification_pack_version`, and `classification_evidence` projected

#### Scenario: Empty or unclassified device returns null or empty defaults cleanly
- **WHEN** a client queries a device that has no passive classification metadata
- **THEN** SRQL returns `observed_protocols: []` and null optional classification fields without error
