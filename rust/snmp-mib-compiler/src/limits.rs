//! What a compile accepts. Published collections stay far below these values; they stop
//! input that was made to exhaust the compiler.

pub(crate) const MAX_LIST_BYTES: u64 = 64 * 1024 * 1024;
pub(crate) const MAX_FILE_BYTES: u64 = 64 * 1024 * 1024;
pub(crate) const MAX_MODULES: usize = 50_000;
/// Modules that import from each other in a row, or that pass one symbol on.
pub(crate) const MAX_IMPORT_CHAIN: usize = 256;
/// Types that are defined by another type in a row.
pub(crate) const MAX_TYPE_CHAIN: usize = 64;
/// Definitions in one module that repeat a name or an OID of the same module.
pub(crate) const MAX_REPEATED: usize = 1_000;
