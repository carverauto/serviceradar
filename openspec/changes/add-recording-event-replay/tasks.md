## 1. Retention
- [x] 1.1 `max_age_seconds` in both runtime configurations, default 30 days in `RecordingEventRelay`
- [x] 1.2 `cameraRecordingEvents.maxAge` rendered into Core and kept authoritative over `core.extraEnv`
- [x] 1.3 Existing stream updated in place by `ensure_stream`
- [x] 1.4 Sizing guidance in `docs/nvr-runtime.md` and the JetStream runbook

## 2. Replay
- [x] 2.1 Migration adding `platform.camera_recording_event_payload` and rewriting the catalog trigger to call it
- [x] 2.2 `RecordingEventReplay` responder on `camera.rpc.recording.replay.v1`, supervised on the coordinator
- [x] 2.3 Window, row and outbox-depth limits; cursor paging
- [x] 2.4 Chart and managed-certificate grants: forwarder publishes, Core subscribes, everyone else denied
- [x] 2.5 Request and reply contract in `docs/nvr-runtime.md`

## 3. Tests
- [x] 3.1 Retention default and overrides at the release configuration boundary
- [x] 3.2 In-place `max_age` update of an existing stream
- [x] 3.3 Replay payloads equal the trigger's, marked as replays, without catalog changes
- [x] 3.4 Paging, quarantine, disabled capture and the busy limit
- [x] 3.5 Grant coverage in the chart permission tests and the Compose credential negative controls
