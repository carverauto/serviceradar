## ADDED Requirements

### Requirement: Canonical Camera Analysis Event Contract for Timeline and System Observability
Custom detections ingested through `ServiceRadar.Camera.AnalysisResultIngestor` (`camera_analysis_result.v1`) SHALL carry normalized camera attribution (`device.uid`, `metadata.camera_source_id`), detection taxonomy (`metadata.detection_kind`, `metadata.detection_label`, `metadata.detection_confidence`), and optional spatial/structured context (`unmapped.detection.bbox`, `unmapped.detection.attributes`) so a single event emission automatically populates both Observability Events and the Camera Recording Timeline.

#### Scenario: Developer emits a custom detection with camera_source_id and device_uid
- **GIVEN** an external Vantage SDK worker or Solution Pack submits a valid `camera_analysis_result.v1` payload
- **WHEN** `AnalysisResultIngestor.ingest/2` publishes the OCSF event
- **THEN** the resulting OCSF event (`class_uid: 1008`, `log_name: "camera.analysis.detection"`) includes `device.uid`, `metadata.camera_source_id`, `metadata.detection_kind`, `metadata.detection_label`, `metadata.detection_confidence`, and `unmapped.detection`
- **AND** it is immediately queryable in SRQL (`in:events log_name:camera.analysis.detection`) and projectable onto the owning camera's timeline.
