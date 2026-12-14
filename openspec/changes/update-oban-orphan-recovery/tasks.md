## 1. Implementation
- [x] 1.1 Enable system-wide Oban orphan recovery in core Oban configuration.
- [x] 1.2 Make the recovery threshold configurable at runtime.
- [x] 1.3 Add shared stale-conflict recovery to `ObanSupport.safe_insert/2`.
- [x] 1.4 Route Armis manual enqueue through the shared stale-conflict recovery path.
- [x] 1.5 Preserve explicit manual enqueue failure when a stale uniqueness conflict cannot be cleared immediately.
- [x] 1.6 Add regression tests for stale manual enqueue conflicts.
- [x] 1.7 Return the jobs of a stopping server and rescue those of a lost one by heartbeat; remove the reaper and the rescues of single workers.
- [x] 1.8 Give every job a time limit.
- [x] 1.9 Schedule broken self-scheduling chains again on a running system.
- [x] 1.10 Alert on recurring jobs that stop completing or keep being interrupted.
- [x] 1.11 Fail uncaptured publishes at once, and test that the subjects core publishes on are captured.
- [x] 1.12 Run the recurring jobs of web-ng from their cron expressions, and send late dashboard reports at most once.

## 2. Validation
- [x] 2.1 Run focused Oban/Armis regression tests.
- [x] 2.2 Validate the OpenSpec change in strict mode.

## 3. Follow-Up
- [ ] 3.1 Replace the remaining subsystem-specific stale Oban reapers (Armis northbound, IP enrichment refresh) where their status bookkeeping permits.
- [x] 3.2 Add operator-facing documentation for `OBAN_LIFELINE_RESCUE_AFTER_MS` (docs/agent-runbooks.md, "Stuck or Missing Background Jobs").
