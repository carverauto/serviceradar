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
4. In native mode omit the Compose agent and its exclusive storage. Supply
   the public release verification key, persistent enrollment signing and
   host-loopback routes for gateway gRPC and HTTPS artifact downloads.
   Preserve certificate verification and explicit LAN settings. Reuse the
   existing authorized release manager and UI. Keep private keys out of
   the SPKs. Operators provision enrollment through the existing workflow.

## Trial and recovery

Test the companion against a running stack before testing a fresh project.
Stop only the manual native process before taking over its enrollment.
Keep a recoverable copy of its configuration and executable. Check the
running executable against the signed artifact, the rollout result, new
host metrics and fresh Docker observations. Restore the manual process on
failure after stopping the companion. A companion trial does not establish
fresh-project support. Do not migrate existing Compose installations.
