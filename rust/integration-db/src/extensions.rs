/*
 * Copyright (c) "2026" . Marvin Hansen All Rights Reserved.
 */

//! Install the extensions and grants in a newly prepared fixture.

use crate::{connect_admin, quote_ident, quote_literal, REQUIRED_EXTENSIONS, REQUIRED_GRAPHS};
use anyhow::{Context, Result};
use tokio::task::JoinHandle;
use tokio_postgres::Client;

struct AbortConnectionOnDrop(JoinHandle<()>);

impl Drop for AbortConnectionOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

pub(crate) async fn install_extensions(database: &str, owner: &str) -> Result<()> {
    let (client, task) = connect_admin(Some(database)).await?;
    // In keyed preparation this future is cancelled if its ownership session dies.
    // Do not detach a separate initializer connection when that happens.
    let _driver = AbortConnectionOnDrop(task);

    // Create the platform schema BEFORE any migration runs, or Ecto's bookkeeping table
    // moves between runs.
    //
    // config/test.exs sets search_path = "platform, public" and
    // migration_default_prefix: "platform". On a database where `platform` does not exist
    // yet, the first migration's unqualified `schema_migrations` falls through the search
    // path and is created in `public`. Every later run then finds `platform` present, creates
    // a SECOND, empty `platform.schema_migrations`, concludes that nothing has been applied
    // and replays migration 1 -- which fails with `relation "edge_sites" already exists`.
    //
    // Observed exactly that: 97 rows in public.schema_migrations, 1 in platform's.
    //
    // The old flow never saw it because it dropped and recreated the database every run, so
    // there was never a second run against an existing schema. A generation database is
    // long-lived and migrated incrementally, so the location has to be stable -- and `platform`
    // is where the project's own convention puts it.
    client
        .batch_execute(&format!(
            "CREATE SCHEMA IF NOT EXISTS platform AUTHORIZATION {};",
            quote_ident(owner)
        ))
        .await
        .context("failed to create the platform schema")?;

    for extension in REQUIRED_EXTENSIONS {
        client
            .batch_execute(&format!(
                "CREATE EXTENSION IF NOT EXISTS {};",
                quote_ident(extension)
            ))
            .await
            .with_context(|| format!("failed to install extension {extension}"))?;
    }

    // AGE keeps its catalogue in ag_catalog, and the application user reaches it as a
    // non-superuser, so the grants are what make the graphs usable at all.
    for statement in [
        format!(
            "GRANT USAGE ON SCHEMA ag_catalog TO {};",
            quote_ident(owner)
        ),
        format!(
            "GRANT ALL ON ALL TABLES IN SCHEMA ag_catalog TO {};",
            quote_ident(owner)
        ),
        format!(
            "GRANT ALL ON ALL SEQUENCES IN SCHEMA ag_catalog TO {};",
            quote_ident(owner)
        ),
        format!(
            "GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA ag_catalog TO {};",
            quote_ident(owner)
        ),
    ] {
        client
            .batch_execute(&statement)
            .await
            .with_context(|| format!("failed to grant on ag_catalog: {statement}"))?;
    }

    create_graphs(&client).await?;
    own_graph_schemas(&client, owner).await
}

/// Hand the per-graph schemas, and everything AGE created inside them, to `owner`.
///
/// `ag_catalog.create_graph` makes a SCHEMA per graph and puts each label's table in it. The
/// grants above cover `ag_catalog` only, so the schemas stayed owned by the admin role that
/// ran `create_graph` and the application user could not even look inside one:
///
///   ERROR 42501 (insufficient_privilege) permission denied for schema platform_graph
///
/// raised by `SELECT to_regclass('platform_graph."Device"')` in migration
/// 20260622210000_add_age_platform_graph_property_indexes.
///
/// GRANT is not sufficient here. That migration goes on to CREATE INDEX on the label table,
/// and index creation requires OWNERSHIP -- no combination of GRANT confers it. So ownership
/// is transferred rather than privileges widened.
///
/// Applied after create_graphs rather than by creating the graphs under `SET ROLE`, because
/// this also has to repair a database whose graphs predate this function. It is idempotent:
/// re-running against already-correct ownership is a no-op, and a graph that does not exist
/// is skipped.
async fn own_graph_schemas(client: &Client, owner: &str) -> Result<()> {
    let graphs = REQUIRED_GRAPHS
        .iter()
        .map(|graph| quote_literal(graph))
        .collect::<Vec<_>>()
        .join(", ");
    let owner_literal = quote_literal(owner);

    client
        .batch_execute(&format!(
            "DO $$
             DECLARE
               graph_name text;
               obj record;
             BEGIN
               FOREACH graph_name IN ARRAY ARRAY[{graphs}] LOOP
                 IF EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = graph_name) THEN
                   EXECUTE format('ALTER SCHEMA %I OWNER TO %I', graph_name, {owner_literal});
                   FOR obj IN
                     SELECT c.relname AS name, c.relkind AS kind
                     FROM pg_class c
                     JOIN pg_namespace n ON n.oid = c.relnamespace
                     WHERE n.nspname = graph_name
                       AND c.relkind IN ('r', 'p', 'S')
                       -- A sequence OWNED BY a column cannot be reowned on its own:
                       --   cannot change owner of sequence \"_ag_label_edge_id_seq\"
                       --   DETAIL: Sequence is linked to table \"_ag_label_edge\"
                       -- It follows its table's owner, so the ALTER TABLE below already
                       -- moves it. Only free-standing sequences need handling here.
                       AND NOT (
                         c.relkind = 'S'
                         AND EXISTS (
                           SELECT 1
                           FROM pg_depend d
                           WHERE d.classid = 'pg_class'::regclass
                             AND d.objid = c.oid
                             AND d.deptype IN ('a', 'i')
                         )
                       )
                     -- Tables before sequences, so a sequence is already carried by its
                     -- table by the time the sequence branch could look at it.
                     ORDER BY (c.relkind = 'S'), c.relname
                   LOOP
                     IF obj.kind = 'S' THEN
                       EXECUTE format(
                         'ALTER SEQUENCE %I.%I OWNER TO %I',
                         graph_name, obj.name, {owner_literal}
                       );
                     ELSE
                       EXECUTE format(
                         'ALTER TABLE %I.%I OWNER TO %I',
                         graph_name, obj.name, {owner_literal}
                       );
                     END IF;
                   END LOOP;
                 END IF;
               END LOOP;
             END
             $$;"
        ))
        .await
        .context("failed to transfer AGE graph schema ownership")
}

/// Create the AGE graphs, tolerating ones that already exist.
///
/// `create_graph` is not idempotent and raises when the graph is present. Catching the
/// exception is not enough on its own: AGE raises `graph "..." already exists` with an
/// errcode that is NOT `duplicate_schema`, which is what an earlier version of this function
/// assumed -- it only ever ran against a freshly created database, so the assumption was
/// never tested. A generation database is long-lived and this runs against one on every
/// invocation, so the existence check is the load-bearing part and the handler is only a race
/// backstop.
///
/// `LOAD 'age'` and the search_path are session state, so they are set in the same batch.
async fn create_graphs(client: &Client) -> Result<()> {
    let graphs = REQUIRED_GRAPHS
        .iter()
        .map(|graph| quote_literal(graph))
        .collect::<Vec<_>>()
        .join(", ");

    client
        .batch_execute(&format!(
            "LOAD 'age';
             SET search_path = ag_catalog, pg_catalog, \"$user\", public;
             DO $$
             DECLARE
               graph_name text;
             BEGIN
               FOREACH graph_name IN ARRAY ARRAY[{graphs}] LOOP
                 IF NOT EXISTS (
                   SELECT 1 FROM ag_catalog.ag_graph WHERE name::text = graph_name
                 ) THEN
                   BEGIN
                     PERFORM ag_catalog.create_graph(graph_name);
                   EXCEPTION
                     WHEN duplicate_schema OR unique_violation THEN NULL;
                   END;
                 END IF;
               END LOOP;
             END
             $$;"
        ))
        .await
        .context("failed to create AGE graphs")
}
