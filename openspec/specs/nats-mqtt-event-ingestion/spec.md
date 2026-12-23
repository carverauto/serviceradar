# nats-mqtt-event-ingestion Specification

## Purpose
TBD - created by archiving change add-wasm-fleet-scale-and-mqtt-event-ingestion. Update Purpose after archive.
## Requirements
### Requirement: NATS Native MQTT Listener
The system SHALL support enabling NATS Server's built-in MQTT 3.1.1 listener on both the cluster hub (`helm/serviceradar/templates/nats.yaml`) and edge NATS leaf nodes, bridged directly into JetStream with TLS enabled by default.

#### Scenario: MQTT listener disabled by default
- **GIVEN** default Helm chart values with `nats.mqtt.enabled` unset or `false`
- **WHEN** the NATS StatefulSet and Service templates are rendered
- **THEN** no MQTT listener block or MQTT Service port is rendered

#### Scenario: TLS MQTT listener enabled on hub or edge leaf
- **GIVEN** `nats.mqtt.enabled: true` with TLS certificates configured
- **WHEN** the NATS configuration is rendered
- **THEN** `nats-server.conf` includes an `mqtt` block listening on TLS port `8883` (or configured port) backed by JetStream and bounded by an explicit `max_payload` limit

### Requirement: MQTT Client Authentication and Subject Isolation
The system MUST authenticate every MQTT client connection — supporting CNPG-managed username/password MQTT credentials over TLS by default and opt-in mTLS client certificates mapped through the NATS certificate authorization callout — and MUST enforce publish-only subject isolation so device MQTT identities cannot subscribe to internal NATS subjects or publish outside their scoped vendor/site ingress prefix.

#### Scenario: Authenticated camera publishes to scoped ingress topic
- **GIVEN** an authenticated AXIS camera client authorized for site `site-alpha`
- **WHEN** the camera publishes a JSON event to MQTT topic `mqtt/events/axis/site-alpha/cam-001/motion`
- **THEN** NATS admits the message onto JetStream subject `mqtt.events.axis.site-alpha.cam-001.motion`

#### Scenario: Camera attempts to subscribe or publish outside ingress prefix
- **GIVEN** an authenticated AXIS camera MQTT client authorized only for `mqtt.events.axis.site-alpha.>`
- **WHEN** the client attempts to subscribe to `>` or publish to `events.alerts`
- **THEN** NATS rejects the operation via its authorization permissions

### Requirement: JetStream MQTT-to-OCSF Event Normalization
The EventWriter pipeline SHALL consume `mqtt.events.axis.>` messages from JetStream, normalize AXIS OS MQTT event payloads into OCSF Event Log Activity records (`log_provider: "axis-camera"`, `log_name: "mqtt_events"`), attribute canonical `device.uid` via `PluginDeviceAttribution`, and persist them to the configured event store (StarRocks `events` when enabled, otherwise CNPG `ocsf_events`).

#### Scenario: AXIS MQTT event persisted as OCSF row
- **GIVEN** a valid synthetic AXIS MQTT JSON event payload published on `mqtt.events.axis.site-alpha.cam-001.tnsaxis_CameraApplicationPlatform`
- **WHEN** `ServiceRadar.EventWriter.Processors.AxisMqttEvents` processes the JetStream batch
- **THEN** an OCSF Event Log Activity row is written with `log_provider: "axis-camera"`, `log_name: "mqtt_events"`, normalized timestamp, severity, event topic metadata, and resolved canonical `device.uid`

#### Scenario: Malformed MQTT payload is dropped safely
- **GIVEN** an invalid or non-JSON payload published on `mqtt.events.axis.site-alpha.cam-001.bad`
- **WHEN** the processor evaluates the batch
- **THEN** the malformed message is rejected with structured diagnostic logging and telemetry without crashing the batch or dropping valid sibling events

### Requirement: Edge Leaf MQTT Aggregation
The system SHALL allow cameras on private site networks to publish MQTT events to a site-local NATS leaf node, which forwards `mqtt.events.>` over its authenticated mTLS leaf connection to the central JetStream cluster without requiring direct camera-to-hub internet egress.

#### Scenario: Private LAN camera reaches central EventWriter via leaf node
- **GIVEN** an edge site with a NATS leaf node configured with an `mqtt` listener and an authenticated leaf uplink to the hub cluster
- **WHEN** a camera on `192.0.2.50` publishes an event to the local leaf node on port `8883`
- **THEN** the message is replicated to the hub `MQTT_EVENTS` JetStream stream and ingested by EventWriter

