## ADDED Requirements

### Requirement: Configurable recording event retention
Core SHALL create and reconcile `CAMERA_RECORDING_EVENTS` with a `max_age` read from `SERVICERADAR_JS_CAMERA_RECORDING_EVENTS_MAX_AGE`, given as whole seconds or as days with a `d` suffix, and SHALL default to 30 days when the value is unset or blank. Core MUST refuse to boot on a malformed value, one shorter than the stream's duplicate window, or one longer than 9223372036 seconds, the longest `max_age` JetStream holds in signed 64-bit nanoseconds. The chart SHALL pass `cameraRecordingEvents.maxAge` only when set, MUST keep it authoritative over `core.extraEnv` and `core.extraEnvValueFrom`, and MUST NOT carry its own default. Core SHALL apply a changed retention to an existing stream in place.

#### Scenario: Default retention
- **WHEN** Core starts with no retention configured
- **THEN** Core sets the stream's `max_age` to 30 days and enforces the configured byte limit

#### Scenario: Longer retention on an existing stream
- **GIVEN** the stream exists with a seven-day `max_age` and stored events
- **WHEN** Core starts with `cameraRecordingEvents.maxAge: 45d`
- **THEN** Core updates the stream's `max_age` to 45 days in place, keeping its other limits and stored events

#### Scenario: Retention outside the stream's limits
- **WHEN** the configured retention is less than 120 seconds or more than 9223372036 seconds
- **THEN** the chart refuses to render and Core refuses to boot, naming the setting

### Requirement: Recording event replay from the catalog
Core SHALL answer replay requests on `camera.rpc.recording.replay.v1` by queuing recording block events from `platform.camera_recording_catalog` through the recording event outbox. A request MUST carry a consumer-generated `request_id` UUID in its 36-character form, MUST name one event type and a window of at most 90 days, and SHALL queue at most 500 events, returning the `request_id`, the number queued and a cursor for the next page or null. A malformed or missing `request_id` SHALL be refused with `invalid_request_id`. Entries SHALL be selected by seal time (`sealed_at`) for `block.cataloged` and by the catalog's archive time (`archived_at`) for `block.archive_verified`. Core SHALL subscribe to the subject only while recording events are enabled in its configuration. Each queued payload MUST be built by the same database function as the catalog trigger, under the same gates, and MUST add `"replay": true` and the request's `request_id` as `replay_request_id`; live events MUST carry neither field. Replay SHALL also queue `block.archive_verified` for an entry in any archive state other than verified whose archive receipt remains, proving the copy was verified once, with `occurred_at` and `verified_at` set to the receipt's verification time; such an entry without a receipt cannot be reconstructed and SHALL be skipped. Core MUST handle requests one at a time and MUST refuse a request with `busy` while the outbox holds 500 or more events. Replay MUST NOT modify catalog entries.

#### Scenario: Consumer recovers discarded events
- **GIVEN** the stream discarded events the consumer had not processed
- **WHEN** the consumer requests a replay from the earliest catalog time that may be affected, or from the start of retained catalog history when it has no reliable lower bound, up to the time the most recent gap was detected plus a margin larger than any recorder clock offset (a future `to` is accepted), in spans of at most 90 days, and follows `next_cursor` until it is null while consuming the stream, requesting each page only after durably handling as many distinct (`catalog_entry_id`, `event_type`) pairs carrying that page's `replay_request_id` as the reply reported queued, counting each pair once even when redelivered or already applied, with a new `request_id` for every request including retries, while processing every delivery, including those of earlier or timed-out requests, with durable deduplication by (`catalog_entry_id`, `event_type`) and never discarding one for carrying another request ID
- **AND** when recovery starts it records the original gap as an outstanding obligation that only the replay discharges, and moves its recovery cursor, the earliest sequence whose processing is not durably complete including deliveries it holds unacknowledged, to the stream's first retained sequence, after which the cursor advances as processing completes
- **AND** while waiting for a page it checks whether the stream's first sequence passed the current recovery cursor, adding newly discarded unprocessed events to the obligation, moving the cursor again, moving the window's upper bound to the current time plus the margin and restarting the affected window at once, and not when the stream discarded events whose processing was durably complete
- **THEN** each entry eligible for the requested event type in the window is queued again with the payload the trigger builds and `"replay": true`
- **AND** the events are published on `camera.recording.blocks.v1` with new message IDs
- **AND** after the last page of the span that reaches the latest upper bound, set by the most recent gap, the consumer rechecks the stream's first sequence, and recovery is complete and the obligation discharged only when it has not passed the current recovery cursor

#### Scenario: Page identity
- **WHEN** a request carries `request_id` R
- **THEN** every event it queues carries `replay_request_id` R exactly as sent, in any letter case, and the reply echoes R unchanged
- **AND** a request without a well-formed UUID `request_id` is answered with `invalid_request_id` and queues nothing

#### Scenario: Window finer than catalog precision
- **WHEN** `from` or `to` carries more than six fractional digits
- **THEN** Core answers `invalid_window_precision` and queues nothing, rather than rounding the boundary

#### Scenario: Archive copy verified once
- **GIVEN** an entry whose archive copy was verified and later deleted, lost or re-archived
- **WHEN** a `block.archive_verified` replay window contains its `archived_at`
- **THEN** the event is queued with the receipt's digest and with `occurred_at` and `verified_at` equal to the receipt's verification time when the receipt is still on record
- **AND** nothing is queued for the entry when no receipt is on record

#### Scenario: Repeated replay
- **WHEN** the same replay request is sent twice
- **THEN** the same events are queued twice and no catalog entry changes

#### Scenario: Excluded entries
- **WHEN** a window contains a quarantined entry
- **THEN** no event is queued for the quarantined entry

#### Scenario: Recording events disabled
- **WHEN** recording events are disabled in Core's configuration
- **THEN** Core does not subscribe to the replay subject and the chart grants no identity access to it
- **AND** when the responder is running but capture is disabled in the database, a request is answered with `recording_events_disabled` and nothing is queued

#### Scenario: Window too large or outbox busy
- **WHEN** a request spans more than 90 days, or the outbox already holds 500 or more events
- **THEN** Core answers `window_too_large` or `busy` and queues nothing

### Requirement: Replay request grants
The chart SHALL allow only the recording-event forwarder identity to publish `camera.rpc.recording.replay.v1` and only Core to subscribe to it. Every other built-in identity whose patterns reach the subject MUST be denied it, and every managed certificate MUST be denied publishing the subject when its publish patterns reach it and subscribing when its subscription patterns reach it, so no other identity can request a replay or answer one.

#### Scenario: Wildcard subscriber
- **WHEN** a built-in identity or managed certificate holds a subscription pattern that covers the replay subject
- **THEN** its grant denies the replay subject

#### Scenario: Wildcard managed publisher
- **WHEN** a managed certificate holds a publish pattern that covers the replay subject
- **THEN** its grant denies publishing the replay subject
