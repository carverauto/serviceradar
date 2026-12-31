# Change: Manage the Edge NATS Leaf as a First-Party Native Add-on

## Why

Edge sites run a local `nats-server` leaf node for JetStream buffering, desired-state mirrors (`KV_serviceradar-gnmi-desired`), fenced HA leases (`KV_gnmi_block_leases`), and upstream mTLS fan-in. While every edge collector (`gnmi-collector`, `flow-collector`, `bmp-collector`, `trapd`, and `log-collector`) already ships as a first-party native add-on managed by `serviceradar-agent`, the leaf itself still requires installing and upgrading a standalone `serviceradar-nats` `.deb`/`.rpm` package, running `setup.sh`, and managing `serviceradar-nats.service` outside the agent lifecycle.

Because `serviceradar-agent` communicates with `serviceradar-agent-gateway` over outbound mTLS gRPC (`ControlStream`) with no dependency on local NATS, there is no bootstrap cycle preventing the agent from delivering, configuring, health-checking, upgrading, and rolling back `nats-leaf` just like sibling edge add-ons. Moving `nats-leaf` onto the native add-on plane eliminates the last manual OS package for edge data-plane deployments and allows retiring `"nats"` from `RELEASE_PACKAGES` (shrinking standalone OS packages to `["agent", "cli"]`).

## What Changes

- **New first-party `nats-leaf` native add-on (`serviceradar-nats-leaf-addon`):**
  - Package the pinned upstream `nats-server` binary (currently `v2.14.0` in `MODULE.bazel`, adding `nats_server_linux_arm64` alongside `nats_server_linux_amd64`) together with a thin Go `agent-sidecar` launcher (`go/cmd/nats-leaf-addon`, binary `serviceradar-nats-leaf-addon`) implementing `go/pkg/addon/sdk` over go-plugin gRPC (`app_protocol_version: 1`).
  - Add `addons/nats-leaf/addon.yaml` (`kind: native`, `delivery: pushed-artifact`, `supervision: agent-sidecar`, `language: go`), Draft 2020-12 `addons/nats-leaf/config.schema.json`, and register the signed Bazel OCI bundle `serviceradar-addon-nats-leaf` in `build/native_addons/addon_inventory.bzl`, `build/native_addons/BUILD.bazel` (`validate_addon_manifests_test`), and `scripts/check-native-addon-version-bumps.sh`.
  - Extend `build/native_addons/defs.bzl` with per-architecture auxiliary binary packaging (`per_arch_data_entries`) so each platform bundle ships the matching `nats-server` binary alongside the cross-compiled launcher.
- **Bootstrap-cycle-free supervision:**
  - Rely solely on the agent's outbound mTLS gRPC control channel (`Hello`, `GetConfig`, `ControlStream`) to fetch, configure, upgrade, and roll back `nats-leaf` even when local NATS is stopped, crashed, or unconfigured.
- **Persistent, version-independent JetStream storage:**
  - Declare `/var/lib/serviceradar/addons/nats-leaf/jetstream` in `state_dirs` so JetStream mirrors, KV buckets, and buffered telemetry survive add-on version swaps, upgrades, and rollbacks untouched.
- **Credential, TLS, and live-reload config lifecycle:**
  - Reuse Core's `ServiceRadar.Edge.NatsLeafConfigGenerator` to compile leaf configuration, optional NKey/JWT `.creds`, and mTLS certs delivered over `ControlStream` and materialized into mode-`0600` runtime files inside a private runtime directory (infrastructure credentials only, never stored in CNPG user-credential tables).
  - Validate candidate config via `nats-server -t` before swap, skip identical configs by canonical SHA-256 digest, and live-reload (`SIGHUP` / `nats-server --signal reload`) on cert or config rotation without dropping JetStream state.
- **Health probing and graceful drain:**
  - Bind the NATS HTTP monitoring endpoint to loopback (`127.0.0.1:8222/healthz` with JetStream readiness) and wire it into the add-on `Health()` RPC alongside upstream leaf link state from `/leafz`.
  - Perform graceful drain (`SIGTERM` / lame-duck mode `ldm`) during upgrades and rollbacks so sibling collector add-ons reconnect cleanly.
- **API-first and UI management:**
  - Manage `nats-leaf` through existing native add-on profiles, assignments, fleet rollout APIs (`addon_fleet_controller.ex`, `addon_package_controller.ex`), and LiveView UI (`addon_fleet_live`, `addon_package_live`), and surface leaf connectivity, JetStream readiness, and `store_dir` usage in the edge-site HTTP API and UI.
- **Migration and `serviceradar-nats` package retirement:**
  - Provide a pre-flight port `4222` (and monitor port `8222`) conflict check and optional `store_dir` handoff from `/var/lib/nats/jetstream` for hosts running legacy systemd `serviceradar-nats.service`.
  - **BREAKING (after migration window):** Remove `"nats"` from `RELEASE_PACKAGES` in `build/packaging/packages.bzl`, shrinking published OS packages to `["agent", "cli"]`, and update `scripts/test-release-publish-contracts.sh` and `go/pkg/nats/jetstreambudget/budget_test.go`.

## Impact

- Affected specs:
  - `nats-leaf-native-addon` (new capability)
  - `jetstream-storage-budget` (modified `Non-Helm installs ship explicit profile sizes that fit` to cover retired release packaging and add-on profile sizing)
- Affected code:
  - New: `go/cmd/nats-leaf-addon/`, `addons/nats-leaf/`
  - Modified: `MODULE.bazel` (add `nats_server_linux_arm64`), `build/native_addons/defs.bzl`, `build/native_addons/addon_inventory.bzl`, `build/native_addons/BUILD.bazel`, `scripts/check-native-addon-version-bumps.sh`
  - Modified: `elixir/serviceradar_core/lib/serviceradar/edge/nats_leaf_config_generator.ex`, `elixir/web-ng/lib/serviceradar_web_ng/edge/managed_component_configuration.ex`, `elixir/web-ng/lib/serviceradar_web_ng_web/controllers/api/edge_site_controller.ex`, edge-site LiveViews, and `ServiceRadarWebNGWeb.Auth.NarrowScopes` if new routes are exposed to narrow CLI scopes
  - Modified (retirement phase): `build/packaging/packages.bzl`, `scripts/test-release-publish-contracts.sh`, `go/pkg/nats/jetstreambudget/budget_test.go`
- Related active OpenSpec changes (coordinate at archive time):
  - `add-edge-collector-native-addons`: defines the sibling edge-collector add-on pattern reused here.
  - `add-cli-latest-edge-packages`: references downloading `serviceradar-nats` in `edge install leaf`; update to guide operators to `nats-leaf` native add-on assignment once `"nats"` leaves `RELEASE_PACKAGES`.
  - `add-hosted-edge-leaf-connectivity` and `add-durable-edge-leaf-delivery`: remain authoritative for hub-side `leafnodes {}` ingress, mTLS leaf authentication, and durable leaf stream consumption; this change only changes how the leaf runtime itself is delivered and supervised on edge hosts.
- Architectural invariants preserved:
  - All metrics and telemetry continue to flow through NATS JetStream first; no direct-to-DB writes are introduced.
  - Leaf mTLS keys and optional `.creds` remain infrastructure credentials delivered over mTLS `ControlStream`, never placed in `platform.network_credential_secrets` or `platform.network_credential_rules`.
  - All examples and fixtures in this proposal are synthetic and ASCII-only.
