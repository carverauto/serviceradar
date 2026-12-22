## Execution

Route the daily scan and device comparisons to exposure_reconciliation.
Route the singleton snapshot publisher to exposure_publication and
publication preparation to exposure_preparation. Start with one slot per
queue per core replica. Preparation never shares a slot with the publisher
drain, so a drain that re-encounters scopes still preparing cannot starve
the preparation that unblocks them, even on a single replica.
Keep the publication session lock, generation fencing, outbox ordering,
per-device locks and uniqueness across queues. Audit direct inserts, cron
overrides and finalization backstops. Keep the periodic wake-up lightweight
and independent of the long-running publisher. Budget the combined database
connections across replicas before rollout.

## Waiting and resumption

Under the device lock, extend the durable reconciliation check with a wait
reason, comparison identity and relevant source and publication versions.
When a match waits solely on snapshot recovery, persist the wait and ensure
needed scope demand before completing the Oban attempt. Fail the attempt if
either write fails. Never clear a mismatch floor or assert readiness here.
Keep unresolved repair and mismatch work on its existing verified path.

Use an indexed, cursor-based periodic sweep with a bounded page and one
coalesced wake per device. Check control state first, without repeating a
warehouse digest. Re-evaluate after scope settlement, changed inputs or a
new daily cycle. Use a bounded backoff for inconclusive reads. Advance past
blocked rows and wrap around so a blocked prefix cannot starve later rows.
Retain the wait until durable handoff or verified completion. A conflicting
in-flight job cannot consume the wake. Recheck versions under lock on resume.
The sweep must recover missed notifications and survive a process restart.

## Transition

Deploy additive state and consumers first. Enable routing only after all
consumers are ready. Reassign eligible available, scheduled and retryable
rows in bounded locked batches, skipping locked rows. Preserve identifiers,
arguments, priorities, attempts, deadlines and uniqueness. Repeat after old
writers and executing jobs drain. Leave executing and terminal rows alone.
For rollback, stop new routing and parking, quiesce new workers, materialize
waits into verified durable job handoffs and reverse routing before removing
consumers. Keep additive state until no waits or stranded rows remain.

## Verification

Use synthetic work on a disposable database with slow publication. Derive
oldest due age, completed refreshes, parked counts by reason and publisher
progress from existing Oban job rows and control state; add no production
instrumentation. Job attempts and the latest recorded check cannot count
warehouse comparisons, so count digest reads per device with a test-only
observer at the warehouse boundary and require no repeat read while an
unchanged device waits. Exercise multiple workers,
restarts, mixed versions, failed writes and rollback. A shrinking backlog
alone is insufficient. Require a scheduled refresh and a publication to
complete while comparisons remain queued, then verify resumed device
readiness. On one replica, run a publisher drain longer than the deferral
interval over many scopes that need preparation, and require every queued
preparation to complete and its scope to publish.
