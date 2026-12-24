## 1. Unified Camera Timeline Event Loader & Projection (`serviceradar_core`)
- [x] 1.1 Add a dual-backend bounded camera OCSF event loader (`ServiceRadar.Camera.TimelineEventLoader`) that reads camera-attributed events (`device_uid` / `camera_source_id`) in `[from_us, to_us]` from StarRocks `events` when StarRocks is enabled and CNPG `platform.ocsf_events` otherwise.
- [x] 1.2 Extend `ServiceRadar.Camera.RecordingEventClips` with `:camera_events_loader` support, normalizing MQTT (`mqtt_events`), VAPIX/plugin (`vapix_events`), and Vantage SDK (`camera.analysis.detection`) events into timeline clips with `:camera_event` and `:custom_detection` categories, `source_kind`, `label_key`, `severity_id`, `occurrence_count`, `event_id`, and optional `bbox`.
- [x] 1.3 Implement server-side burst coalescing by `{source_kind, label_key}` within configurable `event_coalesce_gap_us` (default 15s) and return dynamic `label_counts` and `source_counts` facets in `list_page/3`.
- [x] 1.4 Implement server-side filtering in `RecordingEventClips.list_page/3` for `sources`, `muted_sources`, `muted_labels`, and `min_severity`.
- [x] 1.5 Add DB-free unit tests for coalescing, dynamic labels (including custom Vantage SDK PPE detections), severity/source/label filtering, and StarRocks/CNPG backend routing.

## 2. Per-Camera Timeline Visibility Defaults (`serviceradar_core` + `web-ng`)
- [x] 2.1 Add validated per-camera `timeline_visibility` defaults (`muted_labels`, `muted_sources`, `min_severity`) persisted on camera recording settings/metadata with RBAC enforcement.
- [x] 2.2 Ensure timeline muting only filters timeline projection and never suppresses event ingestion, SRQL queries, or alert evaluation.

## 3. Timeline Rail Clustering & Filter Bar UI (`elixir/web-ng`)
- [x] 3.1 Wire `camera_events_loader` into `CameraLive.Recordings` and add URL-persisted filter params (`sources`, `muted_sources`, `muted_labels`, `min_severity`) initialized from per-camera defaults when unset in the URL.
- [x] 3.2 Add a compact timeline event filter bar in `CameraLive.RecordingsComponents` with source-layer toggles (`Visual AI`, `Custom SDK`, `MQTT`, `VAPIX`, `Plugin`), clickable dynamic label mute/unmute chips (showing counts), and a minimum-severity selector (`All`, `Low+`, `Med+`, `High+`), plus a "Save as camera default" action for authorized operators.
- [x] 3.3 Replace silent marker dropping in `build_event_markers/4` with deterministic resolution-aware clustering for both vertical and horizontal timelines, rendering cluster count badges and highest-severity styling with zoom/focus on click.
- [x] 3.4 Render source/severity badges, optional `bbox` frame overlay, and direct `/events/:event_id` links on camera event and custom SDK detection clip cards.
- [x] 3.5 Add DB-free LiveView/component tests covering rail clustering on high-density inputs (e.g., 500+ person detections), label muting, severity filtering, and custom PPE detection rendering.

## 4. Vantage SDK & Developer Documentation (`docs/docs/`)
- [x] 4.1 Document the canonical camera timeline event contract (`camera_analysis_result.v1` + OCSF camera event) with a warehouse PPE compliance detection example in `docs/docs/vantage.md` and `docs/docs/sdks.md`.
- [x] 4.2 Document timeline event filtering, label muting, severity thresholds, burst coalescing, and per-camera timeline defaults in `docs/docs/camera-recording.md`.
