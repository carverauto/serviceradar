## ADDED Requirements

### Requirement: First-party nats-leaf native add-on packaging
The system SHALL package the edge NATS leaf (`nats-server`) as a first-party native add-on with `id: nats-leaf`, `kind: native`, `delivery: pushed-artifact`, `supervision: agent-sidecar`, `language: go`, and `plugin.protocol: grpc` at `app_protocol_version: 1`.
The signed Bazel OCI bundle (`repository_name: serviceradar-addon-nats-leaf`) SHALL target both `linux/amd64` and `linux/arm64`, shipping the cross-compiled Go launcher binary (`serviceradar-nats-leaf-addon`), the pinned platform-matched upstream `nats-server` binary, `addons/nats-leaf/addon.yaml`, and a Draft 2020-12 `addons/nats-leaf/config.schema.json`. The add-on SHALL be registered in `build/native_addons/addon_inventory.bzl`, `validate_addon_manifests_test`, and `scripts/check-native-addon-version-bumps.sh` (including detection of `MODULE.bazel` `nats_server_linux_*` version changes).

#### Scenario: Signed dual-architecture add-on bundle built
- **WHEN** `nats_leaf_addon_bundle` is built from `build/native_addons/addon_inventory.bzl`
- **THEN** the build produces deterministic pushed-artifact tarballs for both `linux/amd64` and `linux/arm64`
- **AND** each tarball contains `serviceradar-nats-leaf-addon`, the matching `nats-server` binary, `addon.yaml`, and `config.schema.json`

#### Scenario: Version-bump guard enforces manifest update on payload or binary change
- **WHEN** a pull request modifies `go/cmd/nats-leaf-addon/`, `addons/nats-leaf/`, or the pinned `nats_server_linux_*` archive in `MODULE.bazel` without bumping `version` in `addons/nats-leaf/addon.yaml`
- **THEN** the `native-addon-version-bumps` CI check fails

#### Scenario: Configuration schema rejects invalid or unbounded JetStream limits
- **WHEN** an operator submits a `nats-leaf` configuration omitting or setting a non-positive `jetstream_max_file` or `jetstream_max_memory`
- **THEN** validation against Draft 2020-12 `config.schema.json` rejects the configuration before dispatch

### Requirement: Bootstrap-cycle-free agent control channel
`serviceradar-agent` SHALL fetch, configure, upgrade, health-check, and roll back the `nats-leaf` native add-on exclusively over its outbound mTLS gRPC connection to `serviceradar-agent-gateway` (`Hello`, `GetConfig`, and `ControlStream`), with no dependency on local NATS.

#### Scenario: Recovery when local NATS leaf is stopped or crashed
- **WHEN** the local `nats-leaf` process is stopped, crashed, or failing startup on host `edge-site-alpha` (`192.0.2.10`)
- **THEN** `serviceradar-agent` maintains its outbound mTLS `ControlStream` to `agent-gateway`
- **AND** accepts a corrective config push, upgrade, or rollback bundle for `nats-leaf` and restores service without manual SSH intervention

### Requirement: Persistent version-independent JetStream store directory
The `nats-leaf` add-on SHALL store JetStream data in a persistent, version-independent `store_dir` outside the extracted versioned bundle directory (default `/var/lib/serviceradar/addons/nats-leaf/jetstream`, declared in `state_dirs`).
Upgrades, reconfigures, rollbacks, and uninstalls SHALL preserve `store_dir` so local JetStream mirrors (`KV_serviceradar-gnmi-desired`), fenced lease buckets (`KV_gnmi_block_leases`), and buffered streams (`metrics`, `events`) are not lost. The launcher SHALL refuse symlinked `store_dir` paths that resolve outside the allowed state root.

#### Scenario: Buffered telemetry and mirrors survive add-on upgrade
- **WHEN** `nats-leaf` holds buffered `metrics` and `events` messages plus `KV_serviceradar-gnmi-desired` and `KV_gnmi_block_leases` in `/var/lib/serviceradar/addons/nats-leaf/jetstream` while upgrading from version `0.1.0` to `0.2.0`
- **THEN** the new launcher starts `nats-server` against the same `store_dir`
- **AND** all existing mirrors, lease buckets, and buffered messages remain intact

#### Scenario: Rollback preserves JetStream state
- **WHEN** an upgraded `nats-leaf` version fails health gating and the agent rolls back to the previous signed bundle
- **THEN** `store_dir` is preserved untouched and the rolled-back binary resumes serving the existing JetStream state

#### Scenario: Symlinked store directory rejected
- **WHEN** `/var/lib/serviceradar/addons/nats-leaf/jetstream` is replaced with a symlink targeting a directory outside the allowed state root
- **THEN** the launcher refuses to start and reports a validation error

### Requirement: Infrastructure credential materialization and live reload
Core's `ServiceRadar.Edge.NatsLeafConfigGenerator` SHALL compile `nats-leaf` add-on configuration, optional NKey/JWT `.creds`, and local/upstream mTLS material for delivery over the agent's mTLS `ControlStream` as infrastructure credentials only (never stored in `platform.network_credential_secrets` or `platform.network_credential_rules`).
The launcher SHALL materialize rendered config, keys, and `.creds` atomically into mode-`0600` files inside a private mode-`0700` runtime directory, validate every candidate config with `nats-server -t` before replacing the active config, reject mixed or partial TLS configurations, treat identical config digests as no-ops, and live-reload via `SIGHUP` (or `nats-server --signal reload`) on cert or reloadable config rotation without dropping JetStream state. Secret material MUST never appear in logs, error text, or `Health()` details.

#### Scenario: Candidate config validated before swap
- **WHEN** `Configure()` delivers a config payload that fails `nats-server -t` validation while `nats-leaf` is running
- **THEN** `Configure()` returns an error without overwriting the active config or stopping the running `nats-server`

#### Scenario: Live reload on certificate rotation preserves JetStream state
- **WHEN** `Configure()` delivers rotated mTLS certificates or `.creds` with no non-reloadable structural changes
- **THEN** the launcher atomically updates the mode-`0600` files inside its mode-`0700` runtime directory and signals `SIGHUP` / `nats-server --signal reload`
- **AND** active JetStream state remains online without restarting the `nats-server` process

#### Scenario: Identical configuration digest is a no-op
- **WHEN** `Configure()` receives a payload whose canonical SHA-256 digest matches the active healthy configuration
- **THEN** the launcher returns success without signaling or restarting `nats-server`

#### Scenario: Mixed or partial TLS material rejected
- **WHEN** `Configure()` supplies `cert_file` paired with `key_pem` or omits one half of a client or server keypair
- **THEN** the launcher rejects the configuration before modifying runtime files and logs no key material

#### Scenario: Secrets cleaned up on shutdown
- **WHEN** the supervising agent calls `Shutdown()`
- **THEN** the launcher removes its materialized mode-`0600` key, `.creds`, and config files from the runtime directory

### Requirement: Loopback health probing and graceful drain
The `nats-leaf` add-on SHALL expose NATS HTTP monitoring strictly on loopback (`127.0.0.1:8222` by default) and wire `/healthz?js-enabled-only=true`, `/leafz`, and `/varz` into the add-on `Health()` RPC.
The launcher SHALL report `unconfigured` before the first valid `Configure()`, `running` when local JetStream `/healthz` succeeds (including `upstream_connected` status without failing local health during transient WAN outages), `degraded` when `/healthz` reports not ready, and `failed` when `nats-server` exits unexpectedly. On `Shutdown()` or non-reloadable restarts, the launcher SHALL trigger lame-duck mode (`nats-server --signal ldm`) with bounded drain wait (`lame_duck_duration` plus grace period, falling back to `SIGTERM`) so sibling edge collector add-ons reconnect cleanly.

#### Scenario: WAN outage does not trigger local rollback loop
- **WHEN** `nats-leaf` loses connectivity to `tls://nats-hub.example.test:7422` while local JetStream `/healthz?js-enabled-only=true` returns HTTP 200
- **THEN** `Health()` reports `running` with `upstream_connected: false`
- **AND** the rollout controller does not treat the WAN outage as a crash requiring rollback

#### Scenario: Unexpected nats-server exit signals rollout rollback
- **WHEN** the child `nats-server` process crashes or fails to bind during an upgrade
- **THEN** `Health()` reports `failed` with a redacted error summary so the rollout controller halts promotion and rolls back

#### Scenario: Graceful drain during upgrade
- **WHEN** the agent invokes `Shutdown()` on a healthy `nats-leaf` sidecar with connected collector add-ons
- **THEN** the launcher signals lame-duck mode (`ldm`) and waits up to the configured drain timeout plus grace period before terminating
- **AND** sibling collector add-ons reconnect cleanly once the upgraded instance listens on `127.0.0.1:4222`

### Requirement: API-first and UI management of nats-leaf add-on
Operators SHALL manage `nats-leaf` lifecycle through the existing authenticated, RBAC-protected native add-on HTTP/JSON APIs (`addon_package_controller.ex`, `addon_fleet_controller.ex`) and LiveView UI (`addon_package_live`, `addon_fleet_live`), with leaf connectivity, JetStream readiness, and `store_dir` usage projected on the edge-site HTTP API (`edge_site_controller.ex`) and UI (`edge_sites_live`), requiring zero manual host `.deb`/`.rpm` setup.

#### Scenario: Edge-site API exposes add-on leaf health and storage usage
- **WHEN** an authorized caller with `settings.edge.manage` queries `GET /api/admin/edge-sites/:id` for a site running the `nats-leaf` native add-on
- **THEN** the response includes the leaf's `jetstream_ready` flag, `upstream_connected` flag, `store_dir`, and current file/memory store byte counts

#### Scenario: Add-on assignment requires no LiveView-only flow
- **WHEN** an authorized client assigns a `nats-leaf` profile to an edge agent via the native add-on HTTP API
- **THEN** the assignment uses the same authorization, schema validation, and audit boundaries as the LiveView UI

### Requirement: Migration conflict check and serviceradar-nats package retirement
Before launching `nats-server`, the `nats-leaf` add-on SHALL verify that its configured client port (`4222`) and monitoring port (`8222`) are not already bound, failing closed with a descriptive conflict error if a legacy systemd `serviceradar-nats.service` occupies the port.
An optional, reversible `store_dir` handoff procedure SHALL copy `/var/lib/nats/jetstream` into `/var/lib/serviceradar/addons/nats-leaf/jetstream` with verified ownership and checksum parity while leaving the legacy directory intact for rollback. After migration verification, `"nats"` SHALL be removed from `RELEASE_PACKAGES` in `build/packaging/packages.bzl`, shrinking published OS release packages to `["agent", "cli"]`.

#### Scenario: Active legacy systemd unit triggers safe port conflict failure
- **WHEN** `nats-leaf` is configured for `127.0.0.1:4222` while legacy `serviceradar-nats.service` already holds port `4222`
- **THEN** startup fails closed with an error naming the occupied port and does not touch `/var/lib/nats/jetstream`

#### Scenario: Optional store directory handoff preserves rollback backup
- **WHEN** an operator migrates host `edge-site-alpha` by stopping `serviceradar-nats.service` and copying `/var/lib/nats/jetstream` to `/var/lib/serviceradar/addons/nats-leaf/jetstream`
- **THEN** the `nats-leaf` add-on serves the existing JetStream streams and KV buckets
- **AND** `/var/lib/nats/jetstream` remains intact until the operator removes it after verification

#### Scenario: Release package contract enforces retirement of serviceradar-nats
- **WHEN** `scripts/test-release-publish-contracts.sh` runs after `"nats"` is retired from `RELEASE_PACKAGES`
- **THEN** the check asserts `RELEASE_PACKAGES` equals `{"agent", "cli"}` and rejects `"nats"` as a published OS release package
