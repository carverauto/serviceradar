## ADDED Requirements

### Requirement: Agent-routed add-on telemetry
The agent SHALL submit add-on batches under the authenticated `serviceradar.telemetry.batch` edge contract. The agent SHALL stamp the producer type and id before spooling. Core SHALL verify the output grant and attach the authenticated agent and partition to each published record.

#### Scenario: An add-on claims a different identity
- **GIVEN** a native add-on supplies its own identity metadata
- **WHEN** Core projects the batch
- **THEN** source metadata SHALL NOT override the host stamp, authenticated agent, or authorized partition
- **AND** Core SHALL leave unavailable gateway identity fields unset

### Requirement: Add-on telemetry supports idempotent batches
Core SHALL publish OCSF events and logs to JetStream with a message id derived from the edge record id and the original zero-based record index. Core SHALL wait for a successful storage acknowledgement before completing the projection.

#### Scenario: A broker refuses the second publish
- **GIVEN** the event in a batch was stored and the log publish was refused
- **WHEN** the agent's batch is redelivered
- **THEN** the event and log SHALL each keep their own message id and encoded bytes
- **AND** JetStream SHALL deduplicate the event within the stream's duplicate window

### Requirement: Binary add-on and plugin telemetry on JetStream
The agent SHALL spool OCSF events and single log records as protobuf inside the telemetry batch. Core SHALL forward them in binary form to the Rust writer, preserving event identity, observed time, attributes and attested producer information. An SDK accepting structured plugin input SHALL convert it before creating the edge record. An OTLP relay request SHALL remain on its own relay contract.

#### Scenario: PowerDNS reports a DNS activity
- **WHEN** the native PowerDNS add-on reports class 4003
- **THEN** it encodes its event fields as an OTLP KeyValueList and Core publishes the enriched protobuf on `pdns.ocsf`
- **AND** the writer checks the class and projects the event without parsing a JSON transport

#### Scenario: Other OCSF events and edge predictions
- **WHEN** Core forwards an ordinary plugin event or a non-DNS add-on event
- **THEN** it publishes an OTLP KeyValueList on `events.ocsf.collector.v1`
- **AND** edge anomaly verdicts follow `signals.analytics.predictions.edge.<series>` using the same binary encoding and the canonical series key

#### Scenario: A single log record arrives in a telemetry batch
- **WHEN** the event kind is OTEL_LOG
- **THEN** the corresponding `logs.otel.addon` or `logs.otel.plugin` message is an OTLP ExportLogsServiceRequest, including the attested source attributes
- **AND** a JSON message on any of these collector subjects is rejected
