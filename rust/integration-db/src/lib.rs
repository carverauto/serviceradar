/*
 * Copyright (c) "2026" . Marvin Hansen All Rights Reserved.
 */

//! Database lifecycle for the `serviceradar_core` integration suite.
//!
//! Replaces `scripts/reset-test-db.sh`, `scripts/drop-test-db.sh` and
//! `scripts/sweep-stale-core-test-dbs.sh`, so BuildBuddy (`buildbuddy.yaml`)
//! invokes Bazel targets and nothing else.
//!
//! # Why Rust and not Elixir
//!
//! An `ex_unit_test` that depends on `serviceradar_core` costs 28.8-45.6s before it runs a
//! single test -- staging a 140-application ERL_LIBS tree, copying data, starting the BEAM
//! and loading the app. That was measured, not estimated: `unit_tests_external` ran zero
//! tests and still took that long. A `rust_test` in this repo starts in 0.1s.
//!
//! Provisioning and teardown are a handful of DDL statements, so paying the BEAM for them is
//! pure waste. Applying the 368 migrations is NOT here and cannot be: they are
//! `use Ecto.Migration` modules, and only `Ecto.Migrator` can execute them. That step stays
//! an Elixir target and pays the BEAM cost once.
//!
//! # Database naming
//!
//! The name is read, never passed between steps. Provision, teardown and the suite each read
//! the same declared build input -- the file `//build:run_id_file` writes from
//! `--//build:run_id` -- so there is no handoff through a temp file or `GITHUB_ENV`, and no
//! ordering assumption about who wrote it first. The old shell embedded `date +%s`, which is
//! exactly the kind of value a later step cannot recompute.
//!
//! The id is a build flag rather than an environment variable so that no step reads ambient
//! process state to learn which database it owns, and so the value cannot differ between two
//! invocations of one run. Only actions that consume the file are invalidated when it changes;
//! `//build/run_id.bzl` explains why that does not reach any compile.

use std::fs;

use anyhow::{bail, Context, Result};

pub mod config;
mod connection;
pub mod connection_observer;
mod extensions;
pub mod fixture_dns;
pub mod generation;

pub use connection::{admin_url, connect_admin, database_owner, parse_pg_config, strip_sslmode};
pub(crate) use extensions::install_extensions;

/// Prefix every database this crate is willing to create or drop must carry.
///
/// Load-bearing, not cosmetic: [`assert_disposable`] refuses any other name, which is what
/// stops a misconfigured environment from pointing teardown or the sweep at the shared
/// fixture itself. Concurrent pull requests use that fixture.
pub const DISPOSABLE_PREFIX: &str = "sr_core_test_";

/// PostgreSQL's identifier limit. A name over this is silently truncated by the server,
/// which would make two runs collide on one database.
const MAX_IDENTIFIER_BYTES: usize = 63;

/// Where //build:run_id_file lands in runfiles. A declared input of every lifecycle target.
const RUN_ID_RUNFILE: &str = "build/run_id_file.txt";

/// Collisions only matter between runs that are live at the same time, and the sweep drops
/// the rest, so eight hex characters over a handful of concurrent runs is ample. A full
/// dash-stripped UUID still fits: 13-byte prefix + 32 + a shard suffix stays under 63.
const MIN_RUN_ID_BYTES: usize = 8;
const MAX_RUN_ID_BYTES: usize = 32;

/// What a step says when the run id was never passed.
///
/// It names the flag, says why there is no default, and gives the whole sequence, because the
/// failure surfaces in ONE invocation and the fix belongs to the whole sequence.
const MISSING_RUN_ID: &str = "\
--//build:run_id is not set, so there is no database name to operate on.

Every step of the integration lifecycle derives its disposable database from this one value.
It has no default ON PURPOSE: a constant fallback name lets two runs against the same fixture
share a database, and each teardown then drops the other's data.

Mint one id and pass it to EVERY invocation of the sequence:

    RUN_ID=$(uuidgen | tr -d - | tr 'A-Z' 'a-z' | cut -c1-8)

    bazel ... --//build:run_id=$RUN_ID //rust/integration-db:sweep_stale_dbs
    bazel ... --//build:run_id=$RUN_ID //rust/integration-db:cleanup_generations
    bazel ... --//build:run_id=$RUN_ID //rust/integration-db:prepare_generation
    bazel ... --//build:run_id=$RUN_ID //elixir/serviceradar_core:migrate_generation
    bazel ... --//build:run_id=$RUN_ID //rust/integration-db:prepare_generation
    bazel ... --//build:run_id=$RUN_ID //rust/integration-db:provision_generation
    bazel ... --//build:run_id=$RUN_ID //elixir/serviceradar_core:integration_tests
    bazel ... --//build:run_id=$RUN_ID //rust/integration-db:teardown_db
    bazel ... --//build:run_id=$RUN_ID //rust/integration-db:release_generation";

/// Extensions the schema depends on. Order matters only in that `age` must be present
/// before any graph is created.
const REQUIRED_EXTENSIONS: &[&str] = &[
    "pgcrypto",
    "pg_trgm",
    "citext",
    "timescaledb",
    "age",
    "postgis",
    "vector",
];

/// AGE graphs the application expects to exist.
const REQUIRED_GRAPHS: &[&str] = &["serviceradar_topology", "serviceradar", "platform_graph"];

/// Names the shared fixture itself plus Postgres templates. The sweep will
/// drop any other database older than the cutoff: cancelled CI clones are
/// `sr_core_test_*`, but workstation leftovers use other prefixes and used to
/// accumulate until Timescale workers exhausted the instance.
const PROTECTED_DATABASES: &[&str] = &["postgres", "template0", "template1", "srql_fixture"];

/// Find disposable databases whose own data-directory marker is older than the cutoff.
///
/// Every integration clone uses pg_default. Restricting the query to that tablespace is safer
/// than guessing PostgreSQL's versioned external-tablespace path. Most importantly, the path is
/// derived from each candidate database's OID, and PG_VERSION is written when CREATE DATABASE
/// creates that directory but is not touched by ordinary relation activity.
/// `pg_relation_filepath('pg_database')` names one shared catalog file and therefore gives every
/// database the same all-or-none age.
#[allow(dead_code)] // retained so the prefix-specific age test still compiles
const STALE_DATABASE_QUERY: &str = "SELECT d.datname \
     FROM pg_database AS d \
     JOIN pg_tablespace AS t ON t.oid = d.dattablespace \
     WHERE d.datname LIKE $1 \
       AND t.spcname = 'pg_default' \
       AND (pg_stat_file(format('base/%s/PG_VERSION', d.oid), true)).modification \
           < now() - make_interval(secs => $2::double precision)";

/// Same age rule as [`STALE_DATABASE_QUERY`], but for every database that is
/// not the shared fixture. Keep the NOT IN list identical to
/// [`PROTECTED_DATABASES`] / `go/pkg/srqlfixture/reaper`.
const UNPROTECTED_STALE_QUERY: &str = "SELECT d.datname \
     FROM pg_database AS d \
     JOIN pg_tablespace AS t ON t.oid = d.dattablespace \
     WHERE NOT d.datistemplate \
       AND d.datname NOT IN ('postgres', 'template0', 'template1', 'srql_fixture') \
       AND left(d.datname, 7) <> 'sr_tpl_' \
       AND t.spcname = 'pg_default' \
       AND (pg_stat_file(format('base/%s/PG_VERSION', d.oid), true)).modification \
           < now() - make_interval(secs => $1::double precision)";

/// The per-run database name, read from a declared build input.
///
/// The lifecycle is six separate Bazel invocations that share no process, so each must arrive
/// at the SAME name independently while two overlapping runs must not. That is a run
/// correlation id, and it can only come from outside the build: the caller mints one and
/// repeats `--//build:run_id=<id>` on every invocation. It reaches this crate as a file in
/// runfiles rather than as ambient environment, so the name a step operates on is something
/// the build graph declared.
///
/// There is deliberately no fallback. The previous code derived the name from `GITHUB_RUN_ID`
/// and fell back to one CONSTANT when it was absent, so two concurrent runs against a shared
/// fixture silently used the same database and each teardown dropped the other's data.
pub fn database_name() -> Result<String> {
    let path = config::runfile(RUN_ID_RUNFILE)?;
    let staged = fs::read_to_string(&path)
        .with_context(|| format!("reading the run id staged at {}", path.display()))?;

    validated_run_database_name(staged.trim())
}

/// The pure half of [`database_name`]: everything that can be wrong about a staged name.
///
/// Split from the runfiles read so these guards are unit-testable. They are the whole distance
/// between a malformed flag and a `DROP DATABASE` outside the disposable namespace, which is
/// not a thing to leave exercised only by a live run against a shared fixture.
fn validated_run_database_name(staged: &str) -> Result<String> {
    if staged.is_empty() {
        bail!("{}", MISSING_RUN_ID);
    }

    // //build/run_id.bzl writes the prefix; this checks it independently. The two can drift,
    // and this guard makes that fail loudly rather than pointing the run -- and every
    // `DROP DATABASE` in this crate -- at a name outside the disposable namespace.
    let Some(id) = staged.strip_prefix(DISPOSABLE_PREFIX) else {
        bail!("run id file holds {staged:?}, which does not start with {DISPOSABLE_PREFIX:?}");
    };

    if !(MIN_RUN_ID_BYTES..=MAX_RUN_ID_BYTES).contains(&id.len())
        || !id
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
    {
        bail!(
            "--//build:run_id must be {MIN_RUN_ID_BYTES}..={MAX_RUN_ID_BYTES} characters of \
             [a-z0-9], got {id:?} -- mint one with \
             `uuidgen | tr -d - | tr 'A-Z' 'a-z' | cut -c1-{MIN_RUN_ID_BYTES}`"
        );
    }

    // The heavy bootstrap qualification owns sr_core_test_bootstrap_<random> scratch databases.
    // teardown_run also drops every <base>_% database, so accepting the exact base
    // sr_core_test_bootstrap would let one manual lifecycle delete another run's scratch DB.
    if id == "bootstrap" {
        bail!(
            "--//build:run_id value {id:?} is reserved for heavy bootstrap scratch databases; \
             mint a unique run id with \
             `uuidgen | tr -d - | tr 'A-Z' 'a-z' | cut -c1-{MIN_RUN_ID_BYTES}`"
        );
    }

    Ok(staged.to_string())
}

// The identifier bound is structural rather than checked at runtime: the prefix plus the
// longest accepted id must leave room for a shard suffix inside PostgreSQL's limit. Moving
// either constant fails the BUILD instead of silently truncating a database name -- and a
// truncated name is two runs colliding on one database.
const _: () = assert!(DISPOSABLE_PREFIX.len() + MAX_RUN_ID_BYTES + 8 <= MAX_IDENTIFIER_BYTES);

/// The per-shard database name: [`database_name`] with a shard suffix.
///
/// The integration suite runs as parallel Bazel targets, and each needs its own database --
/// Ecto's SQL sandbox isolates concurrent tests inside one BEAM VM, not across OS processes,
/// so parallel shards against a single database deadlock. Must produce exactly the same
/// string as `test/db/integration_env.exs` derives from `SERVICERADAR_TEST_DB_SHARD`.
pub fn shard_database_name(shard: &str) -> Result<String> {
    if shard.is_empty()
        || !shard
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
    {
        bail!("shard name must be [a-z0-9_]+, got {shard:?}");
    }

    let name = format!("{}_{}", database_name()?, shard);

    if name.len() > MAX_IDENTIFIER_BYTES {
        bail!(
            "sharded database name is {} bytes, over PostgreSQL's {MAX_IDENTIFIER_BYTES}-byte \
             limit: {name}",
            name.len()
        );
    }

    Ok(name)
}

/// Refuse to touch anything that is not a per-run database.
pub fn assert_disposable(database: &str) -> Result<()> {
    if !database.starts_with(DISPOSABLE_PREFIX) {
        bail!("refusing to operate on {database:?}: expected a {DISPOSABLE_PREFIX}* database");
    }
    Ok(())
}

/// Drop every database belonging to this run, including all shards.
///
/// Matches `<database_name()>` and `<database_name()>_<shard>`. Returns the names dropped.
/// Driven by a query rather than the shard list so that a shard count changed between
/// provision and teardown still leaves nothing behind.
pub async fn teardown_run() -> Result<Vec<String>> {
    let base = database_name()?;
    assert_disposable(&base)?;

    let (admin, _task) = connect_admin(None).await?;

    let rows = admin
        .query(
            "SELECT datname FROM pg_database WHERE datname = $1 OR datname LIKE $2 ORDER BY 1;",
            &[&base, &like_prefix(&format!("{base}_"))],
        )
        .await
        .context("failed to list this run's databases")?;

    let mut dropped = Vec::new();

    for row in rows {
        let name: String = row.get(0);

        // The LIKE is already anchored on a disposable prefix; this is what makes a mistake
        // in the query non-destructive rather than merely unlikely.
        if assert_disposable(&name).is_err() {
            continue;
        }

        teardown(&name).await?;
        dropped.push(name);
    }

    Ok(dropped)
}

/// Drop one database. Equivalent to `scripts/drop-test-db.sh`.
pub async fn teardown(database: &str) -> Result<()> {
    assert_disposable(database)?;

    let (admin, _task) = connect_admin(None).await?;

    // FORCE terminates leftover backends; without it a connection the suite failed to close
    // keeps the drop blocked indefinitely.
    admin
        .batch_execute(&format!(
            "DROP DATABASE IF EXISTS {} WITH (FORCE);",
            quote_ident(database)
        ))
        .await
        .with_context(|| format!("failed to drop {database}"))?;

    Ok(())
}

/// Drop leftover fixture databases older than `max_age_secs`.
///
/// Equivalent to `scripts/sweep-stale-core-test-dbs.sh`, plus workstation /
/// bootstrap leftovers that job never named. Runs that are cancelled or whose
/// runner dies never reach teardown, so without this the fixture accumulates
/// databases. Returns the names dropped.
///
/// Does not FORCE the drop: a database another run is still connected to is
/// left for that run. The in-cluster reaper (`k8s/srql-fixtures/scratch-reaper.yaml`)
/// is what FORCE-drops leftovers whose only remaining backends are Timescale
/// workers.
pub async fn sweep_stale(max_age_secs: i64) -> Result<Vec<String>> {
    validate_stale_age(max_age_secs)?;
    let (admin, _task) = connect_admin(None).await?;

    // pg_database has no creation timestamp, so age comes from each database directory's
    // PG_VERSION marker. The OID-derived path is per database; using a pg_database relation path
    // here would age the shared catalog file and classify every disposable database identically.
    let rows = admin
        .query(UNPROTECTED_STALE_QUERY, &[&(max_age_secs as f64)])
        .await
        .context("failed to list stale databases")?;

    let mut dropped = Vec::new();
    for row in rows {
        let name: String = row.get(0);

        // Belt and braces: the SQL already excludes these, but the guard is what
        // makes a mistake in the query non-destructive.
        if is_protected_database(&name) {
            continue;
        }

        match admin.batch_execute(&stale_drop_statement(&name)).await {
            Ok(()) => dropped.push(name),
            // A database another run is actively using is not this sweep's problem.
            Err(err) => eprintln!("could not drop stale database {name}: {err}"),
        }
    }

    Ok(dropped)
}

fn is_protected_database(name: &str) -> bool {
    PROTECTED_DATABASES.contains(&name) || name.starts_with("sr_tpl_")
}

fn stale_drop_statement(database: &str) -> String {
    format!("DROP DATABASE IF EXISTS {};", quote_ident(database))
}

fn validate_stale_age(max_age_secs: i64) -> Result<()> {
    if max_age_secs <= 0 {
        bail!("stale database age must be greater than zero seconds");
    }
    Ok(())
}

/// Quote an identifier. Doubling embedded quotes is what makes it injection-safe.
pub(crate) fn quote_ident(value: &str) -> String {
    format!("\"{}\"", value.replace('"', "\"\""))
}

/// Quote a string literal.
pub(crate) fn quote_literal(value: &str) -> String {
    format!("'{}'", value.replace('\'', "''"))
}

/// Escape a string for use as a literal prefix in `LIKE`.
///
/// `DISPOSABLE_PREFIX` contains underscores, and `_` is a single-character wildcard in
/// `LIKE`. Unescaped, `sr_core_test_%` also matches names like `srXcoreYtestZ...`. Nothing
/// is named that way today, so this is not a live bug -- but the sweep's job is dropping
/// databases, and a pattern that is looser than it looks is the wrong thing to leave in a
/// DROP path. [`assert_disposable`] still re-checks every name it returns.
pub(crate) fn like_prefix(value: &str) -> String {
    format!(
        "{}%",
        value
            .replace('\\', "\\\\")
            .replace('_', "\\_")
            .replace('%', "\\%")
    )
}

#[cfg(test)]
mod tests;
