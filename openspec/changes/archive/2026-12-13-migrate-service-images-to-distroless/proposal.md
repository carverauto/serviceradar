# Change: Migrate ServiceRadar service images to non-root distroless bases

## Why

Most ServiceRadar first-party service images still layer onto full Alpine, Debian, or Ubuntu base images and inject common shell utilities (`curl`, `jq`, `grpcurl`, `wait-for-port`), leaving `/bin/sh`, `/bin/bash`, and package tooling reachable inside production pods (GitHub #3459). Moving every first-party service image except the explicit operator toolbox (`serviceradar-tools`) and documented infrastructure bases (`serviceradar-cnpg`, `arc-runner`) to non-root, shell-free `scratch` / Debian 13 distroless bases reduces container attack surface, shrinks image footprints, and enforces shell absence in CI.

## What Changes

- Mirror and digest-pin multi-arch (`linux/amd64`, `linux/arm64/v8`) `gcr.io/distroless/static-debian13:nonroot` and `gcr.io/distroless/cc-debian13:nonroot` bases in `MODULE.bazel` and expose declarative `distroless_static` and `distroless_cc` runtimes in `docker/images/service_images.bzl` using numeric non-root UID `10001` (`serviceradar`, `/sbin/nologin`) without `_common_tools_layers()`.
- Add a Bazel OCI contract test (`//docker/images:distroless_contract_test`) inspecting every multi-arch service image index for shell binaries (`/bin/sh`, `/bin/bash`, `/bin/ash`, `/bin/dash`, `/bin/busybox`, `/usr/bin/sh`, `/usr/bin/bash`, `/usr/bin/ash`, `/usr/bin/dash`, `/usr/bin/busybox`) and non-root numeric `User` configuration, with an explicit allowlist covering permanent exceptions (`serviceradar-tools`) and staged migration phases.
- **Phase 1 (5 images):** Migrate `serviceradar-faker`, `serviceradar-agent`, `serviceradar-bmp-collector`, `serviceradar-dgraph-migrate`, and `serviceradar-flow-collector` to `distroless_static` / `distroless_cc`, replacing shell-based probes and job wrappers with native binary flags/env controls in `rust/flow-collector`, `rust/dgraph-topology`, and `go/cmd/agent`.
- **Phase 2 (5 images):** Replace thin shell entrypoint scripts on `serviceradar-datasvc`, `serviceradar-log-collector`, `serviceradar-trapd`, `serviceradar-config-updater`, and `serviceradar-cert-generator` (porting `entrypoint-certs.sh` + `openssl` CLI usage to a static Go `crypto/x509` binary) and migrate all five to `distroless_static` / `distroless_cc`.
- **Phase 3 (4 images):** Replace Mix's generated `#!/bin/sh` release launcher with a compiled static release launcher preserving `start`, `eval`, `rpc`, and `pid`, eliminate Helm `/bin/sh` wrappers on Elixir workloads, and migrate `serviceradar-web-ng`, `serviceradar-core-elx`, `serviceradar-agent-gateway`, and `serviceradar-nvr` to `distroless_cc` (Debian 13 `glibc 2.41 >= 2.38`) plus minimal pinned runtime library layers.
- Keep `serviceradar-tools` (operator shell toolbox), `serviceradar-cnpg` (PostgreSQL operator base), and `arc-runner` (CI runner) as explicit, documented shell-capable exceptions.

## Impact

- Affected specs: `container-image-builds`
- Affected code:
  - `MODULE.bazel`, `docker/images/service_images.bzl`, `docker/images/BUILD.bazel`, `docker/images/distroless_contract_test.go`
  - Phase 1: `rust/flow-collector/`, `rust/dgraph-topology/`, `go/cmd/agent/`, `helm/serviceradar/templates/flow-collector.yaml`, `helm/serviceradar/templates/dgraph-schema-job.yaml`, `docker-compose.yml`, `docker-compose.dev.yml`
  - Phase 2: `go/cmd/data-services/`, `rust/log-collector/`, `rust/trapd/`, `go/cmd/cli/`, new Go cert-generator binary, `docker/compose/`
  - Phase 3: static Elixir release launcher, `docker/images/release_images.bzl`, Elixir Helm templates and Compose healthchecks
