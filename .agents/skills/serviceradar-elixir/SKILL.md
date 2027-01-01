---
name: serviceradar-elixir
description: Use for ServiceRadar Elixir, Phoenix, LiveView, Ash/Ecto, migrations, external downloads, Hex dependencies, formatting, or Dialyzer work.
user-invocable: false
metadata:
  internal: true
---

# ServiceRadar Elixir Rules

For `mix serviceradar.db.migrate`, `ServiceRadar.HTTP.EgressClient`, and LiveView mount/streams rules, see [AGENTS.md](../../../AGENTS.md).

## Quality commands

- Elixir workspace quality contract: `./scripts/elixir_quality.sh --project elixir/<project>` and add `--phoenix` for Phoenix apps such as `elixir/web-ng`. PRs gate `--lint-only` (format + Credo), and BazelCI compiles every first-party app with warnings as errors (`warnings_as_errors` on `mix_app`). Dependency audits and Sobelow run daily from `//buildbuddy.yaml`.
- Hermetic on RBE (needing no local Hex `deps/`): `bazel test --config=remote //build/elixir_quality:quality_check`; auto-fix with `bazel run --config=remote //build/elixir_quality:format`. See `build/elixir_quality.bzl` for how Mix inputs are supplied.
- Use `mix dialyzer --format dialyzer` when Dialyxir short format crashes on unknown warning kinds.

## Dialyzer

- **Never degrade production code to silence Dialyzer (or similar type checkers).**
  Idiomatic, readable APIs beat warning-count optimization. Do **not** introduce
  runtime shape hacks, opacity barriers, or non-idiomatic call patterns whose only
  purpose is to make Dialyzer happy. Forbidden patterns include:
  - `:erlang.apply(MapSet, :new, …)` / `apply(Mod, :fun, …)` / variable-module
    `apply` solely to hide success typing
  - "opaque_call" / 0-arity fun wrappers / `:erlang.binary_to_term(term_to_binary(…))`
    barriers around otherwise normal calls
  - Rewriting clear `MapSet` / `URI` / gRPC / Ash call sites into obscure forms to
    dodge opaque-type or error-only success typing noise
  - Broad "fix everything Dialyzer mentions" sweeps that churn APIs without a
    product or correctness win

  **Allowed approaches, in order:**
  1. Fix a real bug or wrong typespec with a clean, idiomatic change (and tests
     when behavior changes).
  2. Leave a false positive alone, or add a **narrow, documented** entry in the
     project's `.dialyzer_ignore.exs` (file + warning kind or short description —
     never directory-wide suppressions).
  3. If Dialyxir cannot render a warning kind (e.g. `:opaque_compare`), report or
     work around the **formatter**, do not reshape application code for it.

  Historical note: PR #4677 chased Dialyzer counts with apply/opaque barriers and
  MapSet churn; it was fully reverted in #4679. Do not reintroduce that style.

## Hex Closure & External Downloads

- **Check the workspace Hex closure when Mix and release dependencies differ.**
  [The Hex build definition](../../../third_party/hex/BUILD.bazel) owns the cross-project
  resolution policy; `third_party/hex/hex_packages.bzl` records the generated
  versions shipped by Bazel.
- External artifact downloads must use
  [ServiceRadar.HTTP.EgressClient](../../../elixir/serviceradar_core/lib/serviceradar/http/egress_client.ex).

## Iron Laws

- **Ecto**: never use `:float` for money. Always pin values with `^` in queries. Use separate queries for `has_many`, `JOIN` for `belongs_to`.
- **UUIDv7**: use `uuid_v7_primary_key :id` on new Ash resources, `Ash.UUIDv7.generate()` / `Ash.UUIDv7.bingenerate()` in Elixir for non-secret IDs (never `Ecto.UUID.generate()` for new non-secret IDs), native PostgreSQL 18 `uuidv7()` (`pg_catalog.uuidv7()`, e.g. `fragment("uuidv7()")`) for SQL defaults and raw SQL inserts, and deterministic RFC 9562 UUIDv7 (`48-bit timestamp_ms || SHA-256(seed)[0..10]` with version `7` + RFC 9562 variant, matching `rust/telemetry-writer/src/transforms/ids.rs`) for retryable JetStream/OCSF event IDs. **Exceptions**: never use UUIDv7 for secret/bearer/OAuth/session/CSRF tokens (predictable timestamp; use CSPRNG tokens), keep UUIDv5/hash IDs for non-time-ordered deterministic identities, and keep `(inserted_at, id)` / `(time, id)` composite cursors on existing tables with historical UUIDv4 rows.
- **Oban**: jobs must be idempotent. Args use string keys. Never store structs in args.
- **Security**: no `String.to_atom/1` with user input. Authorize in every LiveView `handle_event`. Never use `raw/1` with untrusted content.
- **OTP**: no process without a runtime reason. Supervise all long-lived processes.
- **Elixir**: declare `@external_resource` for compile-time files. Wrap third-party library APIs behind project-owned modules. Never use `assign_new` for values refreshed every mount.

## Ash First

Always use Ash concepts, almost never Ecto concepts directly. When a change must remain atomic, implement `atomic/3` or refactor the action to stay atomic. Do not use `require_atomic? false` to silence atomicity warnings.

Ash rebuilds atomic updates from a second changeset. Put compare-and-set filters on the
pending caller changeset, not in an action-level `change filter(...)`. When `change/3`
registers an `after_action` hook, `atomic/3` must return `{:ok, change(changeset, opts,
context)}` rather than bare `:ok`. In an atomic callback, read proposed values from
`changeset.atomics` or `Ash.Changeset.fetch_change/2`; `Ash.Changeset.get_attribute/2`
can return old data or raise when original data is unavailable.

## Database Schema Management

**CRITICAL:** All database schema changes (tables, views, indexes, materialized views, extensions) MUST be managed exclusively through Elixir migrations in `elixir/serviceradar_core/priv/repo/migrations/`.

**CRITICAL:** All tables, indexes, and constraints belong in the `platform` schema. Do not create or reference objects in the `public` schema. In migrations, set `prefix: "platform"` for new tables/indexes/constraints and avoid `prefix: "public"` in references.

Ingestion services must NEVER create database schema or run DDL statements. They
write to existing tables but do not create or modify schema. For migration and
fixture details, see [docs/agent-runbooks.md](../../../docs/agent-runbooks.md).
