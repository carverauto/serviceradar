## ADDED Requirements

### Requirement: Authorized gNMI projection through the Rust metrics writer
The Rust telemetry writer SHALL consume gNMI MetricBatch messages through the existing sharded METRICS binding, validate the broker-authorized physical route and canonical envelope before projection and reuse the native metrics transform without a per-record lookup.

#### Scenario: Matching route across interface, QoS, optics, and collector metrics
- **WHEN** a valid batch arrives on `metrics.v1.bNNN.gnmi.<partition>.<collector>.<device>` with the device's zero-padded v1 block and carries valid `gnmi.interface.*`, `gnmi.qos.*`, `gnmi.transceiver.*`, or `gnmi.collector.*` metrics
- **THEN** exactly one matching durable handles it using the partition, collector and inventory device from the subject
- **AND** neither device-supplied names nor agent or partition headers can override that identity
- **AND** the batch emits no SNMP facts or sysmon interface state

#### Scenario: Conflicting, unmapped, or malformed batch
- **WHEN** the route, block, schema, attribution, metric family, UCUM unit, or dimensions conflict or carry an empty or trim-changing interface or component key, a foreign route claims gNMI, or the body is malformed or JSON
- **THEN** the writer produces no metric rows or rule outputs for that message and acknowledges the source only after confirmed dead-letter publication

### Requirement: Native gNMI persistence and replay
The writer SHALL store gNMI points in timeseries_metrics on StarRocks when enabled and CNPG otherwise, preserving native series, counter, rule and replay semantics.

#### Scenario: Store selection and query
- **WHEN** two distinct nonempty, trim-invariant interfaces on the same device report a counter above the double precision integer range or RoCEv2 QoS and transceiver DOM metrics
- **THEN** SRQL returns distinct series from the active backend with the exact raw counter metadata, normalized value, UCUM unit metadata and device time at store precision
- **AND** the inactive store receives no telemetry rows

#### Scenario: Redelivery after commit
- **WHEN** storage commits but acknowledgement is interrupted
- **THEN** replay preserves series identity and the native conflict policy without duplicate persisted samples
- **AND** the writer acknowledges only after all required writes and downstream publications succeed

### Requirement: OCSF v1.7.0 gNMI event ingestion through the Rust events transform
The Rust telemetry writer SHALL ingest collector-emitted gNMI OCSF v1.7.0 events encoded as OTLP `common.v1.KeyValueList` protobuf arriving on `events.ocsf.gnmi.v1` or `events.v1.bNNN.ocsf.gnmi` through the sharded EVENTS binding into the native OCSF events table without accepting JSON payloads on binary OTLP collector subjects.

#### Scenario: Valid gNMI OCSF lifecycle, WJH/link-flap, and scan events
- **WHEN** a valid binary OCSF v1.7.0 event arrives on `events.ocsf.gnmi.v1` or `events.v1.bNNN.ocsf.gnmi` for collector lifecycle/fault/gap (`class_uid = 1008`), hardware drop / WJH or `ON_CHANGE` state transition (`class_uid = 4001` or `1008`), or unary `Capabilities` probe (`class_uid = 6007`, `category_uid = 6`) with non-zero `id`, `class_uid`, `category_uid`, `activity_id`, and `type_uid = class_uid * 100 + activity_id`
- **THEN** the writer persists the OCSF event into `TableId::Events` on the active telemetry backend and evaluates downstream rules and projections

#### Scenario: Partition normalization preserves typed fields
- **WHEN** the writer receives the direct route, a valid partitioned route, or its internal normalized name `events.ocsf.gnmi`
- **THEN** it uses the same binary projection, preserving typed values, nested device metadata, observables in array order, and event identity for storage and rules

#### Scenario: Invalid or misrouted OCSF event
- **WHEN** a gNMI event has malformed protobuf, empty, duplicate or out-of-order map keys, missing required OCSF identifiers, or a metric payload, or JSON arrives on a binary gNMI or `events.ocsf.collector.v1` subject
- **THEN** the writer routes the message to dead-letter without persisting malformed event rows
