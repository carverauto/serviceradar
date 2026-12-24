# Design: Unified Camera Timeline Events and Noise Controls

## Architectural Principles

1. **One Event Emission -> Two Surfaces (Timeline + Observability)**
   - Every camera event producer already targets OCSF `events` via NATS JetStream (`AxisMqttEvents`, `EventIngestor`, `AnalysisResultIngestor`).
   - Rather than creating a second timeline-only database table that developers must write to separately, `RecordingEventClips` reads camera-attributed OCSF events from the active telemetry store (StarRocks `events` when `STARROCKS_ENABLED=true`, CNPG `platform.ocsf_events` otherwise) using a bounded window query scoped to `device.uid` (and `metadata.camera_source_id` when present).
   - This obeys the JetStream-first and single-telemetry-store invariants: StarRocks deployments read StarRocks exclusively; CNPG-only deployments read CNPG exclusively.

2. **Extensible Event Clip Shape (No Hardcoded Category Ceiling)**
   - Keep existing built-in `:person`, `:vehicle`, `:animal`, `:package`, `:motion`, and `:recording` categories intact for backwards compatibility.
   - Add two first-class timeline categories for OCSF-backed camera events:
     - `:camera_event` -- camera/device-originated events (`source_kind: :mqtt | :vapix | :plugin`, e.g., Axis VMD, motion, digital input, tampering, storage disruption).
     - `:custom_detection` -- Vantage SDK / Solution Pack / analysis worker detections (`source_kind: :vantage_sdk`, e.g., `PPE Missing`, `Hard Hat`, `Forklift Zone`, `ALPR`).
   - Every clip/marker carries a normalized `label` (display text), `label_key` (slug for stable filtering/muting, e.g., `"ppe_missing"`, `"person"`, `"vmd"`), `source_kind`, `severity_id` (`1..6`), `occurrence_count`, optional `event_id` (linking directly to `/events/:event_id`), optional `bbox`, and `catalog_entry_id` (the covering `RecordingCatalogEntry`, if footage exists at that timestamp; events without covering footage still render on the timeline with `copy_state: :no_recording` so operators never miss an alert during a recording gap).

3. **Three-Layer Noise Control for Busy Cameras**
   - **Layer 1: Server-side burst coalescing**
     - Group OCSF events for the camera by `{source_kind, label_key}` and coalesce consecutive events within `event_coalesce_gap_us` (default `15_000_000` us / 15s) into a single span (`start_us`, `end_us`, `peak_ts_us`, `max_severity_id`, `occurrence_count`, `representative_event_id`).
     - Bounded per-window event fetch (`max_events`, default `2_000`, capped at `5_000`, ordered by `time DESC`, excluding internal `camera.relay.*` control events) prevents unbounded scans on high-chatter cameras.
   - **Layer 2: Interactive timeline filters (URL-persisted)**
     - Filter parameters supported by `RecordingEventClips.list_page/3` and `/cameras/:camera_source_id/recordings`:
       - `sources`: comma-separated active source layers (`visual_ai`, `mqtt`, `vapix`, `vantage_sdk`, `plugin`)
       - `muted_sources`: comma-separated muted source layers
       - `muted_labels`: comma-separated `label_key` values to exclude from the rail and clips strip (for example `muted_labels=person,motion`)
       - `min_severity`: minimum OCSF `severity_id` (`0` = All, `2` = Low+, `3` = Med+, `4` = High+)
     - Dynamic label facet counts returned in `list_page/3` (`label_counts: [%{label_key, label, source_kind, category, count, max_severity_id}]`) allow the UI to render clickable mute/filter chips for whatever labels exist in the window (including newly deployed Vantage SDK PPE labels) without hardcoding them.
   - **Layer 3: Resolution-aware rail clustering**
     - Replace the current silent-drop loop in `RecordingsComponents.build_event_markers/4` with deterministic proximity bucketing (`min_gap` of `5.5%` on the vertical rail and up to `24` buckets in `cluster_dense_scrubber_events/3` on the horizontal scrubber). On long (`> 2m`) playback windows in `CameraTimelinePlayer.js`, non-motion scrubber merge gaps scale with duration (`1.5%` gap, `3%` max span) so sparse bursts never chain into a solid bar, and dense `timed_label` metadata markers bucket into at most `24` compact (`6px`, `0.7%` min-width) ticks carrying occurrence counts in tooltips.
     - Adjacent vertical rail markers within `min_gap` merge into a single cluster marker carrying `merged_count` (number of rail markers merged), `cluster_count` (total occurrences, displayed with a `99+` badge cap when `cluster_count > 99`), `max_severity_id`, `labels` summary, and `range_start_us..range_end_us`. Clicking a single marker (`merged_count == 1`) opens its clip modal; clicking a cluster marker (`merged_count > 1`) zooms the timeline window around that cluster so every event remains reachable without overlapping ticks.
   - **Per-camera default visibility preferences**
     - Store optional `timeline_visibility` defaults (`muted_labels`, `muted_sources`, `min_severity`) on per-camera recording settings (or `camera_sources.metadata["timeline_visibility"]` via an authorized operator update action) so an operator can mute `person` and `motion` once for a high-traffic mall camera and have the clean view apply on every subsequent open, while explicit URL query params still override per-session.
     - Muting on the timeline never suppresses event ingestion, SRQL queries, or alert rule evaluation.

4. **Developer Contract for Vantage SDK Custom Detections (PPE Example)**
   - A developer writing a warehouse PPE compliance package with the Vantage SDK emits a standard `camera_analysis_result.v1` payload (via `AnalysisResultIngestor` / JetStream / Vantage worker bridge):
     ```json
     {
       "schema": "camera_analysis_result.v1",
       "relay_session_id": "00000000-0000-0000-0000-000000000010",
       "branch_id": "ppe-compliance",
       "worker_id": "vantage-ppe-detector",
       "camera_source_id": "00000000-0000-0000-0000-000000000001",
       "camera_device_uid": "sr:cam-warehouse-01",
       "observed_at": "2030-05-01T14:22:10Z",
       "detection": {
         "kind": "ppe_violation",
         "label": "PPE Missing: Hard Hat",
         "confidence": 0.94,
         "severity_id": 4,
         "bbox": {"x": 0.41, "y": 0.18, "w": 0.12, "h": 0.28},
         "attributes": {"zone": "aisle-4", "missing_items": ["hard_hat"]}
       }
     }
     ```
   - `AnalysisResultIngestor` persists it as an OCSF event (`log_name: "camera.analysis.detection"`, `device.uid: "sr:cam-warehouse-01"`, `metadata.camera_source_id`, `metadata.detection_kind`, `metadata.detection_label`, `unmapped.detection.bbox`), and `RecordingEventClips` immediately projects `"PPE Missing: Hard Hat"` onto the camera's timeline with its bounding-box overlay and `/events/:id` detail link.
