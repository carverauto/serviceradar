## 1. Isolate work

- [ ] 1.1 Configure the reconciliation, preparation and publication queues across supported deployment modes and test all enqueue paths and combined connection bounds.
- [ ] 1.2 Add idempotent adoption and reverse handoff for old and late jobs. Test mixed versions and rollback.

## 2. Break the retry cycle

- [ ] 2.1 Persist snapshot waits and required demand atomically. Preserve repair and readiness invariants.
- [ ] 2.2 Add bounded, fair wake-up and version checks. Test conflicts, failures, restarts, daily scans and changed inputs.

## 3. Verify progress

- [ ] 3.1 Document rollout, rollback and how to read progress from existing Oban job rows and control state.
- [ ] 3.2 Prove maintenance and publication progress under synthetic backlog and eventual recovery without missing work. Use a test-only warehouse observer to prove unchanged waits issue no repeat digest reads.
- [ ] 3.3 On one replica, prove preparation completes during a publisher drain that outlasts the deferral interval over many blocked scopes.
