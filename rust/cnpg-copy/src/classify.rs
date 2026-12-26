//! SQLSTATE error classification ported from `ServiceRadar.EventWriter.TransientFailure` (#7833).

/// Classification of a PostgreSQL / CNPG error.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum PgErrorClass {
    /// Connection, transaction rollback, resource exhaustion, operator
    /// intervention, system error, lock/read-only transition, or transport
    /// disconnect. Must always retry with backoff and never terminate delivery.
    Transient,
    /// SQLSTATE `23505`: duplicate key violation. Triggers staging-table
    /// fallback in `DirectCopyFirst` mode.
    UniqueViolation,
    /// Statement, schema, constraint, or value error (`22`, other `23`, etc.).
    /// Coalescer bisects to isolate poison messages.
    DataError,
}

impl PgErrorClass {
    /// Returns `true` when retrying the same batch later can succeed.
    #[must_use]
    pub fn is_retryable(self) -> bool {
        matches!(self, Self::Transient)
    }
}

/// SQLSTATE 2-character classes representing transient PostgreSQL conditions:
/// - `08`: connection exception
/// - `40`: transaction rollback (deadlock, serialization failure)
/// - `53`: insufficient resources
/// - `57`: operator intervention (admin/crash shutdown, query cancel, starting up)
/// - `58`: system error
pub const TRANSIENT_SQLSTATE_CLASSES: &[&str] = &["08", "40", "53", "57", "58"];

/// Individual SQLSTATE codes classified as transient:
/// - `55P03`: `lock_not_available`
/// - `25006`: `read_only_sql_transaction` (demoted primary during failover)
pub const TRANSIENT_SQLSTATES: &[&str] = &["55P03", "25006"];

/// Classifies a 5-character PostgreSQL SQLSTATE code.
#[must_use]
pub fn classify_sqlstate(code: &str) -> PgErrorClass {
    let trimmed = code.trim();
    if trimmed == "23505" {
        return PgErrorClass::UniqueViolation;
    }
    if TRANSIENT_SQLSTATES.contains(&trimmed) {
        return PgErrorClass::Transient;
    }
    if let Some(class) = trimmed.get(..2)
        && TRANSIENT_SQLSTATE_CLASSES.contains(&class)
    {
        return PgErrorClass::Transient;
    }
    PgErrorClass::DataError
}

/// Classifies a `tokio_postgres::Error`.
///
/// Any error without a server-returned `DbError` (connection drop, EOF, TLS,
/// protocol reset) is classified as [`PgErrorClass::Transient`], matching
/// `DBConnection.ConnectionError` in Elixir.
#[must_use]
pub fn classify_pg_error(err: &tokio_postgres::Error) -> PgErrorClass {
    if let Some(db_err) = err.as_db_error() {
        classify_sqlstate(db_err.code().code())
    } else {
        PgErrorClass::Transient
    }
}
