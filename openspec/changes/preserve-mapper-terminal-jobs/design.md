## State transitions

Enqueue creates a pending job with one queue entry. An active-map check
and the pending-to-running transition share the engine and job locks, in
that order. The same order serializes cancellation and publication.
Cancellation of pending work leaves a harmless stale entry. A running
worker owns its results until all its writers return. An explicit cancel
wins until the terminal transition. Canceling a canceled job is idempotent.
A failed stage cannot become a success during finalization.

## Model boundary

The bounded model represents one job, one queue entry, and two rounds of
work. It explores cancellation around claim, work and publication. It
assumes fair scheduling and cooperative completion of outstanding work.
It does not model transport internals, evidence classification or the Go
memory model. The Go regressions exercise the real queue and worker, and
the race detector checks synchronization.

## Verification

TLC checks cancellation stability, single claim, quiescent publication,
stage failure and eventual termination. Negative configurations remove
one protection each. Witness runs require reachable ordinary completion
and running cancellation. The Go examples require no external devices.
