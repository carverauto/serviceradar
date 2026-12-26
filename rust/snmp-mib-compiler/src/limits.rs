//! What a compile accepts. Published collections stay far below these values; they stop
//! input that was made to exhaust the compiler.

pub(crate) const MAX_LIST_BYTES: u64 = 64 * 1024 * 1024;
pub(crate) const MAX_FILE_BYTES: u64 = 64 * 1024 * 1024;
pub(crate) const MAX_MODULES: usize = 50_000;
/// Definitions in one module that repeat a name or an OID of the same module.
pub(crate) const MAX_REPEATED: usize = 1_000;
/// A name in the text that the compiler reads, which leaves out EXPORTS lists and MACRO
/// bodies. SMIv2 allows 64 letters. A conflict names the winner for every name that lost,
/// so one long name could fill the report.
pub(crate) const MAX_NAME_BYTES: usize = 255;
