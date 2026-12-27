//! The compiled SNMP name catalog.
//!
//! The compiler (`rust/snmp-mib-compiler`) turns [`Definition`]s into one file with
//! [`write_catalog`]. Readers load that file with [`Catalog::open`] or
//! [`Catalog::from_bytes`], which check the whole file before it can be used, and
//! then look up numeric OIDs without allocating.
//!
//! The file is little endian and only opens on little-endian hosts, which covers
//! every platform ServiceRadar ships for. See `format.rs` for the layout.

mod catalog;
mod definition;
mod entry;
mod errors;
mod format;
mod key;
mod kind;
mod severity;
mod validate;
mod writer;

pub use catalog::Catalog;
pub use definition::Definition;
pub use entry::{Entry, Enumeration, ObjectRef};
pub use errors::catalog_error::{CatalogError, CatalogErrorKind};
pub use key::MAX_OID_LEN;
pub use kind::Kind;
pub use severity::Severity;
pub use writer::write_catalog;
