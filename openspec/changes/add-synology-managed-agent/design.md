## Context

A successful rollout needs more than a matching reported version. The
published Linux agent verifies and stages a release, calls a package-owned
updater and exits. Without a supervisor, it stays down. The native agent
should keep a single enrollment across release switches and restarts.

## Decisions

1. Ship a separate ServiceRadarAgent SPK. DSM controls start, stop and status.
   Run as an unprivileged package identity. Keep enrollment, versions, current
   and activation state in private persistent package storage. Install a verified
   seed only for an uninitialized runtime. Never reset an active release on
   package start. Leave Docker access with the separate collector and grant
   the agent read access only to its published snapshot.
2. Support the fixed paths in signed Linux releases. Provide a root-owned,
   non-setuid release helper at /usr/local/bin/serviceradar-agent-updater
   and map /var/lib/serviceradar to dedicated storage with a real agent
   subdirectory. Refuse foreign paths. Document any required administrator
   setup and remove only owned mappings on teardown. The helper must validate
   the runtime identity and use the agent activation logic against that
   package path. It must never install a Linux service drop-in or run
   arbitrary privileged actions.
3. Supervise the current process across activation exits. Respect explicit
   stops and limit restart attempts. Reuse the activation deadline and
   rollback report if a candidate fails to become healthy. Preserve the
   previous executable until successful gateway confirmation.
4. In native mode omit the Compose agent and its exclusive storage so the
   single enrolled native agent handles both NAS host telemetry and the local
   monitoring jobs formerly assigned to the bundled Compose agent under one
   persistent identity. Supply the public release verification key, persistent
   enrollment signing and host-loopback routes for gateway gRPC and HTTPS
   artifact downloads. Preserve certificate verification and explicit LAN
   settings. Reuse the existing authorized release manager and UI. Keep
   private keys out of the SPKs. Operators provision enrollment and assign
   local monitoring jobs through the existing workflows, and both host
   telemetry and local monitoring jobs must resume and report fresh results
   under that same identity after restarts and signed release updates. Refuse
   native-mode stack installation on a host that already has an existing stack
   without disturbing, migrating or taking over the existing deployment or its
   running agents; do not run two stacks concurrently on the same NAS.

## Acceptance trial

Keep acceptance trials separate from normal installation and never interrupt,
migrate or take over an existing Compose deployment or running agent. Exercise
the companion package lifecycle and one signed rollout using an independent
test enrollment, verifying the running executable digest against the signed
artifact, rollout confirmation under the same identity, fresh NAS host
telemetry, fresh results from an assigned local monitoring job and continued
operation of the independent Docker collector. Validate fresh native-mode
single-agent installs separately in a clean environment rather than alongside
an existing stack on the same NAS, so a companion trial does not stand in for
fresh-project verification.
