## 1. Base Images and Contract Gate (Phase 1)
- [x] 1.1 Mirror `gcr.io/distroless/static-debian13:nonroot` and `gcr.io/distroless/cc-debian13:nonroot` to `registry.carverauto.dev/mirror/distroless/` preserving multi-arch digests.
- [x] 1.2 Pin `distroless_static_debian13` and `distroless_cc_debian13` in `MODULE.bazel` and add `distroless_static` / `distroless_cc` runtimes plus `/sbin/nologin` `serviceradar_distroless_user_layer` in `docker/images/service_images.bzl`.
- [x] 1.3 Add `//docker/images:distroless_contract_test` asserting zero shell binaries and non-root numeric `User` across all non-allowlisted multi-arch OCI image indexes.

## 2. Phase 1 Image Migrations (5 Images)
- [x] 2.1 Migrate `serviceradar-faker` to `runtime = "distroless_static"` and remove its shell healthcheck from `docker-compose.dev.yml`.
- [x] 2.2 Migrate `serviceradar-bmp-collector` to `runtime = "distroless_cc"`.
- [x] 2.3 Add native `--check-ready` and `--check-live` probe flags to `rust/flow-collector`, update `helm/serviceradar/templates/flow-collector.yaml` probes, and migrate `serviceradar-flow-collector` to `runtime = "distroless_cc"`.
- [x] 2.4 Add opt-in env-driven retry (`DGRAPH_MIGRATE_RETRY_ATTEMPTS`, `DGRAPH_MIGRATE_RETRY_DELAY_SECS`) and `DGRAPH_MIGRATE_EXIT_ZERO_ON_APPLY` support to `rust/dgraph-topology/src/bin/dgraph-migrate.rs`, update `helm/serviceradar/templates/dgraph-schema-job.yaml` (embedding `sslrootcert=` directly in `DGRAPH_URL`), its Helm unit test, and `docker-compose.yml`, and migrate `serviceradar-dgraph-migrate` to `runtime = "distroless_cc"`.
- [x] 2.5 Replace the packaged `#!/bin/sh` wrapper in `agent_image_amd64` with a symlink to `serviceradar-agent-seed`, add `-healthcheck` to `go/cmd/agent` for `docker-compose.yml`, and migrate `serviceradar-agent` to `runtime = "distroless_static"`.
- [x] 2.6 Verify Phase 1 Rust/Go unit tests, Helm template tests, `multiarch_index_test`, and `distroless_contract_test` via Bazel RBE (`--config=remote`).

## 3. Phase 2 Image Migrations (5 Images)
- [x] 3.1 Replace `entrypoint-datasvc.sh` with native env/wait handling in `go/cmd/data-services` and migrate `serviceradar-datasvc` to `distroless_static`.
- [x] 3.2 Replace `entrypoint-log-collector.sh` with native env overrides in `rust/log-collector` and migrate `serviceradar-log-collector` to `distroless_cc`.
- [x] 3.3 Replace `entrypoint-trapd.sh` with native env overrides in `rust/trapd` and migrate `serviceradar-trapd` to `distroless_cc`.
- [x] 3.4 Move `update-config.sh` logic into a `srctl` subcommand (`compose-update-config`) and migrate `serviceradar-config-updater` to `distroless_static`.
- [x] 3.5 Port `entrypoint-certs.sh` (`openssl` CLI) to a static Go `crypto/x509` binary (`go/cmd/tools/cert-generator`) and migrate `serviceradar-cert-generator` to `distroless_static`.
- [x] 3.6 Move the five Phase 2 indexes into `distroless_contract_test` coverage, bringing the total to 12 indexes across `linux/amd64` and `linux/arm64/v8`.

## 4. Phase 3 Image Migrations (4 Elixir Images)
- [ ] 4.1 Implement a compiled static Elixir release launcher supporting `start`, `eval`, `rpc`, and `pid` without `/bin/sh`.
- [ ] 4.2 Replace Helm/Compose `/bin/sh` commands on `web-ng`, `core-elx`, `agent-gateway`, and `nvr` with direct binary invocations and non-shell probes.
- [ ] 4.3 Migrate `serviceradar-web-ng`, `serviceradar-core-elx`, `serviceradar-agent-gateway`, and `serviceradar-nvr` to `distroless_cc` + minimal pinned runtime library layers.
- [ ] 4.4 Empty the pending-migration allowlist in `distroless_contract_test` leaving only permanent exception `serviceradar-tools`.
