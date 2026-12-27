//! StarRocks Stream Load client for `serviceradar-telemetry-writer`.
//!
//! Design reference: `openspec/changes/add-rust-telemetry-writer/design.md` (D5, D13)
//! and `carried-fixes.md` (#7833).

pub mod admission;
pub mod body;
pub mod classify;
pub mod client;
mod http_conn;

#[cfg(test)]
mod tests;

pub use admission::{AdaptiveAdmission, AdmissionConfig};
pub use body::{LoadBody, LoadBodyBuilder, LoadFormat, deterministic_label};
pub use classify::{
    AdmissionError, LoadErrorClass, OVERLOAD_FAIL_MESSAGES, TRANSPORT_FAIL_MESSAGES,
    classify_admission_error, classify_http_status, classify_load_status, classify_transport_error,
    is_overload_message, is_transport_message,
};
pub use client::{
    LoadError, LoadOptions, LoadOutcome, LoadState, StreamLoadClient, StreamLoadConfig,
    StreamLoadResponse,
};
