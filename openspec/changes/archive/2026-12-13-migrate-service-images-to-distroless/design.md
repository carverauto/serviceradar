# Design: Non-Root Distroless Service Images (#3459)

## Context

Before migration, all 17 multi-arch service images in `docker/images/BUILD.bazel` ran as non-root `USER 10001` (`serviceradar`). Two (`serviceradar-trivy-sidecar`, `serviceradar-k8s-inventory`) already used `scratch`. The remaining images used Alpine, Debian slim, or Ubuntu bases with common tool layers.

## Key Architectural Decisions

### 1. Debian 13 Distroless Bases (`static-debian13` and `cc-debian13`)
- **Decision:** Mirror and digest-pin `gcr.io/distroless/static-debian13:nonroot` and `gcr.io/distroless/cc-debian13:nonroot` under `registry.carverauto.dev/mirror/distroless/...` in `MODULE.bazel`.
- **Rationale:**
  - `static-debian13:nonroot` provides CA certificates, `tzdata`, `/tmp`, and zero shell for statically linked Go / musl Rust binaries without duplicating CA bundle plumbing per image.
  - `cc-debian13:nonroot` provides `glibc 2.41`, `libstdc++`, `libgcc_s`, CA certificates, `tzdata`, and zero shell. Prebuilt OTP 29 `beam.smp` binaries require `GLIBC_2.38`, so Debian 12 (`glibc 2.36`) cannot boot Elixir images. Using Debian 13 (`glibc 2.41`) lets Rust and Elixir images share a single distroless base profile.
  - Both bases are multi-arch (`linux/amd64` + `linux/arm64/v8`).

### 2. Preserve UID/GID `10001:10001` (`serviceradar`)
- **Decision:** Keep numeric `user = "10001"` on every service image via a distroless-specific user layer (`serviceradar_distroless_user_layer`) whose `/etc/passwd` login shell is `/sbin/nologin` (instead of `/bin/sh`) and which creates the standard writable `/home/serviceradar`, `/app`, and `/var/lib/serviceradar` directories owned by `10001:10001`.
- **Rationale:** Existing PVCs, Helm `fsGroup: 10001` / `runAsUser: 10001`, and `podSecurityContext` helpers already expect UID `10001`. Switching to distroless's default `65532` would break stateful PVCs on rollout.

### 3. Eliminate Shell Probes and Entrypoint Wrappers Before Removing the Shell
- **Phase 1:**
  - `serviceradar-flow-collector`: Add `--check-ready` (verifies the readiness marker resolved from `FLOW_COLLECTOR_READY_PATH`, config `ready_state_path`, or the default `/var/lib/serviceradar/flow-collector.ready` exists as a regular file) and `--check-live` (checks `/proc` for a live sibling `serviceradar-flow-collector` process, preserving socket-saturation isolation without `/bin/sh` or `pgrep`). Update `helm/serviceradar/templates/flow-collector.yaml` probes accordingly.
  - `serviceradar-dgraph-migrate`: Add env-controlled retry and exit-zero-on-apply support (`DGRAPH_MIGRATE_EXIT_ZERO_ON_APPLY`, `DGRAPH_MIGRATE_RETRY_ATTEMPTS`, `DGRAPH_MIGRATE_RETRY_DELAY_SECS`) in `rust/dgraph-topology/src/bin/dgraph-migrate.rs` while leaving default exit codes (`0` already current, `10` schema applied) unchanged. Update `helm/serviceradar/templates/dgraph-schema-job.yaml` (passing `sslrootcert=/etc/dgraph-ca/ca.crt` directly in `DGRAPH_URL` when `verify-ca` is active) and `docker-compose.yml` to invoke `/usr/local/bin/dgraph-migrate` directly.
  - `serviceradar-agent`: Replace the packaged `#!/bin/sh` systemd seed-refresh script at `/usr/local/bin/serviceradar-agent` inside the OCI image with a symlink to `/usr/local/lib/serviceradar/agent/serviceradar-agent-seed` (keeping `build/packaging/agent/bin/serviceradar-agent` untouched for RPM/DEB systemd packages), and add `-healthcheck` to `go/cmd/agent` so `docker-compose.yml` stops using `CMD-SHELL pgrep`.
  - `serviceradar-bmp-collector` and `serviceradar-faker`: Direct binary entrypoints with TCP/HTTP probes in Helm; remove the shell healthcheck for `faker` from `docker-compose.dev.yml` and migrate straight to `distroless_cc` and `distroless_static`.
- **Phase 2:**
  - Port env-to-config overrides and port-wait logic into `datasvc`, `log-collector`, `trapd`, and `srctl` (`config-updater`), and replace `entrypoint-certs.sh` (`openssl` CLI) with a static Go `crypto/x509` cert-generator binary on `distroless_static`.
- **Phase 3:**
  - The static launcher at `/app/bin/serviceradar_<app>` supports `start`, `eval`, `rpc`, `pid`, and `remote`. It starts `epmd -daemon` directly when needed and replaces itself with `erlexec`.

### 4. CI Contract Enforcement
- **Decision:** Add `//docker/images:distroless_contract_test` inspecting all `_MULTIARCH_INDEXES` OCI tar layers and image configs across both `linux/amd64` and `linux/arm64`.
- **Contract:** Every non-allowlisted image MUST contain zero shell binaries (`/bin/sh`, `/bin/bash`, `/bin/ash`, `/bin/dash`, `/bin/busybox`, `/usr/bin/sh`, `/usr/bin/bash`, `/usr/bin/ash`, `/usr/bin/dash`, `/usr/bin/busybox`) and declare a numeric non-root `Config.User`.
- **Coverage:** The pending migration list is empty. The contract checks ELF entrypoints and resolves shared-library dependencies for the selected executables and NIFs. `tools_image_multiarch` (`serviceradar-tools`) is the sole shell-capable index in this set.

## Risks / Trade-offs
- **Debugging without a shell:** See the [Tools Pod guide](../../../docs/docs/tools.md) for shell diagnostics and the [Compose setup guide](../../../docs/docs/docker-setup.md#common-commands) for direct BEAM diagnostics.
- **Unnoticed shell dependencies in Compose or Helm:** Every image migration MUST audit both `helm/serviceradar/templates/` and `docker-compose*.yml` for `CMD-SHELL`, `exec` probes, `command: ["/bin/sh", ...]`, and `entrypoint` overrides before switching its base.
