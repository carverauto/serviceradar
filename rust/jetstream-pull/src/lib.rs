//! Bind-only JetStream pull consumption, batched acknowledgements, and fenced
//! block leases for `serviceradar-telemetry-writer`.
//!
//! Key invariants (design D4, D11, D13; carried fixes #7812, #7833):
//!
//! - **Bind-only topology**: [`BindOnlyConsumer`] only calls `get_stream` and
//!   `get_consumer`. It never creates, updates, or deletes streams or durables.
//! - **No stranded pull capacity (#7812)**: every pull issued by
//!   [`PullSession`] is tracked by [`PullCapacity`] and settled on server
//!   status, batch completion, byte-budget exhaustion, expiry, missed
//!   heartbeat, or explicit cancellation.
//! - **No terminal ack for transient failure (#7833)**: [`AckBatcher`] exposes
//!   batched `+ACK`, immediate `-NAK`, and capped backoff `-NAK`. Sending
//!   `+TERM` is only possible via [`AckBatcher::term_after_dlq`], which
//!   requires a [`DlqPubAckProof`] obtained from a dead-letter publish ack.
//! - **Planned shutdown hand-back (D11)**: [`PullSession::shutdown_handoff`]
//!   cancels the active pull and sends immediate `-NAK` for every held message.
//! - **Fenced block leases**: [`KvBlockLeaseClient`] manages monotonic fenced
//!   leases in `telemetry_block_leases` with compare-and-set renewal and
//!   planned handoff release.

pub mod ack;
pub mod capacity;
pub mod config;
pub mod consumer;
pub mod lease;

#[cfg(test)]
mod tests;

pub use ack::{
    AckBatcher, AckDisposition, AckHandle, DlqPubAckProof, FlushReport, PlannedAck, QueuedAck,
    plan_flush,
};
pub use capacity::{
    ActivePull, InFlightEntry, InFlightTracker, PullCapacity, PullSettlement, PullSettlementReason,
};
pub use config::{DEFAULT_LEASE_BUCKET, EffectivePull, LeaseConfig, PullConfig};
pub use consumer::{BindOnlyConsumer, ConsumerState, PullSession, PulledMessage};
pub use lease::{
    BLOCK_LEASE_BUCKET, BlockLease, BlockLeaseClient, BlockLeaseRecord, FencingGuard,
    KvBlockLeaseClient, block_lease_key,
};

/// Errors produced by `jetstream-pull`.
#[derive(Debug, thiserror::Error)]
pub enum PullError {
    #[error("invalid configuration: {0}")]
    InvalidConfig(String),

    #[error("failed to bind stream '{stream}': {message}")]
    StreamBind { stream: String, message: String },

    #[error("failed to bind consumer '{consumer}' on stream '{stream}': {message}")]
    ConsumerBind {
        stream: String,
        consumer: String,
        message: String,
    },

    #[error("consumer '{consumer}' on stream '{stream}' was deleted")]
    ConsumerDeleted { stream: String, consumer: String },

    #[error("consumer '{consumer}' on stream '{stream}' is push-based, expected pull")]
    ConsumerPushBased { stream: String, consumer: String },

    #[error("pull request exceeded limits on '{consumer}' (stream '{stream}'): {description}")]
    RequestLimitExceeded {
        stream: String,
        consumer: String,
        description: String,
    },

    #[error("pull request failed: {0}")]
    PullRequest(String),

    #[error("pull protocol error: {0}")]
    PullProtocol(String),

    #[error("subscription error: {0}")]
    Subscribe(String),

    #[error("acknowledgement error: {0}")]
    Ack(String),

    #[error("JetStream message is missing reply subject")]
    MissingReplySubject,

    #[error("next message on '{consumer}' (stream '{stream}') exceeds max pull bytes {max_bytes}")]
    MessageExceedsMaxBytes {
        stream: String,
        consumer: String,
        max_bytes: usize,
    },

    #[error("invalid dead-letter publish proof: {0}")]
    InvalidDlqProof(String),

    #[error("lease for block {block_id} is contended (holder: {holder:?})")]
    LeaseContended {
        block_id: u16,
        holder: Option<String>,
    },

    #[error(
        "lease for block {block_id} is fenced (expected token {expected_token}, observed {observed_token})"
    )]
    LeaseFenced {
        block_id: u16,
        expected_token: u64,
        observed_token: u64,
    },

    #[error("lease bucket error: {0}")]
    LeaseBucket(String),

    #[error("lease codec error: {0}")]
    LeaseCodec(String),

    #[error("lease I/O error: {0}")]
    LeaseIo(String),

    #[error("operation cancelled due to shutdown")]
    Shutdown,
}

/// Crate-wide result alias.
pub type Result<T> = std::result::Result<T, PullError>;
