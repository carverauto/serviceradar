---
title: Database Bootstrap
---

# Database Bootstrap

ServiceRadar uses two database startup paths:

- Fresh installs apply the committed platform schema baseline from
  `elixir/serviceradar_core/priv/repo/baseline/`.
- Existing installs use the migration ledgers to identify pending migrations.

The baseline path exists so a new database gets the current schema directly
instead of replaying every historical upgrade migration. Upgrade migrations
remain the source of truth for existing deployments.

## Fresh Install

On startup, core classifies the database before applying schema changes. A
database is treated as empty only when there are no platform-owned schema
objects beyond bootstrap metadata and no migration ledger rows.

For an empty database, startup:

1. Verifies the baseline checksum and validates `migration_versions` in
   `metadata.json` against the migration files on disk.
2. Applies `platform_schema.sql` through the core Postgrex connection.
3. Records only the listed versions as applied in the configured migration
   ledger. The ledger selection contract is documented in
   [`SchemaBootstrap.migration_ledger_table/1`](https://github.com/carverauto/serviceradar/blob/staging/elixir/serviceradar_core/lib/serviceradar/repo/schema_bootstrap.ex).
4. Records the applied baseline in `platform.serviceradar_schema_baselines`.
5. Runs every unlisted migration. The `included_through` field gives the
   highest listed version. A migration merged after the snapshot still runs
   even if its timestamp is earlier.

## Existing Install

If `platform.schema_migrations`, `platform.ash_schema_migrations`, or legacy
`public.schema_migrations` contains migration rows, startup does not apply the
baseline. It runs pending migrations normally.

For databases that recorded the affected December 2026 snapshot, a repair migration
checks for missing tables and indexes and reuses the original migrations to
restore them. Rolling back the repair leaves those objects and their data intact.

## Ambiguous State

If platform objects exist but migration metadata is missing, startup fails
closed. Restore from backup or repair the migration ledger before retrying. Do
not force the baseline over a partially created database.

## Data Model

ServiceRadar keeps all application data in a single PostgreSQL schema, `platform`
(the default for OSS single-deployment mode). The app user's `search_path` is set
to that schema, and it is created automatically during bootstrap.

The core telemetry and event tables include:

- `platform.events` -- deprecated, unused CloudEvents-style table retained for schema compatibility. No shipped ingest path writes it; SRQL `in:events` reads OCSF events instead.
- `platform.ocsf_events` — OCSF Event Log Activity entries produced by log
  promotion and internal producers. EventWriter is the only writer: producers
  publish to JetStream and never insert directly.
- `platform.logs` — OTEL-style log records, likewise written only by
  EventWriter.
- `platform.otel_traces` — distributed tracing spans.
- `platform.otel_metrics` — OTEL metric samples.

The telemetry tables are TimescaleDB hypertables, so they are partitioned into
time-ordered chunks and support compression and retention policies. Derived
rollups (for example trace and metric summaries) are maintained as Timescale
continuous aggregates in the `platform` schema, which incrementally materialize
bucketed views over the raw hypertables.
