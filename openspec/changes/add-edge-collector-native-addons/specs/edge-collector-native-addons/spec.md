## ADDED Requirements

### Requirement: Edge collector native add-on packaging
First-party standalone edge collectors packaged for agent-managed delivery SHALL be delivered as native add-ons with `kind: native`, `delivery: pushed-artifact`, `supervision: agent-sidecar`, and `plugin.protocol: grpc` matching `app_protocol_version: 1`.
Each collector add-on wraps its core library crate in a thin `rust/<collector>-addon` sidecar binary registered in `build/native_addons/addon_inventory.bzl` and gated by the native add-on version-bump CI check.

#### Scenario: Signed gNMI collector add-on bundle
- **WHEN** `serviceradar-addon-gnmi-collector` is built from `build/native_addons/addon_inventory.bzl`
- **THEN** the bundle contains `addons/gnmi-collector/addon.yaml`, `addons/gnmi-collector/config.schema.json`, and the `serviceradar-gnmi-addon` binary targeting `app_protocol_version: 1`

#### Scenario: Version bump enforced on source change
- **WHEN** a pull request modifies `rust/gnmi-addon/` or `addons/gnmi-collector/` without incrementing `version` in `addons/gnmi-collector/addon.yaml`
- **THEN** the `native-addon-version-bumps` CI check fails

### Requirement: Atomic reconfigure and graceful lease handoff
An edge collector sidecar SHALL validate incoming configuration completely before stopping a running daemon, skip restarts when the canonical SHA-256 digest of the effective configuration is unchanged, and perform a bounded graceful `Shutdown()` that releases NATS KV shard leases.

#### Scenario: Invalid configuration leaves active collector running
- **WHEN** `Configure()` receives a payload that fails schema or runtime validation while a collector daemon is running
- **THEN** `Configure()` returns an error and the existing daemon continues collecting and publishing telemetry without interruption

#### Scenario: Identical configuration is a no-op
- **WHEN** `Configure()` receives a payload whose canonical SHA-256 digest matches the active configuration
- **THEN** `Configure()` succeeds without stopping the daemon or releasing leased blocks

#### Scenario: Graceful shutdown releases leases
- **WHEN** the supervising agent calls `Shutdown()` during upgrade or stop
- **THEN** the sidecar signals `shutdown_tx` and waits up to the bounded timeout for workers to release their 128-block NATS KV leases before exiting

### Requirement: Dual NATS mTLS authentication modes
An edge collector sidecar SHALL support host-enrolled NATS mTLS certificate file paths (`ca_file`, `cert_file`, `key_file`) and optional control-plane-injected inline PEMs (`ca_pem`, `cert_pem`, `key_pem`), while rejecting mixed or partial configurations.
Inline PEM values MUST be materialized to private files with mode `0600`, deleted on reconfigure, shutdown, or drop, and never written to logs or health messages.

#### Scenario: Host-enrolled certificate files accepted
- **WHEN** `Configure()` supplies valid `ca_file`, `cert_file`, and `key_file` paths from `srctl collector enroll`
- **THEN** the sidecar passes those paths directly to `DaemonConfig` without copying private keys

#### Scenario: Inline PEMs materialized privately and cleaned up
- **WHEN** `Configure()` supplies `ca_pem`, `cert_pem`, and `key_pem`
- **THEN** the sidecar writes each PEM to a `0600` tempfile inside a private runtime directory and removes all tempfiles on reconfigure or `Shutdown()`

#### Scenario: Mixed or partial mTLS configuration rejected
- **WHEN** `Configure()` mixes file paths with inline PEMs (such as `cert_file` with `key_pem`) or omits one half of the client keypair
- **THEN** `Configure()` rejects the configuration before stopping any running daemon

### Requirement: Live health reporting for health-gated rollouts
An edge collector sidecar SHALL surface accurate `unconfigured`, `running`, and `failed` states from its `Health()` RPC so `serviceradar-agent` can gate fleet rollout promotions and trigger automatic rollback on failure.

#### Scenario: Freshly staged sidecar before first configure
- **WHEN** `Health()` is called before any valid `Configure()` payload has been applied
- **THEN** the sidecar reports an `unconfigured` status rather than crashing or reporting healthy collection

#### Scenario: Unexpected daemon exit triggers rollback signal
- **WHEN** the underlying `CollectorDaemon` exits unexpectedly or fails to start
- **THEN** `Health()` reports a `failed` status with a redacted error summary so the rollout controller halts promotion and rolls back to the previous signed bundle
