## 1. Native runtime

- [ ] 1.1 Build the DSM companion and verify seed provenance, permissions, fixed-path compatibility and collision handling.
- [ ] 1.2 Test activation, gateway confirmation, startup failures, deadline rollback and explicit stops using synthetic fixtures.
- [ ] 1.3 Run an independent acceptance trial on DSM using a dedicated test enrollment without interrupting any existing agent or stack. Exercise Package Center lifecycle and one signed rollout, verifying persistent identity, executable digest, fresh host telemetry, fresh local monitoring job results and independent collector continuity.

## 2. Fresh stack option

- [ ] 2.1 Add and test native mode, persistent signing, release verification and loopback gateway and artifact access so one native agent replaces the bundled agent for both host telemetry and local monitoring jobs. Preserve the default stack and optional LAN behavior, and refuse native-mode installation on a host with an existing stack without disturbing it.
- [ ] 2.2 Document normal installation, enrollment, local monitoring assignment, release delivery, rollback and safe removal separately from the acceptance trial.
- [ ] 2.3 Validate a fresh single-agent stack in a clean environment separate from any existing deployment, without running concurrent stacks on the same NAS. Verify both host telemetry and a local monitoring job run under one persistent native identity across restart and produce fresh results from each workload after a signed release update.
