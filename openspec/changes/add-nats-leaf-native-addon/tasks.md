## 1. Bazel & Native Add-on Bundle Infrastructure
- [x] 1.1 Add `nats_server_linux_arm64` `http_archive` pinned to the same `nats-server` version (`v2.14.0`) as `nats_server_linux_amd64` in `MODULE.bazel` with verified SHA-256 checksum.
- [x] 1.2 Extend `build/native_addons/defs.bzl` to support optional `per_arch_data_entries` so bundles can ship architecture-matched auxiliary binaries (mode `0755` in pushed-artifact tarballs) alongside cross-compiled Go launchers.
- [x] 1.3 Add `addons/nats-leaf/addon.yaml` (`kind: native`, `delivery: pushed-artifact`, `supervision: agent-sidecar`, `language: go`, `state_dirs: ["/var/lib/serviceradar/addons/nats-leaf/jetstream"]`, resource limits, and `capabilities: ["nats-leaf:v1"]`) and Draft 2020-12 `addons/nats-leaf/config.schema.json`.
- [x] 1.4 Register `nats_leaf_addon_bundle` (`addon_id: "nats-leaf"`, `repository_name: "serviceradar-addon-nats-leaf"`, `binary_name: "serviceradar-nats-leaf-addon"`, platforms `linux/amd64` and `linux/arm64`) in `build/native_addons/addon_inventory.bzl`.
- [x] 1.5 Add `//addons/nats-leaf:addon.yaml` to `validate_addon_manifests_test` in `build/native_addons/BUILD.bazel` and register `nats-leaf` (including `MODULE.bazel` `nats_server_linux_*` version drift detection) in `scripts/check-native-addon-version-bumps.sh`.
- [x] 1.6 Verify `//build/native_addons:inventory_consistency_test`, `//build/native_addons:validate_addon_manifests_test`, and `//build/native_addons:build_gates_test`.

## 2. Go Launcher (`go/cmd/nats-leaf-addon`)
- [x] 2.1 Implement the `go/pkg/addon/sdk` `agent-sidecar` binary wrapping the sibling `nats-server` binary (resolved relative to the launcher executable path).
- [x] 2.2 Implement strict config parsing, schema-aligned validation (including finite positive `jetstream_max_memory` and `jetstream_max_file`), canonical SHA-256 digest no-op detection, and mixed/partial TLS rejection.
- [x] 2.3 Implement atomic `0700` runtime directory and `0600` file materialization for rendered `nats-leaf.conf`, local/upstream TLS certs/keys, and optional `.creds`, with secret redaction across logs/errors and cleanup on shutdown.
- [x] 2.4 Enforce `store_dir` symlink/ownership safety checks (refusing symlinks outside the allowed root) and preserve `store_dir` across upgrades, rollbacks, and uninstalls.
- [x] 2.5 Implement pre-flight TCP port conflict checks on client (`4222`) and monitor (`8222`) ports before starting `nats-server`, failing closed with a clear diagnostic error on collision.
- [x] 2.6 Implement `nats-server -c <candidate> -t` validation before swapping config, `SIGHUP` / `nats-server --signal reload` for live-reloadable cert/config rotations, and controlled lame-duck restart for non-reloadable structural changes.
- [x] 2.7 Wire loopback HTTP monitoring (`127.0.0.1:8222/healthz?js-enabled-only=true`, `/leafz`, `/varz`) into the `Health()` RPC, distinguishing `unconfigured`, `running` (including `upstream_connected` without triggering WAN-outage rollbacks), `degraded`, and `failed` states.
- [x] 2.8 Implement graceful `Shutdown()` using `nats-server --signal ldm` (with `SIGTERM` fallback) waiting up to `lame_duck_duration` plus grace period before exit.
- [x] 2.9 Add focused unit/integration tests using strictly synthetic configs, keys, and ephemeral ports (`127.0.0.1:0`) covering invalid config preservation, no-op digest, live reload, port conflict failure, `store_dir` persistence across restart, health mapping, and graceful drain.

## 3. Control Plane, API-First & UI Integration
- [x] 3.1 Extend `ServiceRadar.Edge.NatsLeafConfigGenerator` with a structured payload compiler for the `nats-leaf` native add-on config schema (reusing existing `deny_exports`, JetStream domain, mTLS, optional `.creds`, optional MQTT, and direct-identity helpers; infra credentials delivered over `ControlStream` only, never CNPG user-credential tables).
- [x] 3.2 Update `ServiceRadarWebNG.Edge.ManagedComponentConfiguration` and add-on profile/assignment flows so `nats-leaf` can be deployed and configured through existing native add-on HTTP APIs and LiveView UI without manual OS package setup.
- [x] 3.3 Project `nats-leaf` add-on status, `jetstream_ready`, `upstream_connected`, and `store_dir` byte usage in `EdgeSiteController` (`GET /api/admin/edge-sites`, `GET /api/admin/edge-sites/:id`) and `edge_sites_live`, registering any narrow-scoped route changes in `ServiceRadarWebNGWeb.Auth.NarrowScopes` with positive and negative tests.
- [ ] 3.4 Verify recovery with local NATS stopped/crashed (proving `ControlStream` bootstrap independence end to end). (Pending live fleet/agent-gateway verification alongside `SidecarStatus.details` forwarding.)

## 4. Migration Tooling & Documentation
- [x] 4.1 Write the migration runbook under `docs/` (`docs/nats-leaf-addon-migration-runbook.md`) covering legacy `serviceradar-nats.service` stop/disable, optional `store_dir` handoff from `/var/lib/nats/jetstream` to `/var/lib/serviceradar/addons/nats-leaf/jetstream` with checksum/ownership checks and rollback backup retention, and post-migration verification.
- [x] 4.2 Add `srctl` pre-flight check guidance (or command support) for port `4222`/`8222` conflicts and `store_dir` handoff verification.
- [ ] 4.3 Update operator docs (`docs/docs/`) and coordinate with `add-cli-latest-edge-packages` so `edge install leaf` points at the `nats-leaf` native add-on flow. (`docs/docs/` updated; `add-cli-latest-edge-packages` / `js/cli` `edge install leaf` coordination pending follow-up.)

## 5. `serviceradar-nats` OS Package Retirement
- [ ] 5.1 Verify dual-arch (`linux/amd64`, `linux/arm64`) signed add-on rollout, live cert rotation, `store_dir` preservation across upgrade/rollback, WAN disconnect resilience, and legacy migration on synthetic-equivalent test hosts. (Pending live dual-arch test fleet validation.)
- [x] 5.2 Remove `"nats"` from `RELEASE_PACKAGES` in `build/packaging/packages.bzl`, shrinking OS release packages to `["agent", "cli"]`.
- [x] 5.3 Update `scripts/test-release-publish-contracts.sh` to assert `RELEASE_PACKAGES == {"agent", "cli"}` and forbid `"nats"` from release artifacts.
- [x] 5.4 Update `go/pkg/nats/jetstreambudget/budget_test.go` and `go/pkg/agent/managed_certificates_linux_test.go` to reflect the retired standalone release package while preserving explicit sizing checks for remaining packaged/Compose installs.
- [x] 5.5 Update `NatsLeafConfigGenerator.generate_setup_script` and `generate_readme` (or deprecate/remove them once unmanaged bundle retirement completes).
