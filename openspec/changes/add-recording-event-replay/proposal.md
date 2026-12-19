# Change: Configurable recording event retention and catalog replay

## Why

Recording block events reach `CAMERA_RECORDING_EVENTS` through a transactional
outbox whose row is deleted once JetStream acknowledges the event. The stream
kept events for a fixed seven days and discards the oldest at its byte cap. A
downstream consumer, such as the receipt connector, may hold events back on
purpose, for example while its profile is not enabled yet or during a long
outage. Once the stream discards those events nothing can deliver them again,
so their recordings never get a receipt, even though
`platform.camera_recording_catalog` still holds every entry. Edge data must be
delivered again, never silently lost.

## What Changes

- **Retention.** The stream's `max_age` becomes configurable through runtime
  configuration (`SERVICERADAR_JS_CAMERA_RECORDING_EVENTS_MAX_AGE`, whole seconds
  or days with a `d` suffix) and the chart value `cameraRecordingEvents.maxAge`.
  The default, 30 days, lives in Core. Core updates an existing stream in place.
  Sizing guidance for `maxBytes` is documented, because at the default sizes
  the byte cap is reached before the age.
- **Replay.** Core answers `camera.rpc.recording.replay.v1` requests. A request
  carries a consumer-generated request ID and names one event type and a
  window of at most 90 days. Core re-queues up to
  500 outbox events per request from the catalog, built by the same database
  function as the trigger, marked `"replay": true` with the request ID, and returns a cursor for
  the next page. The trigger, replay and any later backfill share one payload
  function, `platform.camera_recording_event_payload`.
- **Grants.** Only the recording-event forwarder identity may send replay
  requests and only Core may receive them. Every other built-in identity and
  every managed certificate whose publish or subscription patterns reach the
  subject is denied it.

## Impact

- Affected specs: `camera-recording-events` (added requirements). The pending
  `add-recording-and-audit-event-streams` delta no longer fixes a seven-day
  `max_age`.
- Affected code: `ServiceRadar.Camera.RecordingEventRelay`, the new
  `ServiceRadar.Camera.RecordingEventReplay`, a migration that adds the payload
  function and rewrites the catalog trigger to call it, a separate migration
  that builds the archive replay index concurrently, both `runtime.exs`
  files, `ServiceRadar.NATS.ManagedCertificateAuthorization`, and the chart's
  core environment and NATS static users.
- Consumers see the additive `replay` and `replay_request_id` fields on replayed events only.
