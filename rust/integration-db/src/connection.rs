/*
 * Copyright (c) "2026" . Marvin Hansen All Rights Reserved.
 */

//! PostgreSQL connections for fixture administration.

use crate::{config, fixture_dns};
use anyhow::{Context, Result};
use srql::db::PgRustlsConnect;
use tokio::task::JoinHandle;
use tokio_postgres::{Client, Config as PgConfig, NoTls};

/// The role that owns every clone this crate creates, and the generation databases
/// themselves.
///
/// Resolved from `database.owning_role` in the declared environment, alongside the application
/// role that runs the suite. There is no per-setting environment override: provisioning and test
/// connections therefore cannot silently disagree about the owner of a disposable clone.
pub fn database_owner() -> Result<String> {
    Ok(config::Fixture::from_env()?.owning_role()?.to_string())
}

/// The admin URL, which must have rights to CREATE/DROP DATABASE and install extensions.
pub fn admin_url() -> Result<String> {
    let fixture = config::Fixture::from_env()?;
    let database = fixture.admin_database()?.to_string();
    Ok(fixture.admin_url_for(&database)?.expose().to_string())
}

/// Connect with the admin credentials, optionally overriding the database.
///
/// The returned [`JoinHandle`] drives the connection. Dropping the handle detaches
/// the task; abort it to close immediately when cancelling a multi-connection operation.
pub async fn connect_admin(database: Option<&str>) -> Result<(Client, JoinHandle<()>)> {
    let admin_url = admin_url().context("admin URL unavailable")?;
    let mut config = parse_pg_config(&admin_url, "SRQL_TEST_ADMIN_URL")?;

    if let Some(database) = database {
        config.dbname(database);
    }

    connect(config).await
}

/// Parse the shared DSN. The fixture's typed TLS mode drives verification
/// in the connector, independently of tokio-postgres URL parsing.
pub fn parse_pg_config(url: &str, variable: &str) -> Result<PgConfig> {
    // No sslmode rewriting. The DSN this crate builds carries `sslmode=verify-full`, which
    // tokio-postgres does not parse -- it understands disable/prefer/require only. Rather than
    // translate the string down to `require` and re-establish verification elsewhere, the mode is
    // read from the typed field and configures the connector directly; see tls_connector_for.
    srql::db::parse_pg_config(url)
        .with_context(|| format!("{variable} is not a valid PostgreSQL connection string"))
}

/// Removes `sslmode` from a DSN's query string.
///
/// The parameter is meaningful to libpq and to this crate's own assembly, but tokio-postgres
/// rejects the verifying values outright, and leaving it in would make the parse fail on a DSN
/// that is otherwise correct.
pub use srql::db::strip_sslmode;

async fn connect(mut config: PgConfig) -> Result<(Client, JoinHandle<()>)> {
    let fixture = config::Fixture::from_env()?;
    // Built BEFORE the attempt, because the failure has to name what was attempted.
    // tokio-postgres reports "error connecting to server" and nothing else -- not the host, not
    // the role, not whether TLS was even involved -- so a DNS failure, a firewall, a wrong role
    // and an unreachable port all read identically. That cost a CI cycle: `Name or service not
    // known` was the whole diagnostic, and which name went unsaid.
    let target = endpoint(&config, &fixture);

    let tls = tls_connector_for(&fixture)?;
    // Resolve before connecting. Retrying the lifecycle operation itself could
    // replay administrative SQL after a connection was already established.
    fixture_dns::resolve(&mut config)
        .await
        .with_context(|| format!("resolve database address for {target}"))?;
    match tls {
        Some(connector) => {
            let (client, connection) = config
                .connect(connector)
                .await
                .with_context(|| format!("connect to {target}"))?;
            Ok((client, spawn_connection(connection)))
        }
        None => {
            let (client, connection) = config
                .connect(NoTls)
                .await
                .with_context(|| format!("connect to {target}"))?;
            Ok((client, spawn_connection(connection)))
        }
    }
}

/// What a connection was aimed at, for an error message.
///
/// Assembled field by field on purpose. `PgConfig`'s own `Debug` renders the password, so
/// formatting the config -- the obvious shortcut -- would put a live credential in a build log
/// the moment a connection failed.
fn endpoint(config: &PgConfig, fixture: &config::Fixture) -> String {
    let port = config.get_ports().first().copied().unwrap_or(5432);
    let hosts = config
        .get_hosts()
        .iter()
        .map(|host| match host {
            tokio_postgres::config::Host::Tcp(name) => format!("{name}:{port}"),
            other => format!("{other:?}"),
        })
        .collect::<Vec<_>>()
        .join(", ");

    let role = config.get_user().unwrap_or("<no role>");
    let database = config.get_dbname().unwrap_or("<no database>");

    // The TLS posture is what separates "the server refused us" from "we refused the server",
    // and the CA is fetched over the network too -- so name the bundle when one is configured.
    let tls = match fixture.tls_mode() {
        Ok(mode) => {
            let name = fixture.tls_server_name().unwrap_or("<host>");
            format!("{} verifying {name}", mode.as_str_name())
        }
        Err(e) => format!("<unreadable tls_mode: {e}>"),
    };
    let ca = fixture.ca_bundle_url().unwrap_or("<none>");

    format!("{hosts} as {role}, database {database}, tls {tls}, ca bundle {ca}")
}

fn spawn_connection<S, T>(connection: tokio_postgres::Connection<S, T>) -> JoinHandle<()>
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
    T: tokio_postgres::tls::TlsStream + Unpin + Send + 'static,
{
    tokio::spawn(async move {
        if let Err(err) = connection.await {
            eprintln!("postgres connection closed with error: {err}");
        }
    })
}

/// Load the fixture CA for verified modes and retain its configured server name.
fn tls_connector_for(fixture: &config::Fixture) -> Result<Option<PgRustlsConnect>> {
    // The typed mode decides, not a substring of a query string. `require_verified_tls` used to
    // assert that by scanning the DSN, which held only for callers whose DSN came through the
    // credential pipeline that rewrote it; a DSN from a secret store bypassed the check entirely.
    let verifies = matches!(
        fixture.tls_mode()?,
        serviceradar_config_schema::TlsMode::VerifyCa
            | serviceradar_config_schema::TlsMode::VerifyFull
    );
    if !verifies {
        return Ok(None);
    }

    let Some(pem) = fixture.ca_pem()? else {
        return Ok(None);
    };

    // Building the connector is `srql::tls`, shared with the SRQL service. Two implementations
    // of one security decision drift, and these two already had: this one refused client
    // certificates outright while srql's read its CA from a file path.
    Ok(Some(srql::tls::postgres_connector(
        &pem,
        None,
        None,
        fixture.tls_server_name(),
    )?))
}
