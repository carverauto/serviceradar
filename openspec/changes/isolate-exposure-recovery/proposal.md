# Isolate exposure recovery from routine maintenance

## Why

A daily scan can enqueue one comparison per device. Even a matching digest
can leave the device waiting for a snapshot. The worker snoozes for 30
seconds and repeats the comparison. Those jobs share maintenance slots with
the publisher that can unblock them and scheduled jobs unrelated to repair.
Increasing concurrency would also increase pressure on the warehouse.

## What Changes

- Give reconciliation and snapshot publication separate bounded Oban queues.
  Keep routine device refresh and unrelated maintenance independent of both.
- Park matching devices awaiting snapshot recovery durably. Resume bounded
  batches when the prerequisite changes. Preserve every repair obligation.
- Adopt outstanding jobs during rolling upgrades and provide a rollback path.
- Report queue age, waiting reasons and progress without per-device labels.

## Impact

Core scheduling, deployment configuration, control state and operations
documentation change. No change to ingestion, warehouse ownership, public
queries or commercial features. No automatic deletion of outstanding jobs.
