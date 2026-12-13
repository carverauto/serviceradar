# Change: Preserve terminal mapper job results

## Why

Cancellation can move a job into the completed map while a worker still
holds its queue entry. A later pickup can restart it and change results
already visible to readers. An outstanding progress update can also change
the terminal progress.

## What Changes

- Admit each pending job once. Ignore stale queue entries.
- Publish canceled queued jobs immediately. A running job stops admitting
  work, exposes cancellation in its status, and retains ownership of its
  partial results until its writers finish.
- Bind work to the job cancellation context. Drain phase writers and keep
  failure, cancellation and success distinct.
- Check a bounded TLA+ model with negative controls and reproduce the
  cancellation schedules in Go with synthetic inputs.

## Impact

This affects the mapper worker lifecycle and its network-discovery contract.
The existing still-active result response covers a canceling worker that
has not finished draining. No new network scope or configuration is added.
