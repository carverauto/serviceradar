//! PostgreSQL binary COPY client for `serviceradar-telemetry-writer`.
//!
//! Design reference: `openspec/changes/add-rust-telemetry-writer/design.md` (D5, D13)
//! and `carried-fixes.md` (#7833).

pub mod classify;
pub mod copy;
pub mod encoder;

#[cfg(test)]
mod tests;

pub use classify::{
    PgErrorClass, TRANSIENT_SQLSTATE_CLASSES, TRANSIENT_SQLSTATES, classify_pg_error,
    classify_sqlstate,
};
pub use copy::{
    CnpgCopyClient, ColumnSpec, ConflictClause, CopyError, CopyMode, CopyOutcome, PgColumnType,
    TableCopySpec, quote_ident,
};
pub use encoder::{
    EncodeError, PG_BINARY_COPY_HEADER, PG_BINARY_COPY_TRAILER, PG_EPOCH_UNIX_MICROS,
    PgBinaryCopyEncoder,
};
