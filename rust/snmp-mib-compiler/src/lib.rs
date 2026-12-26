//! Compiles MIB modules into the files that ServiceRadar uses to name SNMP OIDs.
//!
//! [`compile`] reads a [`Manifest`] of packs and returns the hot catalog of the
//! `snmp-mib` crate, a detail file with one JSON object per line, and a report of
//! everything that could not be loaded.
//!
//! A crafted MIB file can exhaust the memory or the stack of the process. Run compiles
//! through the `snmp-mib-compile` binary, which sets process limits first. Never link
//! this crate into the BEAM.

mod candidates;
mod chains;
mod closure;
mod compile;
mod detail;
mod errors;
mod library;
mod limits;
mod manifest;
mod names;
mod parsed;
mod report;
mod resolve;

pub mod process;

pub use compile::{Output, compile};
pub use errors::compile_error::{CompileError, CompileErrorKind};
pub use manifest::Manifest;
