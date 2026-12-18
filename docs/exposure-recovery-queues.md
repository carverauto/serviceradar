# Exposure recovery queue rollout

The first release starts consumers but keeps the legacy routing default.
This is a two-stage rollout. Keep the old maintenance queue running. No
manual updates or deletions of Oban jobs are required.

1. Run the standard database migration and roll all core replicas with
   EXPOSURE_RECOVERY_MODE unset. Verify the waits table and the three
   consumers on every core node. In a core console, call
   `Oban.check_queue(queue: name)` for each queue atom below. Require a
   running, unpaused producer with limit 1. Keep routing disabled if a
   replica is missing or database headroom is insufficient.
2. Each replica adds one slot each for `:exposure_publication`,
   `:exposure_preparation` and `:exposure_reconciliation`. For N concurrent
   replicas including rollout surge, allow 3N extra execution slots. These
   are not a connection limit. Check Repo pool checkout time, direct session
   and readiness reader connections, available server and role slots, and
   warehouse saturation under simultaneous work before scaling. Publication
   remains session-locked across the deployment.
3. Set EXPOSURE_RECOVERY_MODE=isolated on core and roll again. Verify the
   elected cron leader has the same mode. Cron requests a recovery pass
   every minute on the preparation queue. An unfinished pass prevents
   another from being queued. Each pass moves up to 1000 pending jobs per
   worker, preserving schedules and attempts. Running jobs finish in place.
   Repeat checks past the last old writer and a retry cycle. A skipped or
   locked job can move on a later pass.
4. A matched comparison waiting solely on snapshot recovery parks by
   device unless an aborted generation still needs repair verification.
   Each pass rotates up to 500 due waits and sets their next sweep time
   two minutes ahead. Reassessment runs when inputs change, a relevant
   generation completes or aborts, a new daily scan starts, or the last
   match is more than a day old.
   Publisher page updates alone leave the wait in place. If a group read
   times out, device workers recheck waits individually before querying
   the warehouse. A wake or an open wait does not prove
   readiness. Require a fresh successful comparison after settlement.

## Verify progress

After migration, run these read-only queries before and after enabling
isolation. Compare multiple samples. While comparisons remain queued,
require a new refresh completion and a new generation with status
`complete`. A publisher job can finish without publishing. Check for
job errors and rising due age.
Oban pruning may remove completed jobs between samples.

```sql
SELECT queue, worker, state, count(*),
       min(scheduled_at) FILTER (WHERE state IN ('available', 'scheduled', 'retryable')
                                 AND scheduled_at <= now()) AS oldest_due,
       max(completed_at) AS last_completion
FROM platform.oban_jobs
WHERE worker IN ('ServiceRadar.Inventory.ExposureReconciliationWorker',
                 'ServiceRadar.Inventory.ExposurePublicationPrepareWorker',
                 'ServiceRadar.Inventory.ExposureSnapshotPublisherWorker',
                 'ServiceRadar.Inventory.ExposureRecoveryWorker',
                 'ServiceRadar.Inventory.ExposureDeviceRefreshWorker')
GROUP BY queue, worker, state ORDER BY queue, worker, state;

SELECT count(*) AS waiting, min(due_at) AS oldest_wake
FROM platform.exposure_snapshot_waits;
SELECT status, count(*), max(updated_at)
FROM platform.exposure_snapshot_generations GROUP BY status;
```

## Roll back

Unset EXPOSURE_RECOVERY_MODE on all core replicas while keeping this version
and its consumers. Wait for the last isolated execution to finish. Pause
the three dedicated queues across replicas and verify no jobs are running
there. Let outstanding recovery ticks finish before pausing. Use
`ServiceRadar.Inventory.ExposureRecoveryWorker.handoff(:reverse)` in a
core console repeatedly. This moves eligible jobs back and materializes
waits as maintenance jobs. A conflicting job leaves the wait in place.
Allow the maintenance job to finish and repeat. Check for retries and late
writers. Keep the consumers and additive schema until the wait count and
all nonterminal dedicated queue counts are zero. If a recovery tick is
still pending, resume preparation in legacy mode to drain it before
downgrading. Never force-drop the waits table.
