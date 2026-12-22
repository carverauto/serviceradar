## Context
ServiceRadar uses Oban for recurring maintenance, inventory, integration, and operator-triggered background jobs. Oban jobs can remain in `executing` if the owning BEAM node exits before the job is acknowledged as complete or failed. When those jobs participate in uniqueness constraints, a stale row can block future scheduled or manual runs while the UI still appears to accept an enqueue request.

The July 6, 2026 production incident exposed this through `ServiceRadar.Integrations.ArmisNorthboundRunWorker`, but the same failure mode applies to any queue and worker using shared `platform.oban_jobs`.

## Goals / Non-Goals
- Goals:
  - Recover stale `executing` Oban jobs with a single platform-level mechanism.
  - Keep recovery owned by the Oban coordinator so all nodes see consistent cleanup behavior.
  - Avoid adding worker-specific reaper entries for every subsystem.
  - Preserve immediate manual-run feedback when a uniqueness conflict is stale but cannot be cleared synchronously.
- Non-Goals:
  - Introduce Oban Pro-only dependencies.
  - Infer per-worker liveness from Kubernetes pods in this change.

## Decisions
- Use `ServiceRadar.Jobs.ServerHeartbeat` and `ServiceRadar.Jobs.OrphanRescue` as the primary server-liveness recovery mechanism, and keep `Oban.Plugins.Lifeline` in `serviceradar_core` as the age-based last-resort fallback.
- Run Lifeline only from the core Oban coordinator, alongside Cron and database peer leadership.
- Default Lifeline `rescue_after` to `ServiceRadar.Jobs.TimeLimit.rescue_after/0` (7 hours, one hour above the 6-hour maximum job time limit) and expose `OBAN_LIFELINE_RESCUE_AFTER_MS` for raising it further (clamped to that floor).
- Handle stale `executing` uniqueness conflicts in the shared `ObanSupport.safe_insert/2` path so manual enqueue callers get one common retry/error behavior.
- Discard the stale blocking row before the synchronous insert retry; the new insert is the replacement work item, while Lifeline remains the background path that rescues non-exhausted orphans back to `available`.
- Let subsystem workers pass a shorter conflict threshold only when their workflow has a tighter freshness contract than the global Lifeline threshold.

- Judge a server by its own heartbeat in `platform.oban_server_heartbeats`, on the database clock. A cluster membership view would take a network split for death and run jobs twice. A server without a heartbeat row ran a version from before the heartbeat; its jobs count as lost after an hour, so that an upgrade does not leave jobs stuck until Lifeline acts. An old version that still runs next to a new one can lose a job that takes longer than an hour.
- Charge the attempt when a server disappears, so a job that takes its server down does not loop. Do not charge it when the server stops normally.
- Run the rescue, the health check and the repair of pending jobs in processes, not in jobs. A rescuer in a queue waits behind the job it should rescue.
- Enforce the time limit in one place with a default of 15 minutes, and list the workers that need longer with the reason. Lifeline goes by age only and therefore waits longer than the longest limit, whatever `OBAN_LIFELINE_RESCUE_AFTER_MS` says.

## Alternatives Considered
- Expand `ReapStalePeriodicJobsWorker` with more worker allowlists.
  - Rejected because it keeps recovery fragmented by subsystem and misses non-periodic jobs.
- Replace Lifeline with a custom query over every `executing` row.
  - Rejected because Oban already provides the generic engine-aware transition semantics and telemetry hooks.
- Use a very short rescue threshold.
  - Rejected because some ServiceRadar background jobs can legitimately run longer than a few minutes; the first pass should favor avoiding duplicate execution.

## Risks / Trade-offs
- Lifeline is time-based, and a pre-heartbeat server running alongside a newer server has no heartbeat row.
  - Mitigation: clamp Lifeline above `TimeLimit.longest/0` (7-hour floor vs 6-hour cap) so Lifeline never rescues a live job, rescue pre-heartbeat nodes after 1 hour as an accepted rolling-upgrade trade-off, and rely on the ServiceRadar requirement that Oban workers are idempotent.
- Existing subsystem-specific cleanup may overlap with Lifeline.
  - Mitigation: treat Lifeline as the platform baseline and retire bespoke reapers in follow-up work once each subsystem's status bookkeeping is checked.

## Migration Plan
1. Enable Lifeline in core Oban configuration.
2. Route manual enqueue paths through shared stale-conflict recovery.
3. Deploy with the conservative default threshold.
4. Monitor Oban plugin telemetry/logs and job history for rescued or discarded jobs.
5. Replace remaining subsystem-specific stale-job reapers with shared recovery helpers in later cleanup changes.
