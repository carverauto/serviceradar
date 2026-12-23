# Change: Unified Camera Timeline Events, SDK Event Integration, and Timeline Noise Controls

## Why
Today the camera recording timeline (`/cameras/:camera_source_id/recordings`) only projects hardcoded visual frame detection categories (`:person`, `:vehicle`, `:animal`, `:package`, `:motion`) from `visual_frames_loader` plus `:recording` fallback segments. Camera-originated OCSF events -- including native NATS MQTT events (`AxisMqttEvents`), VAPIX/ONVIF/Protect plugin events (`EventIngestor`), and custom detections written with the Vantage SDK or Solution Packs (such as warehouse PPE compliance, safety-zone alerts, or ALPR reads via `AnalysisResultIngestor`) -- already land in the unified OCSF event store with camera attribution (`device.uid` / `metadata.camera_source_id`), yet never appear on the video timeline.

At the same time, projecting every raw detection or camera event 1:1 onto a vertical or horizontal video timeline makes busy cameras (such as a mall entrance constantly seeing people or motion) illegible. Operators need interactive source/label/severity filtering, burst coalescing, resolution-aware rail clustering, and per-camera timeline visibility defaults so high-signal events (such as PPE violations or tampering) stay prominent while high-volume chatter stays out of the way.

## What Changes
- **Unified Camera Timeline Event Projection (`ServiceRadar.Camera.RecordingEventClips`)**:
  - Extend `RecordingEventClips` with a `camera_events_loader` (backed by StarRocks `events` when enabled, CNPG `platform.ocsf_events` otherwise, matching the single-telemetry-store rule) that queries camera-attributed OCSF events for the camera's `device_uid` / `camera_source_id` within `[from_us, to_us]`.
  - Normalize MQTT events (`log_name: "mqtt_events"`), VAPIX/plugin events (`log_name: "vapix_events"`), and Vantage SDK / custom analysis detections (`log_name: "camera.analysis.detection"` or `camera_analysis_result.v1`) into a single timeline event clip/marker shape carrying `source_kind` (`:visual_ai | :mqtt | :vapix | :vantage_sdk | :plugin`), dynamic `label` / `event_type` (for example `"PPE Missing"`, `"VMD Motion"`, `"Tampering"`), `severity_id`, `confidence`, optional `bbox` overlay, `attributes`, and `event_id` link to `/events/:id`.
  - Remove the hardcoded 4-category ceiling so any developer-defined Vantage SDK detection label renders automatically on the timeline without core UI code changes.
- **Timeline Noise Control and Legibility (`RecordingEventClips` + `CameraLive.Recordings` + `RecordingsComponents`)**:
  - **Interactive timeline filters**: Add source-layer toggles (`Visual AI`, `Custom SDK`, `MQTT`, `VAPIX`, `Plugin`), dynamic label mute/include chips (for example hiding `Person` and `Motion` on a busy mall camera while keeping `PPE Missing` and `Tampering` visible), and a minimum-severity filter (`All`, `Low+`, `Med+`, `High+`), persisted in URL query parameters.
  - **Server-side burst coalescing**: Coalesce repeated events sharing `(source_kind, label)` within a configurable gap (default 15 seconds) into a single timeline span with `occurrence_count`, `start_us`, `end_us`, and `peak_ts_us`.
  - **Resolution-aware rail clustering**: Replace silent dropping in `build_event_markers/4` with deterministic viewport bucketing that merges adjacent markers within the minimum visual gap into a weighted cluster marker displaying the cluster count and highest severity, expanding/zooming when clicked.
  - **Per-camera timeline visibility defaults**: Support optional per-camera `timeline_visibility` preferences (muted labels, muted source kinds, default minimum severity) stored in `camera_sources.metadata["timeline_visibility"]` so high-traffic cameras open cleanly by default while keeping all raw events searchable in `/observability/events` and SRQL.
- **Developer & Vantage SDK Event Ergonomics (`AnalysisResultIngestor`, HTTP/JetStream ingest, `docs/docs/`)**:
  - Document and standardize the single canonical camera event contract (`camera_analysis_result.v1` / OCSF camera event) so a developer building a custom detector (such as a warehouse PPE detector) emits one event and automatically receives both a timeline marker/clip and a system-wide OCSF event/alert.
  - Add a complete warehouse PPE compliance walkthrough and timeline filtering guide in `docs/docs/vantage.md`, `docs/docs/camera-recording.md`, and `docs/docs/sdks.md`.

## Impact
- Affected specs: `camera-streaming`, `observability-signals`
- Affected code:
  - `elixir/serviceradar_core/lib/serviceradar/camera/recording_event_clips.ex`
  - `elixir/serviceradar_core/lib/serviceradar/camera/timeline_event_loader.ex`
  - `elixir/serviceradar_core/lib/serviceradar/camera/timeline_visibility.ex`
  - `elixir/serviceradar_core/lib/serviceradar/camera/inventory_ingestor.ex`
  - `elixir/serviceradar_core/lib/serviceradar/camera/analysis_contract.ex`
  - `elixir/serviceradar_core/lib/serviceradar/camera/analysis_result_ingestor.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/camera_live/recordings.ex`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/camera_live/recordings_components.ex`
  - `elixir/web-ng/assets/js/hooks/CameraTimelinePlayer.js`
  - `docs/docs/vantage.md`, `docs/docs/camera-recording.md`, `docs/docs/sdks.md`
