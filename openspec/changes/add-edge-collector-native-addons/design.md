## Context

ServiceRadar already ships first-party Rust native add-ons using `rust/addon-sdk`
and the go-plugin gRPC handshake (`app_protocol_version: 1`):

- `rust/otel-addon` (`addons/otel-collector/addon.yaml`) wraps the OTEL
  collector library as an `agent-sidecar`.
- `rust/anomaly-addon` (`addons/anomaly-addon/addon.yaml`) wraps the edge
  anomaly detector as an `agent-sidecar`.

Both are registered in `build/native_addons/addon_inventory.bzl` and gated by
`.github/workflows/native-addon-version-bumps.yml` and
`scripts/check-native-addon-version-bumps.sh`.

Standalone edge collectors such as `rust/gnmi-collector` already expose clean
library entrypoints (`CollectorDaemon::run_with_shutdown` in
`rust/gnmi-collector/src/runtime.rs`), NATS mTLS configuration via
`DaemonConfig`, and 128-block NATS KV lease handoff. Packaging them as
`agent-sidecar` native add-ons brings them under the existing signed-bundle,
fleet rollout, and health-gated rollback pipeline without changing their data
plane (all telemetry continues to flow through NATS JetStream first).

## Goals / Non-Goals

- Goals:
  - Define one reusable **Edge Collector Native Add-on** pattern starting with
    `gnmi-collector` (`serviceradar-addon-gnmi-collector`).
  - Support zero-downtime-friendly atomic reconfigure (validate before stop),
    SHA-256 no-op detection, and clean lease handoff on `Shutdown()`.
  - Support both host-enrolled NATS mTLS file paths and optional inline PEM
    injection materialized to `0600` tempfiles removed on drop.
  - Surface accurate `Health()` states so the agent rollout controller gates
    promotions and triggers automatic rollback on failure.
  - Remove the unused in-cluster `gnmiCollector` deployment from
    `helm/serviceradar/values-demo.yaml`.
  - Provide a concrete Phase 3 blueprint for `flow-collector`, `bmp-collector`,
    `trapd`, and `log-collector`.
- Non-Goals:
  - Changing the `serviceradar-gnmi-collector` JetStream subjects, protobuf
    wire format, or 128-block lease protocol.
  - Removing the standalone CLI binary (`rust/gnmi-collector/src/main.rs`) for
    deployments that still run it directly.
  - Introducing direct-to-CNPG or direct-to-StarRocks writes from any collector.
  - Migrating `flow-collector`, `bmp-collector`, `trapd`, or `log-collector` in
    the Phase 1 PR.

## Decisions

### Decision 1: Thin `rust/<collector>-addon` go-plugin sidecar

Each collector gets a small wrapper crate (`rust/gnmi-addon`, binary
`serviceradar-gnmi-addon`) that implements the `addon-sdk` trait surface
(`Info`, `Configure`, `Health`, `Shutdown`) and delegates runtime execution to
the existing core library crate (`serviceradar_gnmi_collector::runtime::CollectorDaemon::run_with_shutdown`).
Logging goes to stderr because stdout is reserved for the go-plugin handshake
line, matching `rust/otel-addon/src/main.rs`.

Alternatives considered:
- Embedding `addon-sdk` directly into `rust/gnmi-collector`: rejected because
  it couples the standalone collector binary and CLI crate to go-plugin/tonic
  add-on dependencies and blurs library vs. supervision concerns.
- Using `systemd-service` supervision: rejected for collectors that do not need
  root privileges or custom host device nodes; `agent-sidecar` matches
  `otel-collector` and `anomaly` and keeps upgrade/rollback orchestration inside
  `serviceradar-agent`.

### Decision 2: Atomic reconfigure, SHA-256 change detection, and clean lease handoff

When `Configure()` receives a new JSON payload:
1. Validate and parse the entire config (including `pool_id`, NATS URL, TLS
   pairing rules, and optional dial-out mTLS paths) **before** touching any
   running daemon. Invalid config returns an error and leaves the current
   daemon running undisturbed.
2. Compute a canonical SHA-256 digest of the effective configuration. If the
   digest matches the currently running configuration, return success without
   restarting the daemon or dropping leases.
3. On a real change, signal the running daemon's `shutdown_tx` watch channel,
   wait (with a bounded timeout) for worker threads to release their 128-block
   NATS KV leases, clean up any previous ephemeral PEM tempfiles, and start the
   new `CollectorDaemon::run_with_shutdown` instance.

On `Shutdown()`, the sidecar signals `shutdown_tx`, joins the daemon thread
within the bounded grace window so leases are released cleanly rather than
waiting for TTL expiry, and drops any materialized secret tempfiles.

### Decision 3: Dual NATS mTLS authentication (file paths and inline PEMs)

Edge hosts commonly enroll once with `srctl collector enroll` and rotate
certificates via `srctl collector renew`. The add-on config schema accepts two
mutually exclusive NATS mTLS modes:

- **Host-enrolled cert files** (default for enrolled edge hosts): `ca_file`,
  `cert_file`, and `key_file` pointing to operator/enrollment-managed files on
  disk (mapped directly to `DaemonConfig.{nats_ca_file,nats_cert_file,nats_key_file}`).
- **Optional control-plane-injected inline PEMs**: `ca_pem`, `cert_pem`, and
  `key_pem` supplied through the existing encrypted credential/config channel.
  The sidecar writes each PEM to a private tempfile with mode `0600` inside a
  dedicated runtime temp directory and removes the files when the daemon stops
  or the holder struct is dropped.

Config validation rejects mixed mode (e.g., `cert_file` combined with
`key_pem`), partial keypairs, or empty PEM blobs, and never logs PEM contents.

### Decision 4: Live `Health()` RPC for health-gated rollouts

`Health()` reports one of three clear operational states mapped to the
`addon-sdk` health status contract:

- **Unconfigured** (not yet configured via `Configure()`, or intentionally
  disabled): reports non-fatal unconfigured status with a clear message so the
  agent does not treat a freshly staged sidecar as crashed.
- **Running** (daemon thread alive and initialized with the active config
  digest): reports healthy with metadata summarizing `pool_id`, `replica_id`,
  and active config digest prefix.
- **Failed** (daemon exited unexpectedly with an error or failed startup):
  reports unhealthy with a redacted error summary so the fleet rollout
  controller halts promotion and executes automatic rollback to the previous
  signed version.

### Decision 5: Manifest, schema, inventory, and CI version-bump gate

Phase 1 adds:
- `addons/gnmi-collector/addon.yaml`:
  - `id: gnmi-collector`
  - `kind: native`, `delivery: pushed-artifact`, `supervision: agent-sidecar`,
    `language: rust`
  - `plugin.protocol: grpc`, `plugin.app_protocol_version: 1`
  - `exec.binary: serviceradar-gnmi-addon`,
    `exec.install_path: /usr/local/lib/serviceradar/bin`
  - `requires.platforms: [linux]`, `requires.run_as: serviceradar`
- `addons/gnmi-collector/config.schema.json`: JSON Schema validating pool ID,
  NATS URL, optional inbox prefix, `tls_first`, file/inline mTLS modes, worker
  count, batch tuning, and optional dial-out listener settings.
- `build/native_addons/addon_inventory.bzl`: registers
  `gnmi_collector_addon_bundle` with `addon_id: "gnmi-collector"`,
  `repository_name: "serviceradar-addon-gnmi-collector"`,
  `binary: "//rust/gnmi-addon:serviceradar-gnmi-addon"`, and
  `platforms: [("linux", "amd64")]` (until Rust cross-compilation is wired).
- CI enforcement: `build/native_addons/inventory_consistency_test.sh` ensures
  the new entry stays aligned with `scripts/check-native-addon-version-bumps.sh`
  and `.github/workflows/native-addon-version-bumps.yml`.

### Decision 6: Remove unused in-cluster `gnmiCollector` from `values-demo.yaml`

`helm/serviceradar/values-demo.yaml` currently enables `gnmiCollector` with
`replicaCount: 2` and `poolId: "pool-core-01"`. Because gNMI collection runs at
the edge rather than in-cluster in the demo topology, Phase 1 disables
`gnmiCollector` in `values-demo.yaml` (and updates the Helm unit test that
asserts its demo value) while keeping `templates/gnmi-collector.yaml` intact
for operators who explicitly deploy it in-cluster.

### Decision 7: Dogfood rollout criteria (synthetic identifiers)

Dogfood verification targets a representative edge collector host and pool
(using synthetic RFC 5737 identifiers in all specs and docs):

- Host: `edge-collector-01` (`192.0.2.10`) running `serviceradar-agent`
- Pool: `pool-edge-01`
- Test target: `switch-edge-01` (`192.0.2.20`)
- Exit criteria:
  1. Initial rollout installs signed `serviceradar-addon-gnmi-collector` and
     reaches `Health() == running` on `edge-collector-01`.
  2. Re-applying an identical config (same SHA-256) does not restart the
     daemon or drop leased blocks.
  3. Applying an invalid config is rejected by `Configure()` while the prior
     daemon keeps publishing telemetry uninterrupted.
  4. Upgrading to a newer signed version performs clean lease handoff during
     `Shutdown()` and resumes publishing to `metrics.v1.bNNN.gnmi.>` within
     the lease handoff window.
  5. Rolling out a deliberately failing version triggers `Health() == failed`
     and automatic rollback to the previous working version.
  6. Temporary inline PEM files (when exercised) are created with mode `0600`
     and removed on reconfigure/shutdown.

## Risks / Trade-offs

- **Secret exposure via inline PEMs** -> Mitigation: write tempfiles with
  `0600` permissions in a private directory, delete on drop/reconfigure/shutdown,
  and never emit PEM material in logs or `Health()` messages.
- **Abrupt restart leaving stale 128-block leases** -> Mitigation: bounded
  graceful shutdown via `shutdown_tx` so `CollectorDaemon` releases leases
  before the process exits.
- **Rust single-arch bundle matrix** -> Mitigation: follow `addon_inventory.bzl`
  convention and declare `linux/amd64` until Rust cross-compilation is wired;
  document `arm64` enablement as a follow-on item.
- **Config drift across Elixir, Go, and Rust** -> Mitigation: ship shared
  config contract fixtures validating `config.schema.json` against the Rust
  deserializer.

## Migration Plan

1. Ship Phase 1 (`rust/gnmi-addon`, `addons/gnmi-collector`, inventory entry,
   CI gate alignment, config contract fixtures, and `values-demo.yaml` toggle).
2. Run Phase 2 dogfood verification on `edge-collector-01` (`pool-edge-01`),
   including health-gated upgrade and forced-failure rollback.
3. Repeat the thin-sidecar pattern in Phase 3 for `flow-collector`,
   `bmp-collector`, `trapd`, and `log-collector` as separate PRs.
