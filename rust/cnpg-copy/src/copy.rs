//! Transactional staging-table binary COPY client (PgBouncer transaction-mode safe).

use bytes::Bytes;
use futures::SinkExt as _;
use thiserror::Error;
use tokio_postgres::{Client, NoTls};
use tokio_postgres_rustls::MakeRustlsConnect;

use crate::classify::{PgErrorClass, classify_pg_error};
use crate::encoder::EncodeError;

const PG_MAX_IDENT_LEN: usize = 63;

/// Supported PostgreSQL column types for telemetry COPY specs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum PgColumnType {
    SmallInt,
    Integer,
    BigInt,
    Real,
    DoublePrecision,
    Boolean,
    Text,
    Jsonb,
    Uuid,
    Timestamptz,
    Bytea,
    TextArray,
}

impl PgColumnType {
    /// Returns the canonical PostgreSQL SQL type name.
    #[must_use]
    pub fn as_sql(self) -> &'static str {
        match self {
            Self::SmallInt => "smallint",
            Self::Integer => "integer",
            Self::BigInt => "bigint",
            Self::Real => "real",
            Self::DoublePrecision => "double precision",
            Self::Boolean => "boolean",
            Self::Text => "text",
            Self::Jsonb => "jsonb",
            Self::Uuid => "uuid",
            Self::Timestamptz => "timestamptz",
            Self::Bytea => "bytea",
            Self::TextArray => "text[]",
        }
    }
}

/// Column definition inside a [`TableCopySpec`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ColumnSpec {
    pub name: String,
    pub pg_type: PgColumnType,
}

impl ColumnSpec {
    #[must_use]
    pub fn new(name: impl Into<String>, pg_type: PgColumnType) -> Self {
        Self {
            name: name.into(),
            pg_type,
        }
    }
}

/// Conflict handling applied when moving rows from the temp staging table into the target.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub enum ConflictClause {
    /// `ON CONFLICT DO NOTHING`
    #[default]
    DoNothing,
    /// `ON CONFLICT ("col1", "col2") DO NOTHING`
    ColumnsDoNothing(Vec<String>),
}

/// Target table specification and SQL generator for binary COPY loads.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TableCopySpec {
    pub schema: String,
    pub table: String,
    pub columns: Vec<ColumnSpec>,
    pub conflict: ConflictClause,
}

impl TableCopySpec {
    #[must_use]
    pub fn new(
        schema: impl Into<String>,
        table: impl Into<String>,
        columns: Vec<ColumnSpec>,
        conflict: ConflictClause,
    ) -> Self {
        Self {
            schema: schema.into(),
            table: table.into(),
            columns,
            conflict,
        }
    }

    /// Validates that schema, table, and column identifiers are safe and non-empty.
    pub fn validate(&self) -> Result<(), CopyError> {
        if self.schema.is_empty() || self.schema.contains('\0') {
            return Err(CopyError::InvalidSpec("invalid schema name".to_owned()));
        }
        if self.table.is_empty() || self.table.contains('\0') {
            return Err(CopyError::InvalidSpec("invalid table name".to_owned()));
        }
        if self.columns.is_empty() {
            return Err(CopyError::InvalidSpec(
                "TableCopySpec must declare at least one column".to_owned(),
            ));
        }
        for col in &self.columns {
            if col.name.is_empty() || col.name.contains('\0') {
                return Err(CopyError::InvalidSpec("invalid column name".to_owned()));
            }
        }
        if let ConflictClause::ColumnsDoNothing(cols) = &self.conflict {
            if cols.is_empty() {
                return Err(CopyError::InvalidSpec(
                    "ColumnsDoNothing conflict clause cannot be empty".to_owned(),
                ));
            }
            for col in cols {
                if col.is_empty() || col.contains('\0') {
                    return Err(CopyError::InvalidSpec(
                        "invalid conflict column name".to_owned(),
                    ));
                }
            }
        }
        Ok(())
    }

    /// Returns the safe temp staging table name (`_sr_stage_<name>`, <= 63 bytes).
    #[must_use]
    pub fn staging_table_name(&self) -> String {
        let prefix = "_sr_stage_";
        let sanitized: String = self
            .table
            .chars()
            .map(|c| {
                if c.is_ascii_alphanumeric() || c == '_' {
                    c.to_ascii_lowercase()
                } else {
                    '_'
                }
            })
            .collect();
        let mut name = format!("{prefix}{sanitized}");
        if name.len() > PG_MAX_IDENT_LEN {
            name.truncate(PG_MAX_IDENT_LEN);
        }
        name
    }

    /// Returns `"schema"."table"`.
    #[must_use]
    pub fn qualified_target(&self) -> String {
        format!("{}.{}", quote_ident(&self.schema), quote_ident(&self.table))
    }

    /// Returns the comma-separated quoted column list.
    #[must_use]
    pub fn quoted_columns(&self) -> String {
        self.columns
            .iter()
            .map(|c| quote_ident(&c.name))
            .collect::<Vec<_>>()
            .join(", ")
    }

    /// Returns `CREATE TEMP TABLE "_sr_stage_<name>" (LIKE "schema"."table" INCLUDING DEFAULTS) ON COMMIT DROP`.
    #[must_use]
    pub fn create_staging_sql(&self) -> String {
        format!(
            "CREATE TEMP TABLE {} (LIKE {} INCLUDING DEFAULTS) ON COMMIT DROP",
            quote_ident(&self.staging_table_name()),
            self.qualified_target()
        )
    }

    /// Returns `COPY "_sr_stage_<name>" (<cols>) FROM STDIN WITH (FORMAT binary)`.
    #[must_use]
    pub fn copy_staging_sql(&self) -> String {
        format!(
            "COPY {} ({}) FROM STDIN WITH (FORMAT binary)",
            quote_ident(&self.staging_table_name()),
            self.quoted_columns()
        )
    }

    /// Returns `COPY "schema"."table" (<cols>) FROM STDIN WITH (FORMAT binary)`.
    #[must_use]
    pub fn copy_target_sql(&self) -> String {
        format!(
            "COPY {} ({}) FROM STDIN WITH (FORMAT binary)",
            self.qualified_target(),
            self.quoted_columns()
        )
    }

    /// Returns `INSERT INTO "schema"."table" (<cols>) SELECT <cols> FROM "_sr_stage_<name>" ON CONFLICT ... DO NOTHING`.
    #[must_use]
    pub fn insert_from_staging_sql(&self) -> String {
        let cols = self.quoted_columns();
        let conflict_sql = match &self.conflict {
            ConflictClause::DoNothing => "ON CONFLICT DO NOTHING".to_owned(),
            ConflictClause::ColumnsDoNothing(conflict_cols) => {
                let list = conflict_cols
                    .iter()
                    .map(|c| quote_ident(c))
                    .collect::<Vec<_>>()
                    .join(", ");
                format!("ON CONFLICT ({list}) DO NOTHING")
            }
        };
        format!(
            "INSERT INTO {} ({cols}) SELECT {cols} FROM {} {conflict_sql}",
            self.qualified_target(),
            quote_ident(&self.staging_table_name())
        )
    }
}

/// Strategy used by [`CnpgCopyClient::copy_batch`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum CopyMode {
    /// Always copy into an `ON COMMIT DROP` temp staging table and `INSERT ... ON CONFLICT DO NOTHING`.
    #[default]
    StagingAlways,
    /// Attempt direct `COPY` into the target table first; on SQLSTATE `23505`
    /// (`UniqueViolation`), roll back and automatically retry through the staging table.
    DirectCopyFirst,
}

/// Outcome of a committed binary COPY batch.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CopyOutcome {
    pub rows_copied: u64,
    pub rows_inserted: u64,
    pub used_staging: bool,
}

/// Errors emitted by [`CnpgCopyClient`].
#[derive(Debug, Error)]
pub enum CopyError {
    #[error("transient CNPG error (code={code:?}): {message}")]
    Transient {
        code: Option<String>,
        message: String,
    },
    #[error("unique violation (code={code}): {message}")]
    UniqueViolation { code: String, message: String },
    #[error("CNPG data error (code={code:?}): {message}")]
    DataError {
        code: Option<String>,
        message: String,
    },
    #[error("binary COPY encode error: {0}")]
    Encode(#[from] EncodeError),
    #[error("invalid TableCopySpec: {0}")]
    InvalidSpec(String),
}

impl CopyError {
    /// Returns the retry classification of this error.
    #[must_use]
    pub fn class(&self) -> PgErrorClass {
        match self {
            Self::Transient { .. } => PgErrorClass::Transient,
            Self::UniqueViolation { .. } => PgErrorClass::UniqueViolation,
            Self::DataError { .. } | Self::Encode(_) | Self::InvalidSpec(_) => {
                PgErrorClass::DataError
            }
        }
    }
}

/// Single-connection binary COPY client safe for PgBouncer transaction mode.
pub struct CnpgCopyClient {
    client: Client,
    mode: CopyMode,
}

impl CnpgCopyClient {
    /// Wraps an already-connected `tokio_postgres::Client`.
    #[must_use]
    pub fn new(client: Client, mode: CopyMode) -> Self {
        Self { client, mode }
    }

    /// Connects using TLS via `tokio-postgres-rustls` and spawns the connection driver task.
    pub async fn connect_tls(
        dsn: &str,
        tls_config: rustls::ClientConfig,
        mode: CopyMode,
    ) -> Result<Self, CopyError> {
        let tls = MakeRustlsConnect::new(tls_config);
        let (client, connection) = tokio_postgres::connect(dsn, tls)
            .await
            .map_err(map_pg_err)?;
        tokio::spawn(async move {
            if let Err(err) = connection.await {
                tracing::warn!(error = %err, "CNPG COPY TLS connection task terminated");
            }
        });
        Ok(Self { client, mode })
    }

    /// Connects without TLS (intended for local/test usage) and spawns the connection driver task.
    pub async fn connect_no_tls(dsn: &str, mode: CopyMode) -> Result<Self, CopyError> {
        let (client, connection) = tokio_postgres::connect(dsn, NoTls)
            .await
            .map_err(map_pg_err)?;
        tokio::spawn(async move {
            if let Err(err) = connection.await {
                tracing::warn!(error = %err, "CNPG COPY connection task terminated");
            }
        });
        Ok(Self { client, mode })
    }

    /// Returns the configured [`CopyMode`].
    #[must_use]
    pub fn mode(&self) -> CopyMode {
        self.mode
    }

    /// Executes a binary COPY batch inside a single PostgreSQL transaction.
    pub async fn copy_batch(
        &mut self,
        spec: &TableCopySpec,
        payload: Bytes,
    ) -> Result<CopyOutcome, CopyError> {
        spec.validate()?;
        match self.mode {
            CopyMode::StagingAlways => self.copy_via_staging(spec, payload).await,
            CopyMode::DirectCopyFirst => match self.copy_direct(spec, payload.clone()).await {
                Ok(outcome) => Ok(outcome),
                Err(CopyError::UniqueViolation { .. }) => {
                    self.copy_via_staging(spec, payload).await
                }
                Err(err) => Err(err),
            },
        }
    }

    async fn copy_direct(
        &mut self,
        spec: &TableCopySpec,
        payload: Bytes,
    ) -> Result<CopyOutcome, CopyError> {
        let tx = self.client.transaction().await.map_err(map_pg_err)?;
        let copy_sql = spec.copy_target_sql();
        let rows_copied = stream_binary_copy(&tx, &copy_sql, payload).await?;
        tx.commit().await.map_err(map_pg_err)?;
        Ok(CopyOutcome {
            rows_copied,
            rows_inserted: rows_copied,
            used_staging: false,
        })
    }

    async fn copy_via_staging(
        &mut self,
        spec: &TableCopySpec,
        payload: Bytes,
    ) -> Result<CopyOutcome, CopyError> {
        let tx = self.client.transaction().await.map_err(map_pg_err)?;
        tx.batch_execute(&spec.create_staging_sql())
            .await
            .map_err(map_pg_err)?;
        let copy_sql = spec.copy_staging_sql();
        let rows_copied = stream_binary_copy(&tx, &copy_sql, payload).await?;
        let insert_sql = spec.insert_from_staging_sql();
        let rows_inserted = tx.execute(&insert_sql, &[]).await.map_err(map_pg_err)?;
        tx.commit().await.map_err(map_pg_err)?;
        Ok(CopyOutcome {
            rows_copied,
            rows_inserted,
            used_staging: true,
        })
    }
}

async fn stream_binary_copy(
    tx: &tokio_postgres::Transaction<'_>,
    copy_sql: &str,
    payload: Bytes,
) -> Result<u64, CopyError> {
    let sink = tx.copy_in(copy_sql).await.map_err(map_pg_err)?;
    let mut sink = std::pin::pin!(sink);
    sink.send(payload).await.map_err(map_pg_err)?;
    sink.finish().await.map_err(map_pg_err)
}

/// Quotes a PostgreSQL identifier by doubling embedded double quotes.
#[must_use]
pub fn quote_ident(ident: &str) -> String {
    format!("\"{}\"", ident.replace('"', "\"\""))
}

fn map_pg_err(err: tokio_postgres::Error) -> CopyError {
    let code = err.as_db_error().map(|e| e.code().code().to_owned());
    let message = err.to_string();
    match classify_pg_error(&err) {
        PgErrorClass::Transient => CopyError::Transient { code, message },
        PgErrorClass::UniqueViolation => CopyError::UniqueViolation {
            code: code.unwrap_or_else(|| "23505".to_owned()),
            message,
        },
        PgErrorClass::DataError => CopyError::DataError { code, message },
    }
}
