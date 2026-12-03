# Elixir under Bazel

How the Elixir tree is built and tested by Bazel, and what you have to do to add a package,
a dependency, a test tier, or a NIF.

This document covers local mechanics only. CI wiring lives in `.github/workflows/` and the root
`buildbuddy.yaml` workflow.

## Contents

- [The short version](#the-short-version)
- [Layout](#layout)
- [Toolchain](#toolchain)
- [How a project is compiled: mix_app](#how-a-project-is-compiled-mix_app)
- [How dependencies work](#how-dependencies-work)
- [How tests work](#how-tests-work)
- [The database-backed tier](#the-database-backed-tier)
- [Native NIFs](#native-nifs)
- [Step by step: add a first-party Elixir app](#step-by-step-add-a-first-party-elixir-app)
- [Step by step: add a Hex dependency](#step-by-step-add-a-hex-dependency)
- [Step by step: add a test file](#step-by-step-add-a-test-file)
- [Step by step: add a database-backed test](#step-by-step-add-a-database-backed-test)
- [Step by step: add a Rustler NIF](#step-by-step-add-a-rustler-nif)
- [Running things locally](#running-things-locally)
- [Failure modes and what they actually mean](#failure-modes-and-what-they-actually-mean)

## The short version

Every Elixir project in this repo is compiled by **Mix**, inside a **single hermetic Bazel
action**, with **dependencies supplied by Bazel** rather than fetched by `mix deps.get`. The
rule that does this is `mix_app` (`//build:mix_app.bzl`), and it produces `ErlangAppInfo`,
which is what every downstream Bazel rule (`ex_unit_test`, another `mix_app`, `mix_release`)
consumes.

Nothing uses the host's `erl`, `elixir`, or `mix`. Nothing reaches the network during a
build. `HEX_OFFLINE=1` is set inside the action so a package that tries fails loudly instead
of succeeding on your laptop and failing on a network-isolated remote executor.

Three commands cover most work:

```sh
bazel build //elixir/...              # compile every app (integration targets are `manual`)
bazel test  //elixir/...              # run every database-free test tier
bazel build //elixir/serviceradar_core:erlang_app   # just one app
```

## Layout

| Path | Bazel targets | Notes |
| --- | --- | --- |
| `elixir/datasvc` | `erlang_app` | gRPC data service |
| `elixir/serviceradar_srql` | `erlang_app` | Wraps the `srql_nif` Rust NIF |
| `elixir/serviceradar_core` | `erlang_app`, `unit_tests`, `integration_tests_async`, `integration_tests_serial_0..serial_6`, `migrate_generation`, `migrations` | The big one; ~2700 unit + ~1570 integration tests |
| `elixir/serviceradar_agent_gateway` | `erlang_app`, `unit_tests`, `release_tar` | |
| `elixir/web-ng` | `erlang_app`, `unit_tests`, `deps_cache`, `precommit`, `release_tar` | Phoenix; see `elixir/web-ng/AGENTS.md` |
| `elixir/serviceradar_core_elx` | `erlang_app`, `unit_tests`, `release_tar` | |
| `elixir/serviceradar_recording_control` | `erlang_app`, `quality_check` | Lightweight recovery-state contract shared by Core and NVR |
| `elixir/serviceradar_recording_metadata` | `erlang_app`, `unit_tests` | Pure v1 descriptor/manifest contract shared by Core, NVR and the NVR client |
| `elixir/serviceradar_recording` | `erlang_app`, `erlang_app_prod`, `unit_tests` | Shared recording library consumed by core; see its `README.md` |
| `elixir/serviceradar_nvr` | `release_tar`, `release_test` | Standalone NVR runtime with per-replica durable storage; see its `README.md` |
| `elixir/serviceradar_nvr_client` | `erlang_app`, `release_fixture` (test-only) | Client library for NVR ingest, archive, descriptor, and playback read endpoints (used by `core-elx` and `web-ng`); see its `README.md` |
| `elixir/serviceradar_object_storage` | `erlang_app`, `unit_tests`, `quality_check`, `qualification_release` (test-only) | Rustler NIF and supervised session wrapping the pinned Longshore S3 client; opt-in transport for isolated camera archive storage. See its `README.md` |
| `elixir/palisade` | `erlang_app`, `unit_tests`, `quality_check` | Outbound URL and network address policy (SSRF defence) used by core, core-elx and web-ng; also published to Hex. See its `README.md` |
| `elixir/serviceradar_ui` | `erlang_app`, `unit_tests`, `quality_check` | Shared Phoenix design system: `sr-*` tokens, function components, SVG charts and offline map hooks. Apache-2.0. Not published to hex.pm yet (the `serviceradar_ui-v*` tag workflow is the publish path). See its `README.md` |

Vendored Hex packages that used to sit in this tree now live in
`//third_party/hex_vendored`, with the rest of the vendored code. They are still
Mix path deps and Bazel `mix_app`s; only the path changed.

| Path | Bazel targets | Notes |
| --- | --- | --- |
| `third_party/hex_vendored/connection` | `erlang_app` | Vendored `Connection`; shadows the Hex package |
| `third_party/hex_vendored/elixir_uuid` | `erlang_app` | Vendored; shadows the Hex package |
| `third_party/hex_vendored/opentelemetry_oban` | `erlang_app` | Vendored fork |
| `third_party/hex_vendored/boombox` | `erlang_app` | Patched Hex boombox (hackney source removed); single copy read by both Mix and Bazel |

Shared Starlark lives in `//build`:

| File | Purpose |
| --- | --- |
| `mix_app.bzl` | Compile a Mix project in one action. The core rule. |
| `elixir_tests.bzl` | `ex_unit_tests` macro: generate grouped ExUnit targets |
| `elixir_test_config_loader.exs` | Applies `config/config.exs` the way `mix test` does |
| `integration_shards.bzl` | Async/serial lane topology, shared with `//rust/integration-db` |
| `mix_deps.bzl`, `mix_precommit.bzl`, `mix_release.bzl` | web-ng dep cache, quality gate, release tarballs |

## Toolchain

Hermetic, pinned in `MODULE.bazel`:

```python
erlang_config_ext.internal_erlang_from_github_release(name = "otp_28_1", version = "28.1", ...)
elixir_config_ext.prebuilt_elixir_from_hex_builds(name = "elixir_1_20_5", version = "1.20.5", otp_major = "28", ...)
register_toolchains(
    "@erlang_config//otp_28_1:toolchain_major",
    "@erlang_config//otp_28_1:toolchain_major_minor",
    "@elixir_config//elixir_1_20_5:toolchain",
)
```

`toolchain_resolution_overrides` forces the hermetic Erlang toolchains, so the upstream
`rules_erlang` "external" toolchains that would use host OTP never win. **Your local
`asdf`/`brew` Erlang is irrelevant to a Bazel build**, and changing it will not change a
result.

`rules_erlang` (3.16.0) and `rules_elixir` (1.1.0) are both patched via
`single_version_override`. The patches are in `//third_party/patches/`, each with a comment
explaining what broke without it. The ones you are most likely to feel:

- `portable_tar_extract.patch` -- upstream extracts the OTP tarball with GNU `tar
  --transform`, which macOS `bsdtar` does not implement. Without it nothing under
  `//elixir/...` builds on a Mac at all.
- `ex_unit_test_workspace_layout.patch` -- upstream flattens `srcs`/`data` by stripping the
  package prefix. Several tests resolve repo-relative paths off `__DIR__`; this keeps the
  workspace layout intact inside the test sandbox.
- `compile_time_data.patch` -- lets `elixir_bytecode` declare compile-time file inputs, so a
  package doing `File.read!("README.md")` or `@external_resource` works in a sandbox.
- `erl_libs_priv_dir.patch` -- `erl_libs_contents` accepted a tree artifact for `ebin` but
  not for `priv`. A rule that compiles a whole package in one action cannot enumerate `priv`
  in advance, so `mix_app` could not ship `priv` at all without this.

Bumping either ruleset means re-checking every patch applies.

## How a project is compiled: mix_app

`elixir_app` (upstream) invokes `elixirc` directly from the execroot. That is fine for a plain
library and wrong for a Mix project, because Mix guarantees things `elixirc` does not:

- the working directory is the package root, so compile-time `File.read!` and
  `@external_resource` resolve;
- `mix.exs` runs, so `elixirc_paths`, `:compilers` and per-package compiler options take
  effect;
- `Mix.Project` is available. Ash calls it at compile time and dies with
  `GenServer.call(Mix.ProjectStack, ...)` without it.

So `mix_app` runs `mix compile --no-deps-check` inside one action:

1. Sources are copied into a sandbox invocation directory **under their own package path**,
   mirroring the workspace layout. This is what makes
   `Path.expand("../../../../../addons/x/config.schema.json", __DIR__)` resolve the same way
   it does under plain `mix`.
2. Bazel-built deps are staged into an `ERL_LIBS` tree and symlinked into
   `_build/$MIX_ENV/lib`, which satisfies `--no-deps-check` with no network.
3. `HOME` is set inside the sandbox, so `~/.mix` and `~/.hex` writes stay hermetic.
4. `extra_config` lines are appended to the **sandbox copy** of `config/config.exs`.
5. Rust NIFs listed in `native_libs` are staged into `priv/native/<crate>.so`.
6. Output is the compiled `ebin` plus `priv`, exposed as `ErlangAppInfo`.

### Attributes worth knowing

| Attribute | When you need it |
| --- | --- |
| `app_name` | Always. Must match the OTP application name, not the Bazel target name. |
| `srcs` | Always, normally `[":srcs"]`. Add external labels for files read at **compile time**. |
| `deps` | Always. `@hexpm//:<app>` for Hex, `//elixir/x:erlang_app` for first-party, plus `@rules_elixir//elixir`. |
| `mix_env` | `"test"` when `mix.exs` has `elixirc_paths(:test) => ["lib", "test/support"]` and the ExUnit targets need those support modules. Default `"prod"`. |
| `extra_config` | Build-system concerns that must not leak into checked-in config. Currently only Rustler `skip_compilation?: true`. |
| `native_libs` | `{"//path/to:nif_target": "crate_name"}`. See [Native NIFs](#native-nifs). |
| `hdrs` | Public `.hrl` headers, so a dependent's `-include_lib` resolves. |
| `warnings_as_errors` | `True` on every first-party target, so a warning in that package fails its compile. Leave it off for Hex and vendored packages: Mix scopes the flag to the project being compiled, and their warnings are not ours to fix. |

## How dependencies work

There is no `mix deps.get` anywhere in the Bazel graph. Every Hex package is a **Bazel
repository**, and you depend on it through the `@hexpm` hub:

```python
deps = ["@hexpm//:jason"]
```

`@hexpm` is a repository of aliases, one per package, generated by a single module
extension. The whole Hex section of `MODULE.bazel` is two lines:

```python
hex_ext = use_extension("//third_party/hex:extensions.bzl", "hex")
use_repo(hex_ext, "hexpm")
```

Behind each alias is a `hex_archive` repository named `@hex_<app>`, overlaid with a
generated `BUILD` stub in `//third_party/hex` that runs the package through `mix_app` like
any other project. You should not need to name `@hex_<app>` directly — the generated stubs
refer to each other that way, but first-party code goes through the hub.

Both halves — the stubs and the package list the extension reads — come out of one target:

```sh
bazel run //third_party/hex:gen        # regenerate from the mix.lock files
bazel test //third_party/hex:gen_test  # fails when the checked-in tree is stale
```

`gen_test` runs in CI. That is what stops a `mix.lock` bump from leaving Bazel building an
older closure than Mix resolves.

Three consequences that bite:

- **Bazel repositories are global.** `@hexpm//:ecto` can only be one version. When the
  projects' locks disagree the generator consolidates onto the **highest** version and warns,
  naming every lock and version involved. The warning is not cosmetic: the project on the
  losing side compiles against one version under Mix and another under Bazel, so reconcile
  the locks. If a closure ever genuinely needs two versions side by side, the convention is a
  version-suffixed pair (`@hexpm//:plug_crypto_2_1`, `@hexpm//:plug_crypto_2_2`) with each
  target choosing — not two unnamed repositories.
- **First-party path overrides are invisible to `mix.lock`.** `connection`, `elixir_uuid`,
  `opentelemetry_oban` and `serviceradar_srql` are `path:` deps, so they never appear as lock
  entries, but Hex packages still declare edges to them (`gnat -> connection`). The
  `@path_deps` map at the top of `third_party/hex/gen_hex_bazel.exs` redirects those edges.
  Miss one and the dependent fails with `module Connection is not loaded and could not be
  found`, which reads like a missing dependency rather than a shadowed one.
- **A package that leaves every lock is pruned.** `gen` deletes generated stubs that no
  longer resolve, and `gen_test` fails if one is still checked in. Hand-written stubs are
  recognised by the absence of the generated marker and left alone.

`bundlex` and `ex_turn` are pinned from git rather than Hex. Each is a `git_pkg` in
`//third_party/hex:extensions.bzl`, in the same extension as the fetched packages, so sibling
stubs can name `@hex_bundlex` and `@hex_ex_turn`. Each has a hand-written stub listed in
`HAND_WRITTEN` in `third_party/hex/BUILD.bazel`, and an entry in that file's `path_deps`
map so edges to it are not dropped. Why `ex_turn` is pinned is next to its `git_pkg`.

### Compile-time config a dependency reads

`Application.compile_env/3` bakes a value into a module attribute at compile time and records
what it saw. At boot, `Config.Provider` compares every recorded value against the release's
`sys.config` and refuses to start if they disagree:

```text
ERROR! the application :ash has a different value set for key
:include_embedded_source_by_default? during runtime compared to compile time.
  * Compile time value was not set
  * Runtime value was set to: false
Runtime terminating during boot
```

Mix satisfies that invariant for free: one `mix compile` evaluates the root config once, and
every dependency is compiled under it. Here each Hex package is its own `mix_app` target in
its own sandbox, so a dependency reading a key with `compile_env` sees **only its own
default** -- while the assembled release still applies our `config/config.exs` at runtime.

`//build:hex_compile_env.bzl` exists for exactly this. Its `HEX_COMPILE_ENV_CONFIG` list is
emitted by `gen_hex_bazel.exs` into every Mix-built package's `extra_config`, so dependencies
record the same value the release will supply. Add a key there when both are true:

- our `config/config.exs` sets it, and
- a Hex dependency reads it through `Application.compile_env/2,3`

**Do not "fix" this with `validate_compile_env: false`.** The release would boot while the
dependency keeps its own compiled-in default -- for the current entry, `ash` would behave as
`true` when we mean `false`. That turns a loud boot failure into a silent behavioural change.

Keep the list short: every entry invalidates the cached build of all ~249 Mix-built packages.

Two things `extra_config` has to tolerate, both real:

- a package whose `config/config.exs` exists but is empty (`yaml_elixir`'s is a single
  newline), so nothing imports `Config` and the appended lines fail with
  `undefined function config/2`
- a package still using the deprecated `use Mix.Config` (`stream_split`), where an
  unconditional `import Config` fails the other way with
  `function config/2 imported from both Config and Mix.Config, call is ambiguous`

`mix_app` therefore imports `Config` only when the file provides neither form.

### Inspecting build outputs locally

`--config=ci` sets `--remote_download_minimal`, so **build outputs are not downloaded**.
An `oci_image` layout will appear to contain only `blobs/` with no `index.json`, a `.digest`
file will be empty, and a release tarball simply will not be there. None of that means the
build failed -- the artifacts are on the remote.

To inspect anything locally, ask for it:

```sh
bazel build -c opt --config=ci --remote_download_outputs=all //some:target
```

`bazel run` materializes the runfiles its executable needs. Workflows that inspect generated
files directly must request `--remote_download_outputs=all` or the narrower `toplevel` mode
explicitly; there is no separate `remote_push` profile.

## How tests work

### The `ex_unit_tests` macro

`//build:elixir_tests.bzl` generates one `ex_unit_test` per **top-level test directory**, plus
a `test_suite` over them.

Not one target per file, deliberately. Each target starts its own BEAM. At one target
per file that is hundreds of VM startups before a single assertion, which never finished
on a developer machine.

Grouping by directory keeps what mattered: a group whose files did not change is a cache hit;
`--test_output=errors` prints only the failing group and ExUnit names the file and line inside
it; and groups run in parallel. A group over `max_group_size` (default 100) is split one level
deeper, with children under `min_subgroup_size` (default 20) pooled into `<parent>_other` so
each does not pay its own BEAM startup.

A dependency whose `ebin` is already a directory is named on `ERL_LIBS` in place. Copying
that closure into a private `<target>_deps` tree made every test shard a unique ~17k-file
input, and a cache miss spent the unit-suite critical path uploading it. Dependencies that
are still individual `.beam` files, or that need `include/` beside `ebin`, are staged.

Group names come from the directory layout, so **a new test file needs no generator run and
nothing kept in sync**.

Which tests actually run is decided at runtime by the project's `test_helper.exs`, not by
Bazel. `serviceradar_core`'s excludes `[:integration, :external, :cluster, :large_ingestion,
:benchmark]` unless a database URL is in the environment. That keeps the "what needs a
database" decision where it already lived.

### Config loading

`elixir -r` does not evaluate `config/config.exs` the way `mix test` does, so
`//build:elixir_test_config_loader.exs` runs first (`load_config = True`, the default). It:

1. `Application.load/1`s every app on the code path, so each one's `env` from its `.app` file
   lands in the application environment;
2. reads `config/config.exs` with `Config.Reader` (which honours `import_config/1`, so the
   env-specific file comes along) and applies it with `persistent: true`.

`persistent: true` matters: without it, a later `Application.load/1` -- for instance when a
suite boots the app via `ensure_all_started/1` -- resets that app's environment from its
`.app` file and discards the config.

The macro stages `native.glob(["config/**"])` automatically when `load_config = True`. It has
to: the loader treats a missing `config/config.exs` as "this project has no config", which is
legitimate, and that guard turns a staging mistake into silence. It cost a full debugging
cycle once -- with `config/` unstaged, `config :swoosh, :api_client, false` never landed,
Swoosh fell back to `Swoosh.ApiClient.Hackney`, and the VM died with "Could not find hackney
dependency", a dependency the project does not have and whose absence is correct.

### Staging rules (the thing that actually goes wrong)

`ex_unit_test` stages **only `srcs` and `data`**. Anything a test opens from disk has to be
declared, and *where* it must be declared depends on *when* it is read:

| Read at | Declare on | Why |
| --- | --- | --- |
| Runtime, inside a test | `data` on the test target | It has to be in the test's runfiles |
| Module level / compile time, in a **test** file | `data` on the test target | Still the test's runfiles; no tag can skip it |
| Compile time, in a **lib** file | `srcs` on `mix_app` | It has to be an input to the compile action, in the `mix_app` build tree |

The third row is the subtle one. `ServiceRadar.Plugins.AddonConfigContractFixtures` pins
`@repo_root Path.expand("../../../../..", __DIR__)` at compile time, which under `mix_app`
resolves inside the build tree. Declaring those fixtures on the test target instead puts them
in the test's runfiles -- a different directory, and not the one the baked-in path points at.
The failure reads `could not read file .../erlang_app_mix/go/...`.

A file read at compile time *and* at runtime has to be declared in **both** places -- the two
are different directories, so satisfying one does not satisfy the other. `serviceradar_core`
does exactly that for the addon manifests: `//addons/bumblebee-scan:bumblebee_scan_manifest`
and friends appear in `mix_app`'s `srcs` *and* in the integration targets' `data`.

## The database-backed tier

Only `serviceradar_core` has one. It is separate from `unit_tests` because it needs a
PostgreSQL fixture (CNPG with TimescaleDB and Apache AGE).

### Shape

- **8 lanes**: `integration_tests_async` plus `integration_tests_serial_0` through
  `integration_tests_serial_6`. Each has its own database; CI clones all eight in one
  `//rust/integration-db:provision_generation` invocation. For one lane,
  `//rust/integration-db:provision_generation_<lane>` clones only that lane's database; see
  [the SRQL fixture runbook](../docs/agent-runbooks.md#srql-fixture-integration-tests).
- Lane names and the audited source partition live in `//build:integration_shards.bzl`, which
  both the Elixir targets and Rust provisioner read. The async lane runs `max_cases=8`; every
  serial lane runs `max_cases=1`.
- Every ordinary lane uses `pool_size=12`. The async BEAM's eight test cases leave four checkout
  slots as BEAM-internal headroom for test-supervised child processes; they are not capacity for
  more BEAMs or for deployed services.
- A database per lane is mandatory. Ecto's SQL sandbox isolates concurrent tests inside one BEAM
  VM and does nothing across OS processes. The only allowed target databases are disposable
  `sr_core_test_<run-id>_<lane>` clones on `srql-fixtures`; never point this topology at demo,
  production, or another non-disposable database.

### Schema generations

Migrations run **once per schema digest** into an immutable generation database. Each run then
takes a `CREATE DATABASE ... TEMPLATE` physical file copy per lane instead of replaying every
migration.

A physical copy is faithful where a schema dump is not: Timescale hypertables, continuous
aggregates and AGE graphs survive it but do not survive `pg_dump --schema-only`.

`//build/schema_template:manifest` hashes every input that decides the schema -- migration
bytes, the baseline pair, helpers, construction code and configuration, dependency locks and
`build/schema_template/policy.json` -- into a SHA-256 digest. The generation is named
`sr_tpl_` plus the first 48 hex characters of that digest; the registry compares the full
identity, so a truncated-name collision cannot authorize reuse. Construction is a full replay of
every migration, and a published generation is never written again. A branch that adds a
migration therefore gets a new digest and its own generation: one branch's unmerged migrations
can never become the schema another branch clones. The full contract, JSON formats and failure
recovery are in [docs/docs/ci-schema-templates.md](../docs/docs/ci-schema-templates.md).

### Lifecycle targets

Bazel deliberately does not order tests, so sequencing is the caller's job. Every active
workflow (`BazelCI Core Integration`, `BazelCI Web-NG DB`, `LargeIngestionGate`, `WorldWorkerScale`,
`IntegrationBenchmark*` in `//buildbuddy.yaml`) runs:

```
//rust/integration-db:sweep_stale_dbs          drop leaked run databases (never sr_tpl_*)
//rust/integration-db:cleanup_generations      reclaim expired, unleased, unconnected generations
//rust/integration-db:prepare_generation       reuse the digest's generation, or start building it
//elixir/serviceradar_core:migrate_generation  only on needs_migration; the only step on the BEAM
//rust/integration-db:prepare_generation       again; must report ready with the same digest
//rust/integration-db:provision_generation     clone every lane's database from that generation
<integration lanes, selected by tag>
//rust/integration-db:teardown_db              drop the per-run databases
//rust/integration-db:release_generation       release this run's lease
```

`LargeIngestionGate` clones its dedicated database with
`//rust/integration-db:provision_generation_large_ingestion` instead. These targets are for
disposable `srql-fixtures` clones only; never substitute demo or production.

The migrator is the only piece that must run on the BEAM, because the migrations are
`use Ecto.Migration` modules and only `Ecto.Migrator` can apply them. Everything else --
creating databases, extensions, AGE graphs, the registry, sweeping, cloning, teardown -- is
Rust, which starts in 0.1s where the BEAM target costs 30-45s before it does anything.

Capacity and lifetime come from `build/schema_template/policy.json`, not from the caller:
`max_generations`, `max_concurrent_builders` and `max_total_bytes` bound allocation, and
preparation fails at capacity rather than evicting anything. Each prepare or clone renews the
run's lease for `lease_seconds`. `cleanup_generations` drops a generation only when it has been
idle past `retention_seconds` with no live lease, no builder lock and no connections, and never
forces a drop. Changing the policy changes the digest.

#### `sr_core_template` is retired

The legacy singleton's targets and authority setting are deleted, and the test database guard
rejects the name. The frozen database was dropped from the fixture on 2026-10-04. The
retirement and rollback prerequisites are owned by
[the SRQL fixture runbook](../docs/agent-runbooks.md#srql-fixture-integration-tests).

### Tags

| Tag | Meaning here |
| --- | --- |
| `manual` | Keeps the target out of `//...`, so an ordinary `bazel test` never points DDL at the shared fixture, and never reports a vacuous pass when the fixture URL is absent. Every database target has it. |
| `external` | Disables Bazel's **test caching**. Load-bearing on the lifecycle targets: a cached "pass" would mean a rerun provisioned nothing and dropped nothing. Supported lane invocations pass `--nocache_test_results` because lane outcomes depend on mutable fixture state. CI additionally disables uploading local test results; a workstation does not, so locally compiled cache misses can still populate the shared cache. |

## Native NIFs

A Rustler NIF is built by Bazel as a `rust_shared_library` and handed to `mix_app` through
`native_libs`. Mix must not shell out to `cargo`.

Three details, all of which produce confusing failures if missed:

1. **`skip_compilation?: true` via `extra_config`.** `use Rustler` reads
   `Application.compile_env(otp_app, __MODULE__)` and merges it *over* its own options, so
   setting this in `extra_config` keeps cargo out of the Bazel action without touching `lib/`,
   the checked-in config, or what `mix release` does.
2. **`RUSTLER_PRIMARY_NIF_INIT=1` in `rustc_env`.** Rustler always emits
   `<crate>_nif_init`, but emits the plain `nif_init` that `:erlang.load_nif` looks for only
   when `RUSTLER_PRIMARY_NIF_INIT` or `CARGO_PRIMARY_PACKAGE` is set. Cargo sets the latter;
   Bazel does not. Without it the library loads and then fails with
   `{:bad_lib, "Failed to find library init function: dlsym(..., _nif_init)"}`.
3. **macOS needs `-Wl,-undefined,dynamic_lookup`.** The BEAM supplies the `enif_*` symbols at
   load time, so the shared object links with them undefined. That is the ELF default; Mach-O
   has to be told.

The extension is `.so` on macOS too, not `.dylib` -- `rustler` resolves the NIF as
`Application.app_dir(otp_app, "priv/native/<crate>")` and `:erlang.load_nif` appends `.so`.
`mix_app` handles this, dropping cargo's `lib` prefix.

## Step by step: add a first-party Elixir app

Say you are adding `elixir/serviceradar_widget`, OTP app name `serviceradar_widget`.

**1. Create the Mix project as usual.** `mix.exs`, `lib/`, `config/`, `test/`. Nothing
Bazel-specific goes in the project itself.

**2. Write `elixir/serviceradar_widget/BUILD.bazel`:**

```python
load("@serviceradar//build:elixir_tests.bzl", "ex_unit_tests")
load("@serviceradar//build:mix_app.bzl", "mix_app")

package(default_visibility = ["//visibility:public"])

filegroup(
    name = "srcs",
    srcs = glob(
        ["**"],
        exclude = [
            "bazel-*",
            "_build/**",
            "deps/**",
            "tmp/**",
        ],
    ),
)

# Bootstrap files only -- what `mix deps.get` needs to resolve this project as a path
# dependency, with none of its lib/ sources. Keeping this separate from :srcs is what lets
# //elixir/web-ng:deps_cache stay keyed on lockfiles.
filegroup(
    name = "deps_srcs",
    srcs = ["mix.exs"] + glob(
        [
            "mix.lock",
            "config/**",
        ],
        allow_empty = True,
    ),
)

mix_app(
    name = "erlang_app",
    srcs = [":srcs"],
    app_name = "serviceradar_widget",
    deps = [
        "@hexpm//:jason",
        "@rules_elixir//elixir",
    ],
)

ex_unit_tests(
    name = "unit_tests",
    srcs = glob(["test/**/*_test.exs"]),
    data = glob(
        [
            "lib/**",
            "priv/**",
            "test/**",
        ],
        allow_empty = True,
        exclude = ["test/**/*_test.exs"],
    ),
    test_helper = "test/test_helper.exs",
    deps = [":erlang_app"],
)
```

**3. Set `mix_env = "test"` if you have `test/support`.** Check `mix.exs`:

```elixir
defp elixirc_paths(:test), do: ["lib", "test/support"]
```

If that line exists and your tests use those modules, add `mix_env = "test"` to `mix_app`.
Compiling under `:prod` silently omits them and the tests fail with `module ... is not
available`.

**4. Regenerate the Hex stubs** so every dependency in your new `mix.lock` exists as a Bazel
repository, and add your lock to `MIX_LOCKS` in `//third_party/hex/BUILD.bazel`:

```sh
bazel run //third_party/hex:gen
```

Nothing to paste anywhere. If the generator warns about a version conflict, reconcile the
locks -- it will build, but Mix and Bazel are then compiling different versions.

**5. If another first-party app will depend on yours**, add it to `@path_deps` in
`third_party/hex/gen_hex_bazel.exs` *and* to that app's `mix_app` `deps` as
`//elixir/serviceradar_widget:erlang_app`.

**6. Build and test:**

```sh
bazel build //elixir/serviceradar_widget:erlang_app
bazel test  //elixir/serviceradar_widget:unit_tests
```

**7. Run buildifier:**

```sh
buildifier elixir/serviceradar_widget/BUILD.bazel
```

**8. If the app ships as a container or release**, wire `mix_release` (see
`elixir/serviceradar_agent_gateway/BUILD.bazel` for a worked example: `extra_dir_srcs` and
`extra_dirs` must list every path dependency, because `mix release` resolves them from the
source tree).

## Step by step: add a Hex dependency

**1. Add it to the project's `mix.exs` and run `mix deps.get`** so `mix.lock` gets a real
entry with a real checksum. Do this in the project directory as normal.

**2. Regenerate:**

```sh
bazel run //third_party/hex:gen
```

The target already passes **every** project's lock, not just the one you changed: Bazel
repositories are global, so the closure has to be resolved across the whole workspace at
once.

**3. Nothing to paste.** `gen` writes both the stubs and `third_party/hex/hex_packages.bzl`,
which is the list the module extension reads. Review the diff as you would any generated
file.

**4. Add the dep to your `mix_app`'s `deps`:**

```python
deps = [
    "@hexpm//:new_package",
    ...
]
```

This is not inferred. The generated stub wires the *package's own* transitive deps; your
project's edge to it is yours to declare.

**5. Build.** A missing transitive edge shows up as `module X is not loaded and could not be
found` at compile time, not as a Bazel error.

### If the package is not on Hex

Add a `git_pkg(...)` to `//third_party/hex:extensions.bzl` with a `build_file` pointing at a
stub you write in `//third_party/hex`, add the stub name to `HAND_WRITTEN` in
`third_party/hex/BUILD.bazel`, and add the package to the `path_deps` map on
`//third_party/hex:stubs` so edges to it resolve. Keep the stub free of the
`do not edit by hand` marker, or `gen` will prune it as a package that left the closure.
`bundlex` and `ex_turn` are the worked examples.

### If the package will not build

Add it to the `@skip` map in `third_party/hex/gen_hex_bazel.exs` **with a reason**. The map
is currently empty, which is the point -- it is a record of what Bazel cannot build, not a
convenience.

## Step by step: add a test file

For a database-free test, there is nothing to do. Drop `test/foo/bar_test.exs` in place and
`ex_unit_tests` picks it up on the next `bazel test` -- group names come from the directory
layout, so no generator runs and no list is kept in sync.

Two cases need a BUILD change:

**The test reads a file.** Add it to `data` on the test target. If the file lives outside the
package, use a label (`"//helm/serviceradar:values"`), and make sure that package exports it
as a `filegroup`.

**The test reads a file at module level.** Same thing -- `data` -- but note that no ExUnit tag
can skip a module-level read, so the file is required even for a run that would exclude every
test in the module.

**The test needs the application running.** Tag it `@moduletag :requires_app` (or `use
ServiceRadar.DataCase`, which does it for you). It will then be excluded from the
database-free tier and included in the integration tier.

## Step by step: add a database-backed test

**1. Write the test** in `elixir/serviceradar_core/test/...`, tagged `@moduletag :integration`.
`use ServiceRadar.DataCase` gives you the Ecto sandbox; use plain `ExUnit.Case, async: false`
if the test drives its own connections, so it does not hold a sandbox connection idle.

**2. Classify the source for lane selection.** `ALL_TEST_SRCS` globs `test/**/*_test.exs`, and
the checked-in disposition inventory places every selected source in `partition_by_lane` as async
or serial. Do not assign a file based on a one-off duration measurement.

The normal exception is `test/db/**`, which the glob excludes. Those files are the database
lifecycle targets (`migrate_generation_test.exs` and its helpers), declared individually rather than
partitioned -- they are not suite tests. Do not put an ordinary test there. A deliberately heavy
test may also be explicitly source-separated when its complete production-path coverage cannot
fit the PR lifecycle budget; cold database bootstrap is the current example and runs intact in
`//elixir/serviceradar_core:large_ingestion_release_gate`. Any new exception requires a checked-in
source-membership contract and release-qualification coverage.

**3. If the test is slow**, profile it as a lane step of the
[canonical fixture lifecycle](../.agents/skills/srql-fixtures-db-tests/SKILL.md), after
`//rust/integration-db:provision_generation` (or `provision_generation_<lane>` for that lane
alone) has cloned that lane's database; see
[the SRQL fixture runbook](../docs/agent-runbooks.md#srql-fixture-integration-tests).
Built-in slowest reporting enables trace, forces serial execution,
and disables test timeouts, so explicitly set the profiling cap to one and never use this command
as latency or concurrency evidence:

```sh
bazel test "${TEST_FLAGS[@]}" --test_env=SERVICERADAR_INTEGRATION_MAX_CASES=1 \
  --test_env=SERVICERADAR_TEST_SLOWEST=15 \
  --test_output=all //elixir/serviceradar_core:integration_tests_serial_6
```

Profiling does not change lane membership. Update an audited disposition only when the source's
isolation semantics change; controlled BuildBuddy cohorts remain acceptance evidence.

**4. If you added a migration**, nothing special: the migration's bytes are part of the
schema digest, so `prepare_generation` finds no generation for your checkout, reports
`needs_migration`, and `migrate_generation` builds a new one by replaying every migration. The
generations other branches clone are untouched; the first run on a new digest pays the full
replay, and later runs with the same digest reuse it.

Two rules for migrations that this tier enforces the hard way:

- `CREATE INDEX CONCURRENTLY`, and any other `CONCURRENTLY` index statement such as
  `REINDEX INDEX CONCURRENTLY`, needs **both** `@disable_ddl_transaction true` **and**
  `@disable_migration_lock true`. Without the second it deadlocks deterministically against
  Ecto's own migration lock -- and it will hang `mix ash.migrate` on a fresh database too.
- Everything goes in the `platform` schema (`prefix: "platform"`). Never `public`.

**5. Run it.** See below.

## Step by step: add a Rustler NIF

**1. Create the crate** at `elixir/<project>/native/<crate>/` with a `BUILD.bazel`:

```python
load("@rules_rust//rust:defs.bzl", "rust_shared_library")
load("@crates//:defs.bzl", "all_crate_deps")

package(default_visibility = ["//visibility:public"])

filegroup(
    name = "srcs",
    srcs = glob(["**"], exclude = ["bazel-*", "target/**"]),
)

rust_shared_library(
    name = "widget_nif",
    srcs = glob(["src/**/*.rs"]),
    crate_name = "widget_nif",
    edition = "2021",
    rustc_env = {"RUSTLER_PRIMARY_NIF_INIT": "1"},
    rustc_flags = select({
        "@platforms//os:macos": ["-Clink-arg=-Wl,-undefined,dynamic_lookup"],
        "//conditions:default": [],
    }),
    deps = all_crate_deps(normal = True),
)
```

**2. Wire it into `mix_app`:**

```python
mix_app(
    name = "erlang_app",
    extra_config = [
        "config :serviceradar_widget, ServiceRadarWidget.Native, skip_compilation?: true",
    ],
    native_libs = {
        "//elixir/serviceradar_widget/native/widget_nif:widget_nif": "widget_nif",
    },
    deps = ["@hexpm//:rustler", ...],
)
```

The `native_libs` value is the **crate name**, which is what the file is installed as
(`priv/native/<crate>.so`) and what `rustler` looks for.

**3. Dependency rules apply** -- versions live in `[workspace.dependencies]` in the root
`Cargo.toml`, and a green `cargo check` does not prove the Bazel build. See
`rust/README_RUST.md`.

**4. Verify the NIF actually loads**, not just that it links:

```sh
bazel test //elixir/serviceradar_widget:unit_tests
```

A `{:bad_lib, ...}` at test time means step 2 of [Native NIFs](#native-nifs) is missing.

## Running things locally

### Unit tier

```sh
bazel test //elixir/...                                  # everything database-free
bazel test //elixir/serviceradar_core:unit_tests         # one project's suite
bazel test //elixir/serviceradar_core:unit_tests --test_output=errors
```

Integration targets are `manual`, so they do not run here.

### Integration tier

Guarded Bazel integration lanes run only in the in-cluster BuildBuddy workflow; use
[the SRQL fixture runbook](../docs/agent-runbooks.md#srql-fixture-integration-tests)
for their lifecycle and cleanup contract. These targets resolve the typed CI endpoint
and ignore `SRQL_TEST_*` endpoint coordinates; a local Docker fixture cannot substitute
for it.

For focused workstation tests, use
[the fixture skill's scratch-database recipe](../.agents/skills/srql-fixtures-db-tests/SKILL.md)
on the shared CNPG fixture. It owns endpoint discovery, verified TLS, scratch-database
creation, schema migration, focused Mix execution and cleanup. Database-backed tests
must use that fixture rather than a local PostgreSQL instance.

The admin DSN must include a non-empty password. `StartupMigrations` discards admin
credentials with an empty password and falls back to the application role, which can
fail ownership repair with `42501 must be owner of schema platform`.

### Compiling only

```sh
bazel build //elixir/serviceradar_core:erlang_app
bazel build //elixir/...
```

### Quality gates

Formatting, Credo and Dialyzer run through Mix; web-ng also wraps its fast lint
tasks in the Bazel target described below.

Pull requests gate `mix format --check-formatted` and `mix credo --strict` via
`.github/workflows/elixir-quality.yml` (`--lint-only`). Compile warnings in first-party
code of every Bazel-built app fail the Bazel build itself (`warnings_as_errors` on
`mix_app`), and `//elixir/web-ng:unit_tests` fails when the committed OpenAPI dump is
stale. Dependency audits and Sobelow run daily from `//buildbuddy.yaml` (`Elixir Quality
(daily)`), which also runs format and Credo for the projects outside the pull-request lint
matrix.

```sh
./scripts/elixir_quality.sh --project elixir/serviceradar_core --lint-only
./scripts/elixir_quality.sh --project elixir/web-ng --lint-only
./scripts/elixir_quality.sh --all --skip-dialyzer --skip-nif
```

For web-ng Dialyzer, run `mix dialyzer` from `elixir/web-ng`.
[`web-ng/mix.exs`](web-ng/mix.exs) owns PLT locations and unused-filter checking;
[the ignore list](web-ng/.dialyzer_ignore.exs) owns suppression maintenance guidance.

web-ng additionally has `//elixir/web-ng:precommit`, which runs `mix precommit_fast` (three
source-level lint tasks) as a **cacheable build action** rather than a test: `precommit_check`
does the work and `precommit` is a `build_test` over it, so an unchanged tree is a remote
cache hit. It takes OTP/Elixir from `@rules_elixir` like everything else, and sets
`SERVICERADAR_SKIP_NIF_COMPILATION` so Rustler skips all four crates -- nothing in that action
reads Rust sources.

## Failure modes and what they actually mean

| Symptom | Cause |
| --- | --- |
| `tar: Option --transform is not supported` | `portable_tar_extract.patch` not applied. macOS only. |
| `GenServer.call(Mix.ProjectStack, ...) no process` | Something compiled outside a Mix project. Use `mix_app`, not `elixir_app`. |
| `could not read file ".../erlang_app_mix/go/..."` | A compile-time read declared on the test target instead of `mix_app`'s `srcs`. |
| `could not read file ".../config/config.exs"` | `config/**` not staged. `load_config = True` handles it; a hand-written `ex_unit_test` must list it. |
| `could not fetch application environment ... because the application was not loaded` | Config loader did not run. Check `elixir_opts` ordering. |
| `Could not find hackney dependency` | Same root cause: `config/` unstaged, so `config :swoosh, :api_client, false` never landed. |
| `module ServiceRadar.TestSupport is not available` | `mix_env` is `"prod"` but `test/support` is needed. Set `mix_env = "test"`. |
| `module Connection is not loaded and could not be found` | A `path:` dep edge dropped. Add it to `@path_deps` in `third_party/hex/gen_hex_bazel.exs`. |
| `{:bad_lib, "Failed to find library init function"}` | `RUSTLER_PRIMARY_NIF_INIT=1` missing from the NIF's `rustc_env`. |
| Cargo runs during a Bazel build | `skip_compilation?: true` missing from `extra_config`. |
| `40P01 deadlock_detected` across integration groups | Two lanes sharing a database. Check `//rust/integration-db:provision_generation` cloned every lane's database first. |
| Integration suite green having run zero tests | Fixture URL absent, so `test_helper` took the no-database branch. The `manual` tag exists to prevent this. |
| `42501 must be owner of schema platform` | Admin DSN has no password; see [Running things locally](#running-things-locally). |
| `no such target '//rust/integration-db:provision_base'` (or `provision_db`, `prepare_template`) | The branch's `buildbuddy.yaml` predates the generation cutover and still runs the retired legacy steps. Rebase onto `staging`; see [`sr_core_template` is retired](#sr_core_template-is-retired). |
| `the application :X has a different value set for key :Y during runtime compared to compile time` | A Hex dependency read `Y` with `compile_env` and was compiled without it. Add it to `HEX_COMPILE_ENV_CONFIG` in `//build:hex_compile_env.bzl`. Never `validate_compile_env: false` -- see [Compile-time config a dependency reads](#compile-time-config-a-dependency-reads). |
| `undefined function config/2` while compiling a Hex package | That package's `config/config.exs` exists but is empty, so nothing imported `Config`. `mix_app` handles this; if you see it, the guard regressed. |
| `function config/2 imported from both Config and Mix.Config` | That package uses the deprecated `use Mix.Config`. Same guard, other direction. |
| An `oci_image` layout has only `blobs/`, a `.digest` is empty, a release tar is missing | Nothing failed. `--config=ci` implies `--remote_download_minimal`. Rebuild with `--remote_download_outputs=all` to inspect locally. |

## See also

- `//build:mix_app.bzl` -- the compile rule, with rationale
- `//build:elixir_tests.bzl` -- test grouping, with the arithmetic
- `//build:integration_shards.bzl` -- async/serial lane topology and capacity
- `//rust/integration-db` -- database lifecycle
- `elixir/web-ng/AGENTS.md` -- Phoenix/LiveView/Ash rules for web-ng
- `rust/README_RUST.md` -- Rust dependency rules, which NIFs are subject to
- `AGENTS.md` -- repo-wide hard rules
