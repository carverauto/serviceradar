# axis-camera-plugin Specification

## Purpose
TBD - created by archiving change add-axis-vapix-wasm-plugin. Update Purpose after archive.
## Requirements
### Requirement: Axis TinyGo/WASM plugin package
The system SHALL provide an AXIS camera plugin package implemented in TinyGo under `go/cmd/wasm-plugins/axis` that runs in the existing ServiceRadar WASM runtime.

#### Scenario: Axis plugin package is buildable
- **GIVEN** the ServiceRadar repository checkout
- **WHEN** a developer builds the AXIS plugin package
- **THEN** the build produces a WASM artifact and manifest compatible with `serviceradar.plugin_result.v1`

### Requirement: VAPIX capability and inventory collection
The AXIS plugin SHALL interrogate VAPIX device/capability endpoints and report normalized camera inventory metadata.

#### Scenario: Device metadata retrieved successfully
- **GIVEN** valid AXIS credentials and reachable camera endpoint
- **WHEN** the plugin runs
- **THEN** it SHALL collect model, firmware, serial, and capability metadata
- **AND** include normalized values in plugin result details and enrichment payloads

### Requirement: Stream discovery and normalization
The AXIS plugin SHALL discover camera streams from VAPIX APIs and emit normalized stream metadata including protocol and authentication requirements.

#### Scenario: RTSP profiles discovered
- **GIVEN** an AXIS camera exposing stream profiles
- **WHEN** the plugin executes stream discovery
- **THEN** the result SHALL include one or more stream entries with profile identifiers, endpoint metadata, and auth mode

### Requirement: Axis event extraction
The AXIS plugin SHALL collect AXIS camera events and map them to OCSF Event Log Activity records for downstream ingestion, and it SHALL authenticate websocket event collection without embedding operator credentials in the websocket URL.

#### Scenario: Event mapped to OCSF
- **GIVEN** an AXIS camera event notification from the configured event source
- **WHEN** the plugin processes the notification
- **THEN** it SHALL emit a mapped OCSF event with timestamp, severity, and message fields

#### Scenario: Websocket auth avoids credential-bearing URLs
- **GIVEN** valid AXIS credentials and event collection enabled
- **WHEN** the plugin opens the VAPIX websocket event stream
- **THEN** it SHALL send a credential-free websocket URL to the host runtime
- **AND** it SHALL carry authentication in explicit request metadata instead of URL userinfo

### Requirement: Graceful degradation across endpoint variability
The AXIS plugin SHALL continue partial collection when some VAPIX endpoints are unavailable on a camera model/firmware.

#### Scenario: Missing endpoint does not fail entire run
- **GIVEN** a camera firmware that does not expose one optional endpoint
- **WHEN** the plugin runs
- **THEN** the plugin SHALL report partial success with explicit missing-capability notes
- **AND** still submit available metrics and metadata

### Requirement: High-Fanout Fleet Discovery and Batch Polling
The AXIS plugin SHALL support polling multi-hundred to multi-thousand camera batches inside a single assignment by combining `get_target_page`, `http_request_batch`, and `emit_inventory_batch`, while falling back cleanly to sequential `http_request` and inline `submit_result` when running on older agents or single-camera assignments.

#### Scenario: Single assignment sweeps 1,000 AXIS cameras within poll interval
- **GIVEN** an `axis-camera` assignment covering 1,000 synthetic AXIS camera targets on a host supporting `http_request_batch` and `emit_inventory_batch`
- **WHEN** `run_check` executes
- **THEN** the plugin processes targets in bounded pages, issues concurrent VAPIX HTTP batches through the host, streams camera descriptors per page, and submits a compact fleet summary under `pluginMaxPayloadBytes`

#### Scenario: Fallback on agent without batch host functions
- **GIVEN** an `axis-camera` assignment running on an agent that only provides `http_request` and `submit_result`
- **WHEN** `run_check` executes
- **THEN** the plugin falls back to sequential target polling and emits camera descriptors in `submit_result` without crashing

### Requirement: Dual-Mode Axis Event Collection (Pull WebSocket and Push MQTT)
The AXIS plugin SHALL support a configurable `event_mode` selecting between `pull_websocket`, `mqtt_push`, and `disabled` so small or egress-restricted deployments can pull events over VAPIX WebSockets while large fleets can push events to ServiceRadar's native NATS MQTT receiver without holding thousands of pull WebSockets open.

#### Scenario: Pull WebSocket mode preserves VAPIX event streaming
- **GIVEN** `event_mode` is `pull_websocket` (or omitted)
- **WHEN** `run_check` runs with event collection enabled
- **THEN** the plugin collects events from `/vapix/ws-data-stream` using credential-free URLs and maps notifications to OCSF Event Log Activity records

#### Scenario: Push MQTT mode avoids pull WebSockets and checks MQTT status
- **GIVEN** `event_mode` is `mqtt_push`
- **WHEN** `run_check` runs
- **THEN** the plugin SHALL NOT open `/vapix/ws-data-stream` pull WebSocket connections
- **AND** when `manage_camera_mqtt_config` is enabled, it SHALL declaratively reconcile the camera's VAPIX MQTT client configuration toward the configured NATS MQTT endpoint and report MQTT client connection health

#### Scenario: Push MQTT mode degrades cleanly on unsupported firmware
- **GIVEN** `event_mode` is `mqtt_push` and `manage_camera_mqtt_config` is enabled on a camera whose firmware returns HTTP 404 or 405 for `/axis-cgi/mqtt/client.cgi`
- **WHEN** `run_check` runs
- **THEN** the plugin records a non-fatal missing-capability note for that camera and continues inventory discovery for the rest of the fleet

### Requirement: Per-Target Rule Binding Resolution for Inventory and Streaming
The `axis-camera` and `axis-camera-stream` plugins SHALL support consolidated multi-rule envelopes by overlaying `template.rule_bindings[target.credential_rule_id]` onto each target's effective configuration (credentials, scheme, HTTP/RTSP ports, TLS verification, and event/MQTT settings), while falling back to top-level `template` fields when `rule_bindings` or `credential_rule_id` is absent.

#### Scenario: One axis-camera assignment polls cameras with distinct per-rule credentials concurrently
- **GIVEN** a single consolidated `axis-camera` assignment with three cameras (`192.0.2.10`, `192.0.2.11`, `192.0.2.12`) referencing three distinct entries in `template.rule_bindings` with different VAPIX passwords
- **WHEN** `run_check` executes using `http_request_batch` and SHA-256/MD5 Digest authentication
- **THEN** each camera authenticates with its own rule binding's username and password without cross-contaminating Digest HA1 state
- **AND** all three cameras emit healthy inventory descriptors and summary results from the single assignment

#### Scenario: One axis-camera-stream assignment resolves RTSP sources across multiple credential rules
- **GIVEN** a single consolidated `axis-camera-stream` assignment covering cameras matched by different entries in `template.rule_bindings`
- **WHEN** the agent invokes camera source resolution for a specific `vendor_camera_id`
- **THEN** `selectAxisTarget` applies that target's `rule_bindings[credential_rule_id]` overlay before querying VAPIX and returns an RTSP URL authenticated with that camera's rule credentials

#### Scenario: stream_camera resolves the relay camera inside a consolidated assignment
- **GIVEN** a consolidated `axis-camera-stream` assignment whose targets are delivered inline or through `get_target_page`
- **WHEN** `stream_camera` starts with a relay source URL naming one of those cameras
- **THEN** the stream uses that camera's `rule_bindings[credential_rule_id]` credentials
- **AND** when no target or binding matches the relay host, `stream_camera` stops without contacting any camera

#### Scenario: Missing rule binding fails only the affected target
- **GIVEN** a consolidated `axis-camera` assignment where one target references an unknown `credential_rule_id` and two targets reference valid entries in `template.rule_bindings`
- **WHEN** `run_check` executes
- **THEN** the target with the missing binding reports a non-secret configuration error while the two valid targets complete discovery normally

