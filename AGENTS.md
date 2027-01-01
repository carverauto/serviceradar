<!-- OPENSPEC:START -->
# OpenSpec Instructions

These instructions are for AI assistants working in this project.

Always open `@/openspec/AGENTS.md` when the request:
- Mentions planning or proposals (words like proposal, spec, change, plan)
- Introduces new capabilities, breaking changes, architecture shifts, or big performance/security work
- Sounds ambiguous and you need the authoritative spec before coding

Use `@/openspec/AGENTS.md` to learn:
- How to create and apply change proposals
- Spec format and conventions
- Project structure and guidelines

Keep this managed block so 'openspec update' can refresh the instructions.

<!-- OPENSPEC:END -->

# Hard Rules (never violate)

- **Never commit data captured from a live system, and never let a real value
  become a fixture.** Every test fixture, example, doc snippet, README sample,
  seed CSV, decoder unit test and debugging artifact MUST be synthetic —
  invented from nothing, not exported from a running deployment and edited. This
  applies to production, staging, lab, demo and any customer or partner
  environment, and it applies to a value you pasted "just to reproduce a bug".

  Forbidden when real; use the reserved alternative:

  | Class | Use instead |
  | --- | --- |
  | Hostnames, FQDNs, device/site/closet naming schemes | `host01.example.com`, `SITE01-...` |
  | Site, region, facility or datacenter codes | invented codes |
  | IPs and CIDRs, including someone else's RFC1918 plan | `192.0.2.0/24`, `198.51.100.0/24` |
  | MAC addresses observed on a live system | invented (a real vendor OUI is fine) |
  | Serial numbers, asset tags, chassis IDs | invented |
  | Exact firmware/build numbers tied to a deployment | generic version |
  | GPS coordinates taken from a customer's site records | public coordinates or invented |
  | Phone numbers, including NOC lines | `555-0100`–`555-0199` |
  | Person names, emails, usernames, employee IDs | invented |
  | Namespaces, cluster/tenant/workspace/account names | invented |
  | Policy, AAA/802.1X, RADIUS, VLAN, SSID names | invented |
  | Session IDs, syslog/packet captures, trace IDs | hand-constructed |
  | Fleet scale figures describing a real estate | rounded, invented |

  Public reference data (airport coordinates/codes, vendor product names and
  OUIs, public place names) is fine in fixtures and demos.

  **Removing the organization's name is not sufficient, and treating it as
  sufficient is the specific failure this rule exists to prevent.** A naming
  convention, a coordinate pair, a build number, a serial or a distinctive fleet
  shape identifies an organization on its own. When data turns out to be real,
  **regenerate the fixture from scratch** — do not search-and-replace it.
  Replacement preserves the shape, and the shape is the tell.

  Corollaries, each earned:
  - **A real value spreads.** One captured MAC became the canonical
    MAC-normalization fixture in three encodings across an unrelated test file.
    Fix the value at its source before it is copied.
  - **Non-test source counts.** Decoder unit tests, `README.md` examples and
    docs-site pages ship. A capture pasted into a decoder test is shipped
    product source, not a test artifact.
  - **Comments count.** Do not narrate a customer's outage, environment name, or
    ticket in a code comment. Describe the failure mode, not the site.
  - **A deleted branch does not unpublish a commit, and merging the scrubbed
    rewrite does not either.** GitHub keeps `refs/pull/<n>/head` after the branch
    is deleted and after the PR merges, so a commit pushed once stays fetchable
    by SHA — `gh api repos/<owner>/<repo>/commits/<sha>` resolves it and the web
    UI serves it. No history rewrite on your side can reach that ref. A clean
    `git grep` on `staging` therefore proves nothing about what is published;
    check `git branch -r --contains <sha>` and the PR head refs. Only the host
    can purge it.
  - **Downstream registries are immutable.** crates.io, `proxy.golang.org`, npm,
    hex.pm, an OCI registry or the published docs site **cannot be fixed by
    rewriting git history**. Check the fixture before the release, not after.
  - **Scrubbing quietly.** A commit message, branch name or PR title that names
    the affected party re-publishes exactly what the commit removes. Describe
    the change by class.
  - **Commit identity is content.** Author and committer email cannot be
    corrected without rewriting history. Verify `git config user.email` in every
    clone and worktree; a global identity survives a re-clone.

  **When searching for such data, anchor every pattern.** An organization
  abbreviation is usually a substring of ordinary English — here a bare
  three-letter match returned ~20,000 lines against ~480 real ones, matching
  `equal`, `manual`, `actual`, `virtual`, `toEqual` and `quality`. Prove a
  pattern does not over-match before feeding it to a bulk or history-rewriting
  tool.

  If you discover captured data already committed, do not quietly delete it:
  determine how far it spread first — other fixtures, published packages, PR
  head refs, the docs site, release tags — because the deletion is the easy half.

- **GitHub is the collaboration host for this repository.** Issues, pull requests,
  reviews and comments for `carverauto/serviceradar` go through `gh` against
  <https://github.com/carverauto/serviceradar>. The Forgejo instance at
  `code.carverauto.dev` is **retired for this repo** — do not link to it, clone from it,
  or file against it. Two consequences that bite:
  - **Forgejo issue/PR numbers do not map to GitHub numbers.** A doc citing "issue #4851"
    from the Forgejo era does not become GitHub #4851. Find the real GitHub equivalent or
    drop the link; never just swap the hostname.
  - Sibling repos moved too: `serviceradar-sdk-go`, `serviceradar-sdk-rust`, `crm`,
    `gitops`, `arancini`, and `serviceradar-commercial` (which replaced `serviceradar-control`)
    are all on GitHub (`github.com/carverauto/...`).

  Historical records keep their original references: the `CHANGELOG`, anything under
  `openspec/changes/archive/`, dated `docs/learnings/adlr/` entries, and test fixtures that
  deliberately exercise the Forgejo release path all describe what was true at the time.
  Rewriting them would falsify the record.

- **Never push directly to `staging` (or any shared/protected branch).** No
  `git push origin <ref>:refs/heads/staging`, no fast-forward push, no
  exceptions — not even when asked to "get this into staging." Land changes on a
  feature branch and open a pull request, or hand the `git push` to the user.
  Direct pushes to staging are unacceptable.
- **Always push with an explicit refspec: `git push origin <local>:refs/heads/<branch>`.**
  NEVER `git push origin <branch>` or `git push` — `push.default=upstream` plus a
  branch that tracks `origin/staging` (which `git worktree add -b <name> origin/staging`
  sets up) silently redirects the push to **staging**. Create feature worktrees with
  `git worktree add --no-track -b <name> origin/staging`, and verify the push line says
  `-> <name>`, never `-> staging`.
- **`origin` is GitHub (`git@github.com:carverauto/serviceradar.git`). The Forgejo host
  at `code.carverauto.dev` is READ-ONLY and is a trap.** It still answers `git fetch`,
  `git ls-remote` and `git clone`, so a stale `origin` looks healthy right up to the
  push, which is refused for "access rights" — after the work is done. Two things follow.
  First: **git worktrees share the main clone's config**, so repointing `origin` once in
  `~/src/serviceradar` fixes every worktree; there is no per-worktree remote to update,
  and a worktree that pushes to Forgejo means the MAIN clone is stale. Second: **verify
  the destination host in the push output**, not just the branch name — `-> <name>` is
  necessary but not sufficient when two remotes carry the same refs.
- **CI is defined in `.github/workflows/` and `buildbuddy.yaml`.** Consult the live
  definitions for job inventories and trigger conditions.
- **After `git worktree add` (or any extra checkout), symlink the gitignored
  Bazel rc files before any `bazel` command.** `.bazelrc` try-imports
  `%workspace%/.bazelrc.remote` and `.bazelrc.local`. Both are gitignored:
  they hold the BuildBuddy API key and the remote cache/executor overrides.
  `git worktree add` only checks out tracked files, so a new worktree has
  neither. Without them `--config=remote` / `--config=ci` cannot authenticate:
  Bazel prints `PERMISSION_DENIED: Missing API key` and never reaches RBE
  (local crawl or abort). `bb view` still works from the primary clone — that
  is not proof the worktree is wired for remote execution. From the checkout
  that already has the files:

  ```
  ln -sfn "$PRIMARY/.bazelrc.remote" "$WT/.bazelrc.remote"
  test -e "$PRIMARY/.bazelrc.local" && ln -sfn "$PRIMARY/.bazelrc.local" "$WT/.bazelrc.local"
  test -f "$WT/.bazelrc.remote"
  ```

  Same rule for `/tmp/...` trees, `jj workspace add`, and extra clones. Never
  commit those files.
- **Cut releases with `scripts/cut-release.sh`.** Update `CHANGELOG` and `VERSION`
  first (the script validates a CHANGELOG entry for the version, and updates
  `VERSION`, `helm/serviceradar/Chart.yaml`, and the demo ArgoCD source). The
  user runs the release/push.
- **All metrics/telemetry flow through NATS JetStream first and are persisted by
  `rust/telemetry-writer` — never write metrics directly to the database and never
  add new telemetry processors to legacy Elixir `EventWriter`.** Every metric,
  event, and log source (interface/flow/OTEL/routing metrics, SNMP counters,
  gNMI metrics, OCSF events, and sysmon cpu/mem/disk/process) MUST publish to a
  canonical JetStream subject (`metrics.>` `MetricBatch`, `events.ocsf.>` OCSF
  JSON with deterministic RFC 9562 UUIDv7 `"id"` matching
  `rust/telemetry-writer/src/transforms/ids.rs`, or `logs.>`) and be persisted by
  **`rust/telemetry-writer`** (`rust/telemetry-writer/src/worker/routing.rs`).
  Legacy Elixir `EventWriter` ingestion (its Broadway pipelines and supervisor)
  is retired for bulk telemetry ingestion — do NOT add new telemetry streams,
  consumers, or `EventWriter.Processors.*` modules for new metrics, events, or
  logs (only CNPG control-plane state handoffs via `STATE_V1` under
  `ServiceRadar.TelemetryWriter.StateOwners`, stream/consumer reconcilers
  `ServiceRadar.EventWriter.ConsumerReconciler` /
  `ServiceRadar.TelemetryWriter.StateStreamReconciler`, and existing
  edge-record projection seams remain in Elixir). CNPG remains the control-plane/current-state store. When
  StarRocks is enabled it is the ONLY telemetry store: `rust/telemetry-writer`
  writes telemetry to StarRocks and not to CNPG, and telemetry readers read the
  warehouse, never a CNPG telemetry table (which stops receiving rows); when
  StarRocks is disabled, `rust/telemetry-writer` writes telemetry to CNPG
  (see `openspec/changes/extend-starrocks-to-all-telemetry`, design Decision 1).
  Never both at once, and never neither: CNPG stays a complete telemetry backend
  for installations without StarRocks, so do not remove a CNPG telemetry writer,
  reader or table when adding its warehouse counterpart.
  The approved exceptions are flows and exposure intelligence. NetFlow, sFlow, IPFIX and process
  attribution are stored only in StarRocks, with no CNPG writer or reader.
  `in:flows` and `in:attributed_flows` require StarRocks and return
  `{:error, :starrocks_required}` without it. Their UI must report that state
  rather than read legacy CNPG flow rows. Without StarRocks, the chart refuses
  to render the flow collector, and `rust/telemetry-writer` acknowledges flow batches
  without storing them. Do not add a CNPG flow write path back. See
  `openspec/changes/archive/2026-10-07-move-flow-attribution-to-starrocks`, commit `a1c9468b95`,
  and `openspec/changes/add-starrocks-telemetry-analytics`.
  Exposure intelligence and its host evidence also require StarRocks, per the
  [product-owner approval of 2026-10-18](https://github.com/carverauto/serviceradar/issues/5745#issuecomment-6255360407)
  and `openspec/changes/add-srql-exposure-intelligence`, design Decision 15.
  Exposure entities return `{:error, :starrocks_required}` without it, and their
  UI must report that state. Do not add a CNPG exposure projection or evidence
  fallback. Vulnerability assessments remain in CNPG and remain queryable via
  `in:devices cve:` and `in:endpoint_vulnerability_assessments`.
  Collectors and agents MUST NOT write metrics straight to CNPG or StarRocks, and
  core MUST NOT ingest a metric path that bypassed JetStream. The legacy
  agent→gateway→core gRPC `StreamStatus` path that writes sysmon metrics directly
  to the database is the one known exception, being migrated to JetStream (see
  `openspec/changes/archive/2026-07-04-add-causal-anomaly-detection`). Status-path MTR traces
  use `mtr.results.>` (see `MtrResultPublisher`). A scheduled trace under a current
  `serviceradar.mtr.scheduled_trace` grant is an edge record stored by
  `ServiceRadar.Edge.Projectors.ScheduledMtrTrace` after that JetStream
  delivery, not from `mtr.results.>`. Do not add new direct-to-DB
  metric writes. The reason is architectural, not stylistic: a metric that lands
  straight in a hypertable is invisible to every real-time consumer (anomaly
  detection, the causal engine) until it is queried back out. Keeping all metrics
  on JetStream first makes every stream subscribable.
- **Use RFC 9562 UUIDv7 for new primary keys and time-ordered or idempotent
  event IDs — never UUIDv4 for new tables or retryable events.** Time-ordered
  UUIDv7 preserves B-tree and partition locality in CNPG and StarRocks while
  remaining globally unique, and deterministic UUIDv7 deduplicates JetStream
  redeliveries across both backends:
  - **Elixir / Ash**: declare `uuid_v7_primary_key :id` on new Ash resources and
    use `Ash.UUIDv7.generate()` / `Ash.UUIDv7.bingenerate()` instead of
    `Ecto.UUID.generate()`. In PostgreSQL 18 migrations that need a DB default,
    use `fragment("uuidv7()")` instead of `gen_random_uuid()`.
  - **Rust**: use `deterministic_uuid_v7` / `deterministic_uuid_v7_bytes` in
    `rust/telemetry-writer/src/transforms/ids.rs` for idempotent telemetry/event
    identities, or `uuid::Uuid::now_v7()` when non-deterministic time-ordered
    IDs are needed.
  - **Go**: use `github.com/google/uuid` `uuid.NewV7()` for new time-ordered
    IDs, or deterministic RFC 9562 UUIDv7 for retryable event identities.
  - **Deterministic RFC 9562 UUIDv7 layout** (canonical across Elixir, Rust, and
    Go for retryable/redeliverable OCSF events and records): 48-bit big-endian
    Unix `timestamp_ms` in bytes `0..6` followed by the first 10 bytes of
    `SHA-256(seed)` in bytes `6..16`, with version nibble `7`
    (`(b6 & 0x0f) | 0x70`) and RFC 9562 variant `10xx` (`(b8 & 0x3f) | 0x80`).
    `rust/telemetry-writer` preserves a valid incoming UUIDv7 `"id"` verbatim,
    giving both time-ordered locality and idempotent `ON CONFLICT` / warehouse
    deduplication.
  - **Exceptions & guardrails**:
    - **Never use UUIDv7 for secrets or security tokens** (bearer, OAuth,
      session, API, enrollment, or CSRF tokens): its 48-bit timestamp prefix is
      predictable. Keep CSPRNG tokens (`:crypto.strong_rand_bytes/1`, opaque
      random tokens, or existing auth-boundary UUIDv4 contracts).
    - **Keep UUIDv5 / hash-derived IDs** for non-time-ordered deterministic
      identities (such as content-addressed records or deterministic `sr:<hash>`
      device IDs) so identity reconciliation stays stable.
    - **Forward-only on existing tables**: do not rewrite historical UUIDv4
      rows, and keep composite `(inserted_at, id)` / `(time, id)` keyset
      cursors on existing mixed-epoch tables; only drop timestamp tie-breakers
      on newly created tables or TTL'd tables after the retention window rolls
      over. In raw SQL (including when `SET search_path TO ''` applies), use
      native PostgreSQL 18 `uuidv7()` (`pg_catalog.uuidv7()`).
- **Integration and device credentials use the unified CNPG credential model —
  never Kubernetes/Vault/Helm/env secrets.** Community strings, SNMPv3 users,
  UniFi / Proxmox / NetBox / Armis / plugin tokens, SSH-to-device keys, and
  anything else used to talk to a monitored device or a third-party integration
  MUST store encrypted material in `platform.network_credential_secrets` and be
  managed through the canonical credentials settings area. Credential rules are
  scoped bindings (provider, auth method, purpose, target query, edge scope) and
  remain the preferred path when credentials must be selected dynamically for a
  target or compiler. A typed consumer whose own record defines the scope, such
  as an SNMP profile, may reference a reusable credential directly.

  Do **not** add consumer-local plaintext/ciphertext columns or an untracked
  `credential_secret_id` shortcut. Any new direct reference requires an approved
  product contract, a restrictive foreign key, inclusion in the complete
  credential-usage inventory and guarded-deletion checks, and a navigable usage
  surface. Do **not** mark a device/integration descriptor `supports_rules: false`
  merely to hide it from the rule form.

  Kubernetes Secrets, OpenBao/Vault, Helm values, process environment, Docker
  secrets, and SPIFFE SVIDs are only for **ServiceRadar talking to itself**: CNPG,
  NATS, the Dgraph ACL credential, SPIFFE/mTLS between core/gateway/agent,
  registry pull, image signing, session/JWT keys. They are not a store for "the
  SNMP password for farm01".

  `network_credential_secrets` is the operator-facing inventory of reusable
  encrypted material; `network_credential_rules` controls where that material
  may be applied. A zero-rule credential can still be live because a typed
  consumer such as an SNMP profile references it. Existing rule-bound,
  standalone, and direct-bound credentials must remain manageable and continue
  working without secret re-entry while consumers migrate to the unified model.
- **Close the path that creates bad data before you delete it, and never trust a
  deletion you have not re-checked.** Deleting first looks like it worked and is
  not: on 2026-08-23 a phantom device (`169.254.0.1`, an APIPA address a switch
  reported on its own interface) was soft-deleted twice and came back both times.
  A sweep re-adopted the record as a target and revived it, and the revival
  cleared `deleted_reason`/`deleted_by` — so the cleanup left **no trace it had
  ever happened**, and the record was indistinguishable from one never deleted.

  Practical consequences, all of them earned:
  - **Find every writer, not the obvious one.** Three code paths clear a device
    tombstone: `Device` actions `:gateway_restore` and `:restore`, and a raw Ecto
    `on_conflict` in `inventory/sync/device_writes.ex` that never builds an Ash
    changeset. A guard placed in an Ash change module is blind to the third by
    construction. `grep` for the attribute, not for the action.
  - **Re-query after deleting**, and again after the job that creates the data
    has run. "The delete returned `{:ok, ...}`" is not evidence the row is gone.
  - Prefer an audit record that is **append-only**. An audit that can reject a
    write grows a bypass flag, and the bypass becomes the default.
  - Device revivals are now recorded: a trigger writes
    `platform.device_revival_audit` whenever `deleted_at` goes from set to NULL,
    capturing the `deleted_by`/`deleted_reason` the revival is about to destroy.
    If a deletion you made appears to have been undone, query that table by
    `device_uid` rather than re-deleting and hoping.

- **A verification must be able to FAIL, and you must read what it actually
  printed.** Before believing a green result:
  - **Gate on the artefact, not the job.** Query for rows written after the
    deploy, for the specific device — a job can log `success` with stale counts
    while writing zero rows.
  - **Copy the real log line** out of the output before writing a pattern for it.
  - **Confirm the run started after the rollout finished.** Mid-rollout, old and
    new pods serve simultaneously and old pods keep producing old behaviour.
  - **Give every check an explicit failure branch.** A check that can only
    confirm success is indistinguishable from one that is still waiting.

- **Use `ServiceRadar.HTTP.EgressClient` for external artifact downloads.** Its
  [module documentation](elixir/serviceradar_core/lib/serviceradar/http/egress_client.ex)
  owns the streaming contract and CONNECT-proxy compatibility rationale. The
  regression coverage is in
  `elixir/serviceradar_core/test/serviceradar/http/egress_client_test.exs`.

- **Build features API-first — never trap product capabilities inside LiveView.**
  Every new operator-facing capability (reads, mutations, device/camera controls,
  and workflow actions) MUST be backed by a shared domain service plus an
  authenticated, RBAC-protected HTTP/JSON API from day one, not implemented as a
  LiveView-only `handle_event` flow. Web LiveViews, mobile clients, the CLI, and
  MCP must share the same authorization, input-validation, session, and audit
  boundaries so downstream clients never have to reverse-engineer or bolt on a
  parallel endpoint later. In the same change:
  - Project new user-visible fields on SRQL-backed resources in their SRQL
    entity payload (for example, `camera_sources.ptz_capabilities` in
    `rust/srql/src/query/camera_sources.rs`) rather than only loading them in
    an Ash/LiveView assign.
  - When a new endpoint is part of a narrow-scoped client surface (mobile or
    CLI), register it in `ServiceRadarWebNGWeb.Auth.NarrowScopes` and add
    positive and negative route coverage to its scope tests.
  - Design stateful interactive controls (like camera PTZ or live sessions)
    around cluster-safe session ownership rather than assuming a long-lived
    LiveView process is the only caller.

# ServiceRadar Agent Guide

This repository hosts the ServiceRadar monitoring platform.

## Project Overview

ServiceRadar is a multi-component monitoring platform built with an Elixir/OTP core and Phoenix LiveView web UI (`elixir/serviceradar_core`, `elixir/serviceradar_core_elx`, `elixir/web-ng`), Go edge agent/collectors/CLI (`go/cmd/`), Rust ingestion/query/anomaly crates (`rust/`), and CNPG/TimescaleDB, StarRocks, Dgraph, and NATS JetStream storage/messaging. Builds and tests are orchestrated with Bazel (`MODULE.bazel`).

## Repository Layout

- `elixir/serviceradar_core/`, `elixir/serviceradar_core_elx/` – Core Elixir/Ash domain and control-plane OTP release.
- `elixir/web-ng/` – Phoenix LiveView UI and HTTP/JSON API monolith.
- `go/cmd/`, `go/pkg/` – Go binaries (`agent`, `agent-updater`, `cli`, `data-services`, `faker`, `k8s-inventory`, `tools`, `turn-relay`, `wasm-plugins`, `webhook-addon`, etc.) and shared packages.
- `rust/` – Rust services and NIFs (`srql`, `telemetry-writer`, `anomaly-core`, `anomaly-addon`, collectors).
- `docs/docs/` – User and architecture documentation (`architecture.md`, `data-pipeline.md`, `edge-model.md`).
- `helm/serviceradar/` – Supported Kubernetes installation chart for demo and production deployments.
- `docker/`, `docker/images/` – Container image definitions.
- `proto/` – Protobuf definitions and generated bindings.

## Per-Directory Agent Guides

Before inspecting or editing a subtree, read its closest `AGENTS.md`; `elixir/web-ng/AGENTS.md` is mandatory for `elixir/web-ng/**`.

Before writing or changing any test, load the `test-audit` skill.

- **Bringing a database up to date: `mix serviceradar.db.migrate`, NOT `mix ecto.migrate`.**
  An empty database uses the [baseline bootstrap](docs/docs/database-bootstrap.md#fresh-install).
  `mix ecto.migrate` replays every migration in the tree instead, which is slow and has
  failed outright against a remote instance. Pass `--no-baseline` only when you deliberately
  want the full replay. **The baseline does not work on a database that already carries
  TimescaleDB hypertables, which is every real one** — the schema does not
  round-trip, so the fixture lifecycle replays on an empty database instead. Do not
  reintroduce baselining there; why it cannot work is in
  [docs/agent-runbooks.md](docs/agent-runbooks.md).
- Rust dep bump (cargo + Bazel in one go): `make update-rust-deps REPIN=workspace`, or `scripts/update-rust-bazel-deps.sh [update-mode] [verify-target]` — runs `cargo update` → `cargo check` → `bazel run //third_party/crate_mirror:sync` → `bazel build`. To only refresh the vendored archives after hand-editing the root `Cargo.toml`: `bazel run //third_party/crate_mirror:sync`. See [Rust Dependency Management](.agents/skills/serviceradar-dependencies/SKILL.md#rust-dependency-management).

## Socket Firewall

Prefer Socket Firewall for supported dependency-fetching commands. Prefix JavaScript/TypeScript package manager calls with `sfw`, especially `npm` commands such as `sfw npm ci`, `sfw npm install`, and `sfw npm run ...` when the command may fetch packages. Also use `sfw` for supported Python and Rust package managers (`pip`, `uv`, and `cargo`) when they may download dependencies. Web-NG uses Bun for asset builds; prefix Bun package-manager invocations with `sfw` in CI and Bazel release tooling as a best-effort firewall even though Socket Firewall Free only officially guarantees npm/yarn/pnpm for JavaScript. Socket Firewall Free does not currently support Go, Bazel, or Hex/Mix, so do not wrap those commands unless Socket adds support.

## Coding Guidelines

- **Go**: run `gofmt` on modified files; keep imports organized; favor existing helper utilities in `pkg/`. Avoid introducing new dependencies without updating `go.mod` and Bazel `MODULE.bazel`/`MODULE.bazel.lock` if required.
- **Rust**: run `cargo fmt` + `cargo clippy` on touched crates (notably `rust/srql`); leverage existing Diesel helpers + CNPG pooling utilities before adding new abstractions.
- **Docs**: place new operational runbooks under `docs/` root (alongside `agent-runbooks.md` and `edge-record-dead-letter-runbook.md`), not under `docs/docs/` (that subtree is the published Docusaurus site); keep Markdown ASCII only.
- **Causal / statistical / streaming-anomaly reasoning**: use the **DeepCausality** library (`deep_causality_core` Flow API plus `deep_causality_data_structures` `SlidingWindow`; source at `~/src/deep_causality`), wrapped by the project-owned **`serviceradar-anomaly-core`** crate (`rust/anomaly-core`). DeepCausality is authored by Marvin Hansen, who guides ServiceRadar's anomaly-engine design. **Do not hand-roll a parallel detector** for rolling z-score, running mean/variance, sliding windows, CSM, or equivalent anomaly decisions in Elixir, Go, or a second Rust crate when `serviceradar-anomaly-core` already provides the primitive. A second implementation must be kept in numeric parity by hand and can drift. **`serviceradar-anomaly-core` is the single source of truth**: it powers the edge anomaly add-on (`rust/anomaly-addon`, agent-sidecar) today and a backfill/backtesting CLI. The legacy central `causal_reasoner_nif` + central analysis pipeline are **being retired** (per-series anomaly moved to the edge; see `openspec/changes/archive/2026-07-04-move-anomaly-detection-to-edge`) — do not extend them. If DeepCausality lacks a primitive, add it upstream or to `serviceradar-anomaly-core`, never a divergent reimplementation.
Before adding complexity for a speculative or vanishingly unlikely race or security edge case, explain the concrete failure mode, likelihood, and complexity cost to the user and get their buy-in. Do not silently expand scope for theoretical robustness

## Iron Laws

- **LiveView**: no database queries in disconnected mount. Use streams for lists larger than 100 items. Check `connected?/1` before PubSub subscribe.

## Operational Runbooks

Step-by-step procedures live in [docs/agent-runbooks.md](docs/agent-runbooks.md), so that
this file stays inside its context budget: demo namespace Helm refresh (including the
web-ng-only fast path), Docker Compose refresh, local development against Docker CNPG,
web-ng visual testing and remote dev, the local mTLS ERTS cluster, edge onboarding
testing, the release playbook, CNPG database access, and the SRQL fixture lifecycle.

## Which CI gates actually run on a pull request

Check `triggers.pull_request.branches` in `buildbuddy.yaml` and `on:` in
`.github/workflows/elixir-quality.yml` before relying on a stacked PR's green
checks. A base branch outside those filters does not receive those gates.
Either target the PR at a listed branch or run `make test` and
`./scripts/elixir_quality.sh --project <project> --lint-only` locally and say so
on the PR. Verify with
`gh api repos/carverauto/serviceradar/commits/<sha>/status` -- `BazelCI` reports
as a commit STATUS, not a check-run, so it is absent from
`gh api .../check-runs` output entirely.

A docs-only change runs no heavy CI. `build/ci/detect_docs_only.py` defines it:
`CHANGELOG`, Markdown, `docs/**` and `openspec/**`, minus the paths a build or test
reads. The three required BazelCI statuses still post success after skipping, the
GitHub workflows' `paths:` filters are derived from that file (checked by
`//build/contracts:docs_only_ci_contract_test`), and LargeIngestionGate still runs
on every staging push. When a build or test starts reading a Markdown file, add it
to `BUILD_INPUT_PATTERNS` there.

## When Updating This File

- Keep build/test commands, Bazel worktree setup, and runbook pointers current when tooling changes.

## Multitenancy Guardrails

ServiceRadar is single-deployment. Do not add multitenancy features, per-customer routing, or multitenancy bypass modes (`:bypass`, `:bypass_all`, `allow_global` overrides). Keep all access scoped to the deployment and schema defined by the database connection.

## Logs & Tests

After changes, compile and run applicable tests; read their output and report every check not run.

**A test that commits data must delete it.** CI shares fixture databases across tests: the core
serial lanes are partitioned deterministically from `SERIAL_INTEGRATION_MODULE_COUNTS`, and each
web-ng `networks_live_db_test` shard shares one lane clone across its files. A row one test leaves behind
breaks a count or pagination assertion in an unrelated test, and a PR that only adds a test file
reshuffles the partition and turns that leak into a failure (#5681).
- Prefer the boxed sandbox. Go unboxed (`sandbox: :unboxed`, `sandbox: false`, work in a process
  outside the sandbox, `setup_all` inserts, Go/Rust tests against a shared DB) only when the test
  needs it: DDL, `TRUNCATE`, refreshes, real concurrency or commit visibility.
- An unboxed test deletes every row it creates in `on_exit`, including rows a fixture helper
  created indirectly (a plugin behind a package, an assignment's package). Capture ids with
  `RETURNING` and delete the parent row when the foreign keys cascade.
- Never assume a table is empty. Scope assertions to the test's own unique ids, or measure the
  baseline first and assert relative to it.
- When a test fails because of rows it did not create, find and fix the leaking test. Do not
  loosen the failing assertion.

## Tools

### Browser automation

- Use installed, security-patched Chrome with `chromiumSandbox: true` for local
  Playwright automation. `.playwright/cli.config.json` sets these defaults for
  `playwright-cli`; direct library calls must set them explicitly too. Verify the
  actual launched browser version, not just the Playwright package version.
- Keep local automation on trusted application pages with a separate, temporary
  browser profile. Use hosted web tools for untrusted public-site research. If
  an untrusted site requires browser interaction, use a disposable isolated
  environment without host credentials, home-directory mounts, or a Docker socket.
  An isolated Playwright profile alone is not host isolation.
- Keep the Bazel browser tests in their pinned RBE containers. Do not reuse those
  bundled browsers for general browsing or disable the local Chromium sandbox to
  make a launch succeed. Browser package and container updates must be verified
  together; updating Playwright alone does not prove Chromium is patched.

Tidewave MCP tools are optional and may not always be available. Use them when present for deeper inspection, but proceed without them when unavailable.
