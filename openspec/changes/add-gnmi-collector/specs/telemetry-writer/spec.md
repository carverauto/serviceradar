## ADDED Requirements

### Requirement: Authorized gNMI projection through the Rust metrics writer
The Rust telemetry writer SHALL consume gNMI MetricBatch messages through the existing sharded METRICS binding, validate the broker-authorized physical route and canonical envelope before projection and reuse the native metrics transform without a per-record lookup.

#### Scenario: Matching route
- **WHEN** a valid batch arrives on the assigned subject with the device's zero-padded v1 block
- **THEN** exactly one matching durable handles it using the partition, collector and inventory device from the subject
- **AND** neither device-supplied names nor agent or partition headers can override that identity
- **AND** the batch emits no SNMP facts or sysmon interface state

#### Scenario: Conflicting or malformed batch
- **WHEN** the route, block, schema, attribution, profile fields or dimensions conflict or carry an empty or trim-changing interface name, a foreign route claims gNMI, or the body is malformed or JSON
- **THEN** the writer produces no metric rows or rule outputs for that message and acknowledges the source only after confirmed dead-letter publication

### Requirement: Native gNMI persistence and replay
The writer SHALL store gNMI points in timeseries_metrics on StarRocks when enabled and CNPG otherwise, preserving native series, counter, rule and replay semantics.

#### Scenario: Store selection and query
- **WHEN** two distinct nonempty, trim-invariant interfaces on the same device report a counter above the double precision integer range
- **THEN** SRQL returns distinct series from the active backend with the exact raw counter metadata, normalized value and device time at store precision
- **AND** the inactive store receives no telemetry rows

#### Scenario: Redelivery after commit
- **WHEN** storage commits but acknowledgement is interrupted
- **THEN** replay preserves series identity and the native conflict policy without duplicate persisted samples
- **AND** the writer acknowledges only after all required writes and downstream publications succeed
