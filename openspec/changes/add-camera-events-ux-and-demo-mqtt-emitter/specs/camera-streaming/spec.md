## ADDED Requirements

### Requirement: Vantage Camera Events Navigation and Event Ingestion Status
ServiceRadar Vantage (`/cameras` and `/cameras/:camera_source_id`) SHALL provide direct navigation to camera events and surface each camera's configured event-ingestion mode and MQTT connection status when present in camera source metadata.

#### Scenario: Operator opens camera events from Vantage multiview
- **GIVEN** an operator is viewing `/cameras`
- **WHEN** the Vantage toolbar renders
- **THEN** a `Camera Events` link navigates to `/observability/events` pre-filtered to camera events over `time:last_24h`.

#### Scenario: Operator opens per-camera events and views ingestion status on camera detail
- **GIVEN** an operator opens `/cameras/:camera_source_id` for a camera with `device_uid` and event-ingestion metadata
- **WHEN** the camera detail header renders
- **THEN** an `Events` link navigates to `/observability/events` pre-filtered to that camera's `device_uid` over `time:last_24h`
- **AND** a compact status badge displays the camera's event-ingestion state (`MQTT Connected`, `MQTT Disconnected`, `MQTT Unsupported`, `MQTT Push`, `VAPIX WebSocket`, or `Events Disabled`).
