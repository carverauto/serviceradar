## Context

Edge deployments currently run five collectors as first-party native add-ons (`gnmi-collector`, `flow-collector`, `bmp-collector`, `trapd`, and `log-collector`) under `serviceradar-agent` supervision, yet still depend on a standalone `serviceradar-nats` `.deb`/`.rpm` package for the local NATS leaf node. That leaves operators with two separate upgrade, configuration, certificate rotation, and rollback paths on every edge host.

Key repository facts shaping this design:

- `serviceradar-agent` establishes outbound mTLS gRPC connections (`Hello`, `GetConfig`, `ControlStream` in `proto/monitoring.proto`) directly to `serviceradar-agent-gateway`. It does not depend on local NATS to fetch add-on artifacts, receive pushed config, report health, or roll back.
- `MODULE.bazel` currently pins `nats_server_linux_amd64` at `v2.14.0` (with SHA-256 verification). There is no `nats_server_linux_arm64` archive declared yet.
- `build/native_addons/defs.bzl` cross-compiles Go add-ons via `go_cross_binary` for both `("linux", "amd64")` and `("linux", "arm64")`, and supports `manifest_entries`, `unit_entries`, and arch-independent `data_entries`, but not per-architecture auxiliary binaries.
- `build/native_addons/addon_inventory.bzl` uses `repository_name: "serviceradar-addon-<id>"` for every first-party add-on bundle, and `build/native_addons/inventory_consistency_test.sh` enforces lockstep registration across `addon_inventory.bzl`, `scripts/check-native-addon-version-bumps.sh`, and `validate_addon_manifests_test` in `build/native_addons/BUILD.bazel`.
- `elixir/serviceradar_core/lib/serviceradar/edge/nats_leaf_config_generator.ex` already generates edge leaf configs (per-site JetStream domain, mTLS local/upstream blocks, `deny_exports`, optional MQTT listener, direct leaf identities, optional `credentials:` path) and provisions `KV_serviceradar-gnmi-desired` (mirror from `$JS.hub.API`) and `KV_gnmi_block_leases` (local).
- `build/packaging/packages.bzl` currently sets `RELEASE_PACKAGES = ["agent", "nats", "cli"]`, enforced by `scripts/test-release-publish-contracts.sh`.
- `go/pkg/nats/jetstreambudget/budget_test.go` checks `build/packaging/nats/systemd/serviceradar-nats.service` and `build/packaging/nats/config/jetstream-sizes.env` for non-Helm JetStream sizing parity.

## Goals / Non-Goals

- Goals:
  - Deliver, configure, monitor, upgrade, and roll back edge `nats-server` leaves exclusively through `serviceradar-agent` as a signed first-party native add-on (`nats-leaf`, launcher binary `serviceradar-nats-leaf-addon`, OCI repository `serviceradar-addon-nats-leaf`).
  - Support both `linux/amd64` and `linux/arm64` bundles pinned to the repository's `nats-server` version (`v2.14.0`).
  - Preserve JetStream state across every upgrade, reconfigure, and rollback via a version-independent `store_dir`.
  - Support zero-downtime cert and config rotation using `nats-server -t` validation and `SIGHUP` / `nats-server --signal reload`.
  - Provide clean migration from legacy systemd `serviceradar-nats.service` hosts and retire `"nats"` from `RELEASE_PACKAGES` so OS packages shrink to `["agent", "cli"]`.
- Non-Goals:
  - Replacing the Kubernetes/Helm NATS server cluster or Docker Compose central broker (`nats-server.conf` for hub/central deployments).
  - Running an in-process NATS server inside the `serviceradar-agent` Go binary (process isolation is preserved via `agent-sidecar`).
  - Changing hub-side `leafnodes {}` ingress, mTLS identity mapping, or durable leaf stream consumption owned by `add-hosted-edge-leaf-connectivity` and `add-durable-edge-leaf-delivery`.
  - Storing leaf mTLS keys or `.creds` in `platform.network_credential_secrets` / `platform.network_credential_rules` (those tables are reserved for monitored-device and third-party integration credentials).

## Decisions

### 1. Supervision Model: `agent-sidecar` with Thin Go Launcher

- **Decision:** Package `nats-leaf` with `kind: native`, `delivery: pushed-artifact`, `supervision: agent-sidecar`, `language: go`, implementing `go/pkg/addon/sdk` (`app_protocol_version: 1`). The Go launcher (`go/cmd/nats-leaf-addon`, binary `serviceradar-nats-leaf-addon`) manages the child `nats-server` process located alongside it in the extracted bundle directory.
- **Why:**
  - `agent-sidecar` matches all five sibling edge collector add-ons (`gnmi-collector`, `flow-collector`, `bmp-collector`, `trapd`, `log-collector`), requires no setuid-root systemd unit installation for normal edge hosts, applies manifest cgroup `resources` limits directly via the agent's delegated cgroup subtree, and reports live `Health()` directly to the rollout controller.
  - Because `go/cmd/nats-leaf-addon` is pure Go, `go_cross_binary` produces static `linux/amd64` and `linux/arm64` launcher binaries hermetically today without waiting for Rust cross-compilation.
- **Alternatives considered:**
  - `systemd-service` supervision (like `netprobe`): requires `serviceradar-agent-updater` privileged unit installation, complicates rollback semantics, and diverges from sibling edge collector add-ons. Rejected for the default model; legacy systemd hosts are handled by the migration path.
  - Re-implementing NATS server config/reload in `serviceradar-agent` directly: couples the base agent to `nats-server` version churn and violates the native add-on isolation boundary.

### 2. Per-Architecture Bundle Assembly (`per_arch_data_entries`)

- **Decision:** Add `nats_server_linux_arm64` to `MODULE.bazel` matching the pinned `v2.14.0` release (with SHA-256 checksum). Extend `build/native_addons/defs.bzl` with an optional `per_arch_data_entries` map keyed by `(os, arch)` so `nats_leaf_addon_bundle` packs:
  - `bin/<os>/<arch>/serviceradar-nats-leaf-addon` (Go launcher from `go_cross_binary`)
  - `bin/<os>/<arch>/nats-server` (pinned upstream binary from `@nats_server_linux_<arch>//:nats_server`, mode `0755` in the pushed-artifact tarball)
  - `addon.yaml` and `config.schema.json` (Draft 2020-12)
- **Naming:** `addon_id: "nats-leaf"`, `repository_name: "serviceradar-addon-nats-leaf"` (matching existing `addon_inventory.bzl` convention for OCI artifacts), `binary_name: "serviceradar-nats-leaf-addon"`. Both `repository_name` and the launcher/bundle artifact name (`serviceradar-nats-leaf-addon`) are validated by `inventory_consistency_test.sh` and `validate_addon_manifests_test`.
- **Versioning rule:** `addons/nats-leaf/addon.yaml` MUST bump its version whenever `go/cmd/nats-leaf-addon/`, `addons/nats-leaf/`, or the pinned `nats-server` version in `MODULE.bazel` changes. Extend `scripts/check-native-addon-version-bumps.sh` to detect changes to the `nats_server_linux_*` blocks in `MODULE.bazel`.

### 3. Bootstrap-Cycle-Free Control Plane

- **Decision:** Keep all `nats-leaf` artifact downloads, config pushes, health reporting, and rollbacks exclusively on the agent's outbound mTLS gRPC session (`Hello`, `GetConfig`, `ControlStream`) to `serviceradar-agent-gateway`.
- **Why:** If `serviceradar-agent` ever depended on the local NATS leaf to receive add-on commands or fetch bundles, a crashed or misconfigured leaf would wedge recovery. Because the control channel never traverses local NATS, a site operator can always fix a bad config, push a rotated cert, restart, upgrade, or roll back `nats-leaf` remotely.

### 4. Version-Independent JetStream `store_dir`

- **Decision:** Set the default JetStream `store_dir` to `/var/lib/serviceradar/addons/nats-leaf/jetstream` (declared in `addon.yaml` `state_dirs` and configurable within an agent-allowlisted path prefix). The extracted versioned bundle directory (`current/`) holds only binaries, manifest, and schema -- never JetStream data.
- **Why:** Upgrading or rolling back `nats-leaf` swaps the staged bundle directory and restarts the launcher against the same `store_dir`. Local mirrors (`KV_serviceradar-gnmi-desired`), fenced lease buckets (`KV_gnmi_block_leases`), and buffered streams (`metrics`, `events`, etc.) stay intact with zero re-mirroring penalty or data loss during WAN outages.
- **Safety:**
  - The launcher refuses to start if `store_dir` resolves via symlink outside the allowed state root or is writable by non-owner group/other (`mode` enforced `0750` or stricter, owned by `serviceradar`).
  - Uninstall or rollback operations MUST NOT delete `store_dir`.

### 5. Credential, TLS, and Configuration Lifecycle

- **Decision:** Extend `ServiceRadar.Edge.NatsLeafConfigGenerator` with a structured payload generator for `nats-leaf` add-on configuration (validated against `addons/nats-leaf/config.schema.json`). Core compiles:
  - Leaf configuration parameters (`server_name`, `jetstream_domain`, `local_listen`, `monitor_listen`, `upstream_url`, `jetstream_max_memory`, `jetstream_max_file`, `deny_exports`, `lame_duck_duration`, `lame_duck_grace_period`, optional `direct_leaf_identities`, optional `mqtt` block)
  - Optional NKey/JWT credentials (`creds_content`) when minted for the site by `AccountClient`
  - Local server mTLS material (`local_tls`: `ca_pem`, `cert_pem`, `key_pem`) and upstream leaf mTLS material (`upstream_tls`: `ca_pem`, `cert_pem`, `key_pem`), or explicit host-file paths where managed externally
- **Materialization and permissions:**
  - All inline PEMs, `.creds`, and the rendered `nats-leaf.conf` are written atomically (write temp file, `fsync`, rename) into a private runtime directory created with mode `0700`; every generated file containing keys, `.creds`, or rendered config is created with mode `0600`.
  - Files are removed on shutdown (never leaving stale private keys in temp paths).
  - Secret values MUST never be logged, echoed in `Health()` details, or returned in error messages.
  - These files are **infrastructure credentials** for ServiceRadar's own messaging plane, delivered over mTLS `ControlStream`, never stored in `platform.network_credential_secrets` / `platform.network_credential_rules`.
- **Validation, idempotency, and live reload:**
  - Reject mixed inline PEM + file path TLS pairs or incomplete cert/key pairs before touching the running process.
  - Compute a canonical SHA-256 digest of the effective config + credential material; if unchanged and `nats-server` is healthy, return success as a no-op.
  - Render candidate config to a staging file and execute `nats-server -c <candidate> -t` before replacing the active config. On validation failure, keep the previous config and running process intact and report the error.
  - For rotatable settings (certificates, `.creds`, `authorization`, `debug`, `leafnodes` remote changes), atomically swap runtime files and send `SIGHUP` (or execute `nats-server --signal reload=<pid>`) so active JetStream state and local client connections stay intact where NATS supports reload.
  - Changes that NATS cannot live-reload (such as `listen`, `http_port`, `jetstream.store_dir`, or `jetstream.domain`) trigger a controlled lame-duck restart instead of a silent partial reload.

### 6. Health Probing and Graceful Drain

- **Decision:** Configure `nats-server` with a loopback-only HTTP monitoring listener (`http: 127.0.0.1:8222` by default; configurable port, rejecting non-loopback bind addresses unless explicitly permitted by schema override).
- **Health probes:**
  - The launcher polls `http://127.0.0.1:<monitor_port>/healthz?js-enabled-only=true` (verifying process liveness and JetStream readiness) and `http://127.0.0.1:<monitor_port>/leafz` (verifying upstream remote link state) and `/varz` (store usage metrics, uptime, config reload timestamp).
  - Mapping to add-on `Health()` RPC states:
    - Before first valid `Configure()`: `Degraded` (`unconfigured` / `awaiting configuration`)
    - `nats-server` running and `/healthz` returns 200 with JetStream enabled: `Healthy` (`running`) with redacted `details` (`config_hash`, `store_dir`, `jetstream_ready`, `upstream_connected`, `leaf_remotes`, `file_store_bytes`, `memory_store_bytes`). Upstream disconnection while local JetStream is healthy reports `Healthy` with `upstream_connected: false` (so a WAN outage does not trigger a pointless local rollback loop that drops buffered data!), while surfacing the disconnected state in UI/API telemetry.
    - `nats-server` running but `/healthz` fails readiness: `Degraded` (`degraded`) with bounded error summary.
    - `nats-server` exited unexpectedly or failed startup: `Unhealthy` / `Degraded` (`failed`) with redacted exit reason so the rollout controller halts promotion and rolls back to the previous signed bundle.
- **Graceful drain (`SIGTERM` / `ldm`):**
  - Configure `lame_duck_duration` (default `15s`) and `lame_duck_grace_period` (default `5s`) in the rendered config.
  - On `Shutdown()` (or before a non-reloadable restart), trigger `nats-server --signal ldm=<pid>` (falling back to `SIGTERM` if needed) and wait up to the configured drain timeout plus a 5-second grace period for clean client evacuation and JetStream flush before exiting.
  - Sibling edge collector add-ons (`gnmi-collector`, `flow-collector`, `bmp-collector`, `trapd`, `log-collector`) reconnect to `tls://127.0.0.1:4222` automatically once the upgraded server starts.

### 7. API-First and UI Management

- **Decision:** Reuse existing native add-on profile, assignment, package, and fleet rollout controllers (`addon_package_controller.ex`, `addon_fleet_controller.ex`) and LiveView pages (`addon_package_live`, `addon_fleet_live`). Extend `edge_site_controller.ex` (`GET /api/admin/edge-sites`, `GET /api/admin/edge-sites/:id`) and `edge_sites_live` to project `nats-leaf` add-on assignment status, JetStream readiness, upstream link state, and `store_dir` disk usage derived from add-on health details.
- **Access control:** All routes enforce existing `settings.edge.manage` / add-on RBAC policies. Any new edge-site or add-on health field exposed to narrow-scoped CLI/mobile clients stays inside existing `ServiceRadarWebNGWeb.Auth.NarrowScopes` allowlists (or is explicitly registered with positive and negative route tests).
- **No LiveView-only actions:** All mutations (create profile, assign add-on, trigger rollout, roll back, request migration dry-run) go through shared domain modules and authenticated HTTP/JSON APIs.

### 8. Migration from Standalone `serviceradar-nats` and Package Retirement

- **Phase A (Coexistence & opt-in adoption):**
  - Ship `serviceradar-addon-nats-leaf` while `"nats"` remains in `RELEASE_PACKAGES`.
  - Pre-flight port conflict check: before starting `nats-server`, the launcher checks whether the target client port (`4222`) or monitor port (`8222`) is already bound by another process. If bound (for example by an active systemd `serviceradar-nats.service`), startup fails closed with a clear diagnostic error instead of crash-looping or corrupting state.
- **Phase B (Host migration runbook & helper):**
  - Provide an explicit, reversible migration procedure (documented and supported via `srctl` / runbook):
    1. Confirm `serviceradar-agent` is connected over `ControlStream` and the target `nats-leaf` add-on bundle is staged.
    2. Stop and disable legacy `serviceradar-nats.service` (`systemctl stop serviceradar-nats && systemctl disable serviceradar-nats`).
    3. Optional `store_dir` handoff: copy `/var/lib/nats/jetstream` to `/var/lib/serviceradar/addons/nats-leaf/jetstream`, assign ownership `serviceradar:serviceradar` and mode `0750`, verify file count/size checksum parity, and leave `/var/lib/nats/jetstream` untouched as a rollback backup.
    4. Assign the `nats-leaf` add-on profile to the agent; verify `Health()` reports `jetstream_ready: true`, `upstream_connected: true`, and `KV_serviceradar-gnmi-desired` mirrors cleanly.
    5. Remove the legacy OS package (`apt remove serviceradar-nats` or `dnf remove serviceradar-nats`) and delete the backup directory only after operator sign-off.
- **Phase C (Package retirement):**
  - Update `add-cli-latest-edge-packages` / `js/cli` `edge install leaf` to assign/check the `nats-leaf` add-on rather than downloading `serviceradar-nats`.
  - Remove `"nats"` from `RELEASE_PACKAGES` in `build/packaging/packages.bzl`, shrinking OS packages to `["agent", "cli"]`.
  - Update `scripts/test-release-publish-contracts.sh` to assert `required = {"agent", "cli"}` and add `"nats"` to `forbidden` (once retired).
  - Update `go/pkg/nats/jetstreambudget/budget_test.go` to reflect that `nats-leaf` ships as a native add-on (and keep checking `build/packaging/nats/config/jetstream-sizes.env` only as long as `PACKAGES["nats"]` remains in `packages.bzl` for local/legacy builds).
  - Update `go/pkg/agent/managed_certificates_linux_test.go` and `NatsLeafConfigGenerator.generate_setup_script` / `generate_readme` documentation for deprecated standalone package instructions.

## Risks / Trade-offs

- **Risk: WAN outage mistaken for bad upgrade, triggering rollback loop.**
  - Mitigation: `Health()` separates local JetStream readiness (`Healthy`) from upstream connectivity (`upstream_connected: false`). Only local process crash or failed JetStream `/healthz` triggers rollout failure/rollback.
- **Risk: Dual-running `serviceradar-nats.service` and `nats-leaf` add-on on the same host.**
  - Mitigation: Pre-flight TCP bind check on client port (`4222`) and monitor port (`8222`) fails closed with a descriptive error naming the port conflict.
- **Risk: Non-reloadable config change causes brief collector disconnect.**
  - Mitigation: Lame-duck mode (`ldm`) drains clients cleanly and flushes JetStream before restart; sibling edge collector add-ons reconnect automatically against the loopback listener with no lost buffered data.
- **Risk: `store_dir` exhaustion on constrained edge hosts.**
  - Mitigation: `config.schema.json` requires finite positive `jetstream_max_memory` and `jetstream_max_file` values (never unlimited), matching the `jetstream-storage-budget` invariant, and `Health()` details report current store byte usage.
- **Risk: Stale secret files left behind after crash.**
  - Mitigation: Launcher recreates/cleans its private `0700` runtime directory on startup and removes files on graceful shutdown; all files are strictly `0600`.
- **Risk: `linux/arm64` upstream binary drift from `linux/amd64`.**
  - Mitigation: Pin both `nats_server_linux_amd64` and `nats_server_linux_arm64` to the exact same version in `MODULE.bazel`, and enforce version-bump checks when either archive changes.

## Migration Plan

1. Merge this OpenSpec proposal after review and approval.
2. Land Phase 1 (Bazel `nats_server_linux_arm64` + `per_arch_data_entries` + `go/cmd/nats-leaf-addon` + `addons/nats-leaf/` + CI guards).
3. Land Phase 2 (Core `NatsLeafConfigGenerator` add-on payload + edge-site API/UI health & `store_dir` projection + migration runbook).
4. Validate on a synthetic-equivalent dual-arch test fleet (`edge-site-alpha`, `192.0.2.10`, `nats-hub.example.test:7422`): fresh install, WAN disconnect/reconnect, live cert rotation via `SIGHUP`, invalid-config rejection, `store_dir` preservation across upgrade and rollback, port-4222 conflict rejection, and legacy systemd `store_dir` handoff.
5. Land Phase 3 (coordinate `add-cli-latest-edge-packages` update, remove `"nats"` from `RELEASE_PACKAGES`, update contract tests and `budget_test.go`, update operator docs).

## Open Questions

- Should `serviceradar-agent` enforce a minimum `base_agent` version newer than `1.2.0` in `addons/nats-leaf/addon.yaml` if new agent-side `state_dirs` ownership or cgroup delegation checks are added, or is `>=1.2.0` sufficient?
- Should `PACKAGES["nats"]` remain buildable locally in `build/packaging/packages.bzl` (removed only from `RELEASE_PACKAGES`) for one release cycle, or be removed from `PACKAGES` in the same retirement PR?
