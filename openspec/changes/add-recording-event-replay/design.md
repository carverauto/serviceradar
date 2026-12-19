# Design: recording event retention and catalog replay

## Decisions

### D1. Replay rebuilds events from the catalog, not from the stream
The stream is a bounded buffer; the catalog is the system of record. Raising
`max_age` narrows the gap but cannot close it, because the byte cap and any
outage longer than the retention still lose events. Replay re-queues outbox
rows, so replayed events take the same relay, PubAck and ordering path as live
events and need no second publisher.

### D2. One payload function
`platform.camera_recording_event_payload(entry, kind)` builds both event types
and applies the gates (sealed, attached to a block, not quarantined, verified
for `block.archive_verified`, capture enabled). An entry in any other archive
state still yields `block.archive_verified` when its archive receipt remains,
proving the copy was verified once, timed by the receipt's `verified_at`,
since `archive_state_at` then records a later transition; without a receipt
the event cannot be rebuilt. The
catalog trigger keeps only the transition rules and calls the function, and
only on the transition to verified, so live payloads are unchanged. Replay calls the same function,
so a replayed event cannot drift from a live one. Replayed payloads reflect the
entry's current catalog values.

### D3. Subject outside the stream's namespace
`CAMERA_RECORDING_EVENTS` captures `camera.recording.>`. A request published
there would be stored as an event and acknowledged by JetStream, so the
requester would read a PubAck instead of a reply and consumers would read the
request as an event. The responder therefore serves
`camera.rpc.recording.replay.v1`.

### D4. Windows by event time, paged by cursor
`block.cataloged` entries are selected by `sealed_at` (the event's
`occurred_at`), `block.archive_verified` entries by `archived_at` (when the
catalog recorded the archive copy; the event's `occurred_at` and `verified_at`
can differ from it). Both columns have partial indexes covering the replayed
rows. Pages are ordered by `(time, id)`; the opaque cursor encodes the last
pair, and must lie inside the request's window.

### D5. Bounded and serialized
One coordinator process answers requests one at a time. A request spans at most
90 days and queues at most 500 rows. While the outbox holds 500 or more rows the
request is refused with `busy`, so a replay delays live events by at most a few
relay batches.

### D6. Replays are marked, not deduplicated
Replayed rows get new outbox IDs and therefore new `Nats-Msg-Id` values. The
payload gains `"replay": true` and `replay_request_id`, additive fields under
`schema_version` 1; live events omit both. The consumer generates the request
ID for each request, including retries, and Core echoes it in the reply, so
the consumer knows a page is processed when it has durably handled `queued`
distinct (`catalog_entry_id`, `event_type`) pairs carrying that ID, counting a
redelivered or already applied pair once, even while events from an earlier
attempt still arrive. Those earlier events are processed with the same durable
deduplication, never dropped for their request ID, since a timed-out request
may have committed. Because recorders stamp `archived_at` with their own
clock, a recovery window extends past the time the most recent gap was
detected by a margin larger than any recorder clock offset; each new gap moves
that bound, and recovery completes only once coverage reaches the latest one.
Consumers already deduplicate across restarts by `catalog_entry_id` and
`event_type`.

### D7. Retention default in Core
`max_age` defaults to 30 days in `RecordingEventRelay`, not in the chart. The
chart passes `cameraRecordingEvents.maxAge` only when set and keeps it
authoritative over `core.extraEnv`. Values below the two-minute duplicate
window are refused at render and at boot, because JetStream rejects them.
