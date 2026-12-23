## ADDED Requirements

### Requirement: Axis Camera Descriptors Always Report Effective Event Mode
The Axis camera Wasm plugin SHALL include `event_mode` (`pull_websocket`, `mqtt_push`, or `disabled`) in every emitted camera descriptor's `metadata` map so control-plane inventory and Vantage UI can accurately report how events are collected for each camera regardless of mode.

#### Scenario: Pull WebSocket or Disabled camera descriptor includes event_mode metadata
- **GIVEN** an Axis camera target is polled with `event_mode` set to `pull_websocket` or `disabled`
- **WHEN** the plugin builds camera descriptors for inventory ingestion
- **THEN** each descriptor's `metadata["event_mode"]` is set to the camera's effective `event_mode`
- **AND** MQTT-specific status fields (`mqtt_client_state`, `mqtt_connection_status`, `mqtt_api_supported`, `mqtt_reconciled`) remain populated only when `event_mode` is `mqtt_push`.

#### Scenario: Pull WebSocket camera with event collection off reports disabled
- **GIVEN** an Axis camera target is polled with `event_mode` set to `pull_websocket` (or unset) and `collect_events` set to `false`
- **WHEN** the plugin builds camera descriptors for inventory ingestion
- **THEN** each descriptor's `metadata["event_mode"]` is `disabled`, because no events are collected for that camera.
