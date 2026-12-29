---
name: serviceradar-bazel-guardrails
description: Use before building, testing, creating a worktree, adding scripts, handling generated Bazel artifacts, changing native add-ons, or adding serviceradar_core tests.
user-invocable: false
metadata:
  internal: true
---

# ServiceRadar Bazel Build, Test, and Guardrails

For the `.bazelrc.remote` / `.bazelrc.local` worktree symlink rule, see [AGENTS.md](../../../AGENTS.md).

## Build & Test Commands

- **Full unit suite (matches CI): `make test`** — runs
  `bazel test -c opt --config=remote //... --test_tag_filters=-integration_test,-acceptance_test`.
  Use `--config=remote` (not `--config=ci`) on workstations: `--config=ci` points caches at
  `/bazel-cache`, which only BuildBuddy executors mount. Run before opening a PR or cutting a
  release because Elixir unit shards (`//elixir/serviceradar_core:unit_tests`,
  `//elixir/web-ng:unit_tests_*`) only exist as Bazel targets.
- Fast local loop + Go coverage profiles: `make test-toolchains` (not a substitute for `make test`).
- Lint: `make lint`. Focused Go tests: `go test ./go/pkg/...`. SRQL tests: `cd rust/srql && cargo test`.
- **Publishing images & plugins**: images publish through `.github/workflows/publish-oci.yml` and
  first-party Wasm plugins through `.github/workflows/wasm-plugins.yml` (build locally with
  `make build_wasm_plugins`). Raw Bazel `*_push` targets only upload disposable build artifacts
  and do not constitute a release.

## Guardrails

- **Never read generated Bazel output.** No `cp` out of `bazel-out`, no `bazel info
  bazel-bin` plus a path, no `bazel cquery --output=files` followed by reading the file. The
  output tree is a cache, not an interface: it can be wiped at any time, and its path encodes
  the configuration that produced it.

  `//.bazelrc` sets `--experimental_convenience_symlinks=clean`, so there is no `bazel-out`
  symlink at the workspace root. Express the need as a target instead: a `filegroup` consumed
  as a declared input, or `write_source_files` from `aspect_bazel_lib` to copy an artifact back
  into the tree (e.g. `//config/manager_config/rust:update_embedded_instances`).

- **No shell scripts. Everything is a Bazel target.** Do not add a script under `scripts/`,
  and do not extend an existing one. Build, test, provisioning, teardown, packaging, and
  publishing belong in Bazel targets (`bazel build` / `bazel test` / `bazel run`).

  **The only permitted exception** is a hard corner case that genuinely cannot be a Bazel
  action (credential materialization that must not become an action input: registry auth,
  cosign/OpenBao signing setup, rotating SRQL fixture credentials), justified in a top comment.

  Corollaries:
  - `//rust/integration-db` replaced legacy DB reset/drop scripts; do not maintain them.
  - A test needing a file gets it as a **declared input** (`data`/`srcs`), never from a script
    writing to a runner temp dir and exporting a path.
  - Ordering between targets is the caller's sequence of `bazel` invocations, not a wrapper script.

## Registration Gates (BazelCI / no-mistakes only)

- **Adding or changing a native add-on** (`addons/<name>/` + a Go/Rust binary) must be
  registered in four places, and any change to its source, config, or `BUILD.bazel` requires
  bumping `addons/<name>/addon.yaml` `version`.
- **Adding an `elixir/serviceradar_core` test file** requires a row in
  `elixir/serviceradar_core/test/INTEGRATION_SOURCE_DISPOSITIONS.tsv` (also checked by the
  no-mistakes `test-registration` gate in `.no-mistakes.yaml`).

Both procedures and their local verification commands live in
[docs/agent-runbooks.md](../../../docs/agent-runbooks.md).
