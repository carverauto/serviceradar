# axis-camera-plugin Specification (Delta)

## ADDED Requirements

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
