## ADDED Requirements

### Requirement: Unified Projection of Camera OCSF Events and Custom Vantage SDK Detections onto Recording Timelines
`ServiceRadar.Camera.RecordingEventClips` and the recording timeline (`/cameras/:camera_source_id/recordings`) SHALL project camera-attributed OCSF events -- including native NATS MQTT events (`log_name: "mqtt_events"`), VAPIX/ONVIF/Protect plugin events (`log_name: "vapix_events"`), and custom detections emitted via `AnalysisResultIngestor` / Vantage SDK (`log_name: "camera.analysis.detection"`) -- onto the camera's timeline alongside visual detection frames without requiring hardcoded category allowlists.

#### Scenario: Custom Vantage SDK PPE detection appears on both the timeline and Observability Events
- **GIVEN** a custom Vantage SDK worker emits a `camera_analysis_result.v1` detection with `detection.kind: "ppe_violation"`, `detection.label: "PPE Missing: Hard Hat"`, and optional `bbox` for a recorded camera
- **WHEN** `AnalysisResultIngestor` ingests the result and an operator opens `/cameras/:camera_source_id/recordings` covering `observed_at`
- **THEN** the detection is persisted as an OCSF event (`log_name: "camera.analysis.detection"`) visible in `/observability/events` and SRQL
- **AND** `RecordingEventClips` projects a clickable `:custom_detection` timeline marker and clip card carrying the dynamic label `"PPE Missing: Hard Hat"`, `source_kind: :vantage_sdk`, `event_id` link to `/events/:id`, and `bbox` overlay when selected.

#### Scenario: Native NATS MQTT camera event projects onto the camera recording timeline
- **GIVEN** an Axis camera or demo replayer publishes an MQTT event processed by `AxisMqttEvents` and attributed to a camera's `device_uid`
- **WHEN** an operator views `/cameras/:camera_source_id/recordings` for that time window
- **THEN** the event appears as a `:camera_event` timeline marker and clip card with `source_kind: :mqtt`, its normalized Axis topic/label, severity, and a seek target matching the event timestamp.

#### Scenario: Active telemetry backend is respected without dual reads
- **GIVEN** `STARROCKS_ENABLED` is `true` (or `false`)
- **WHEN** `RecordingEventClips` loads camera-attributed OCSF events for a timeline window
- **THEN** it reads exclusively from StarRocks `events` when StarRocks is enabled and exclusively from CNPG `platform.ocsf_events` when StarRocks is disabled, bounded to the requested `[from_us, to_us]` window and a deterministic per-query row limit.

### Requirement: Timeline Event Noise Control via Filtering, Coalescing, Clustering, and Per-Camera Defaults
The camera recording timeline SHALL keep vertical and horizontal timelines legible on high-traffic cameras by providing interactive source/label/severity filters, server-side burst coalescing, resolution-aware rail clustering, and optional per-camera visibility defaults.

#### Scenario: Operator mutes high-frequency Person detections while keeping custom PPE alerts visible
- **GIVEN** a busy camera window contains hundreds of `person` detections alongside `PPE Missing: Hard Hat` custom SDK detections and `Tampering` MQTT events
- **WHEN** the operator mutes the `person` label chip (or sets `muted_labels=person` / `min_severity=3`)
- **THEN** `person` markers and clips are excluded from the timeline rail and Detections & Clips strip
- **AND** `PPE Missing: Hard Hat` and `Tampering` remain pinned and clickable
- **AND** the filter state is preserved in the URL without deleting or suppressing any underlying OCSF events in `/observability/events`.

#### Scenario: High-density bursts coalesce into spans and cluster cleanly on the rail
- **GIVEN** a camera receives 40 repeated `motion` events within 60 seconds and 300 events across a 1-hour timeline window
- **WHEN** `RecordingEventClips` builds clips and `RecordingsComponents` builds vertical/horizontal rail markers
- **THEN** repeated events sharing `{source_kind, label_key}` within the coalesce gap merge into a single span carrying `occurrence_count`
- **AND** adjacent markers within the minimum visual rail gap merge into a weighted cluster marker displaying the cluster count and highest severity rather than stacking overlapping ticks or silently dropping events.

#### Scenario: Per-camera timeline visibility defaults apply automatically on load
- **GIVEN** an authorized operator saves `timeline_visibility` defaults (such as `muted_labels: ["person", "motion"]`, `min_severity: 2`) for a high-traffic camera
- **WHEN** any operator subsequently opens `/cameras/:camera_source_id/recordings` without explicit filter query params
- **THEN** the saved visibility defaults are applied automatically
- **AND** the operator can still temporarily unmute or override filters for the current session via the timeline filter bar.
