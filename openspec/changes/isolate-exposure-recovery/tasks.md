## 1. Isolate work

- [ ] 1.1 Configure the reconciliation, preparation and publication queues across supported deployment modes and test all enqueue paths and combined connection bounds.
- [x] 1.2 Add idempotent adoption and reverse handoff for old and late jobs. Test mixed versions and rollback.

## 2. Break the retry cycle

- [x] 2.1 Persist snapshot waits and required demand atomically. Preserve repair and readiness invariants.
- [ ] 2.2 Add bounded, fair wake-up and version checks. Test conflicts, failures, restarts, daily scans and changed inputs.

## 3. Verify progress

- [x] 3.1 Document rollout, rollback and how to read progress from existing Oban job rows and control state.
- [ ] 3.2 Prove maintenance and publication progress under synthetic backlog and eventual recovery without missing work. Use a test-only warehouse observer to prove unchanged waits issue no repeat digest reads.
- [ ] 3.3 On one replica, prove preparation completes during a publisher drain that outlasts the deferral interval over many blocked scopes.

## Verification status

The scoped CNPG checks cover a matching wait, a warehouse observer, generation
settlement, readiness, mixed pending and executing jobs, conflict retention
and reverse handoff. A synthetic one-replica Oban probe held publisher and
comparison slots beyond the deferral interval and verified preparation,
refresh and publication completion while comparisons remained queued.
Deployment connection budgets, sustained real publisher load and a full
restart under backlog remain rollout checks. See docs/exposure-recovery-queues.md.
