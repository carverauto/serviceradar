//! Acknowledgement handles, DLQ-gated termination proof, and batched flushing.
//!
//! Safety guarantees:
//! - [`AckHandle`] is move-only (not `Clone`), preventing accidental double
//!   acknowledgements of the same delivery.
//! - [`AckDisposition`] does **not** have a `Term` variant. The only way to
//!   emit `+TERM` is [`AckBatcher::term_after_dlq`], which requires a
//!   [`DlqPubAckProof`] constructed from a confirmed dead-letter `PublishAck`
//!   (design D13, carried fix #7833).
//! - On [`AckPolicy::All`] every `+ACK` is cumulative by stream sequence, so
//!   [`plan_flush`] never emits a `+ACK` at or past a stream sequence that is
//!   still in flight, in progress, or negatively acknowledged and not yet
//!   acknowledged or terminated. With a single ordered worker it also
//!   collapses the eligible prefix into one cumulative `+ACK`.

mod batcher;
mod ledger;

use std::sync::Arc;
use std::time::Duration;

use async_nats::Subject;
use async_nats::jetstream::consumer::AckPolicy;
use async_nats::jetstream::publish::PublishAck;
use async_nats::jetstream::{AckKind, Message};
use bytes::Bytes;

pub use self::batcher::AckBatcher;
pub(crate) use self::ledger::AckLedger;
pub use self::ledger::plan_flush;
use crate::{PullError, Result};

/// Proof that a copy of a source message has been persisted to a dead-letter
/// stream and confirmed with a JetStream `PublishAck`.
///
/// The fields are private so callers cannot synthesize `+TERM` without passing
/// a dead-letter publish acknowledgement.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DlqPubAckProof {
    stream: String,
    sequence: u64,
}

impl DlqPubAckProof {
    /// Builds a proof directly from a JetStream dead-letter [`PublishAck`].
    ///
    /// Returns [`PullError::InvalidDlqProof`] if the acknowledgement names no
    /// stream or carries a zero sequence.
    pub fn from_jetstream_ack(ack: &PublishAck) -> Result<Self> {
        if ack.stream.is_empty() {
            return Err(PullError::InvalidDlqProof(
                "DLQ publish ack stream name must not be empty".to_string(),
            ));
        }
        if ack.sequence == 0 {
            return Err(PullError::InvalidDlqProof(
                "DLQ publish ack sequence must be greater than zero".to_string(),
            ));
        }
        Ok(Self {
            stream: ack.stream.clone(),
            sequence: ack.sequence,
        })
    }

    pub(crate) fn verify_for(&self, handle: &AckHandle) -> Result<()> {
        if self.stream == handle.stream.as_ref() {
            return Err(PullError::InvalidDlqProof(format!(
                "DLQ proof stream '{}' is the source stream of the terminated message",
                self.stream
            )));
        }
        Ok(())
    }

    /// Name of the dead-letter stream that accepted the message.
    pub fn stream(&self) -> &str {
        &self.stream
    }

    /// Sequence assigned in the dead-letter stream.
    pub fn sequence(&self) -> u64 {
        self.sequence
    }
}

/// Non-terminal acknowledgement dispositions permitted on normal paths.
///
/// `+TERM` is intentionally absent; use [`AckBatcher::term_after_dlq`] with a
/// [`DlqPubAckProof`] after persisting the record to a dead-letter stream.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AckDisposition {
    /// `+ACK` — message was durably processed.
    Ack,
    /// `-NAK` — immediate redelivery (planned shutdown hand-back, D11, or
    /// immediate-retry streams such as exposure snapshots, #7833).
    ImmediateNak,
    /// `-NAK {"delay":<nanos>}` — delayed redelivery for transient failures.
    DelayedNak(Duration),
    /// `+WPI` — extend `ack_wait` while work or a store outage is ongoing.
    Progress,
}

impl AckDisposition {
    /// Converts this disposition into its wire [`AckKind`].
    pub fn into_ack_kind(self) -> AckKind {
        match self {
            Self::Ack => AckKind::Ack,
            Self::ImmediateNak => AckKind::Nak(None),
            Self::DelayedNak(delay) if delay.is_zero() => AckKind::Nak(None),
            Self::DelayedNak(delay) => AckKind::Nak(Some(delay)),
            Self::Progress => AckKind::Progress,
        }
    }
}

/// An internal queued acknowledgement entry including metadata needed for
/// cumulative `+ACK` planning and audit logging.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum QueuedAck {
    Ack,
    ImmediateNak,
    DelayedNak(Duration),
    Progress,
}

impl QueuedAck {
    /// Encodes this queued acknowledgement into wire bytes.
    pub fn into_wire_bytes(self) -> Bytes {
        match self {
            Self::Ack => AckKind::Ack.into(),
            Self::ImmediateNak => AckKind::Nak(None).into(),
            Self::DelayedNak(delay) if delay.is_zero() => AckKind::Nak(None).into(),
            Self::DelayedNak(delay) => AckKind::Nak(Some(delay)).into(),
            Self::Progress => AckKind::Progress.into(),
        }
    }
}

/// Move-only handle carrying the reply subject and delivery metadata for a
/// single pulled JetStream message.
#[derive(Debug, PartialEq, Eq)]
pub struct AckHandle {
    pub reply: Subject,
    pub stream: Arc<str>,
    pub consumer: Arc<str>,
    pub binding_idx: Option<usize>,
    pub stream_sequence: u64,
    pub consumer_sequence: u64,
    pub delivered: i64,
    pub byte_len: usize,
    pub ack_policy: AckPolicy,
}

impl AckHandle {
    /// Extracts an [`AckHandle`] from a delivered JetStream [`Message`].
    pub fn from_message(
        msg: &Message,
        ack_policy: AckPolicy,
        stream: &Arc<str>,
        consumer: &Arc<str>,
    ) -> Result<(Self, u64)> {
        let reply = msg.reply.clone().ok_or(PullError::MissingReplySubject)?;
        let info = msg.info().map_err(|err| {
            PullError::PullProtocol(format!("failed to parse ack subject: {err}"))
        })?;
        if info.stream != stream.as_ref() || info.consumer != consumer.as_ref() {
            return Err(PullError::PullProtocol("delivery does not match bound consumer".into()));
        }
        Ok((Self {
            reply,
            stream: stream.clone(),
            consumer: consumer.clone(),
            binding_idx: None,
            stream_sequence: info.stream_sequence,
            consumer_sequence: info.consumer_sequence,
            delivered: info.delivered,
            byte_len: msg.message.length,
            ack_policy,
        }, info.pending))
    }

    pub fn planned_ack(&self) -> PlannedAck {
        PlannedAck {
            reply: self.reply.clone(),
            stream_sequence: self.stream_sequence,
            consumer_sequence: self.consumer_sequence,
            kind: QueuedAck::Ack,
        }
    }

    /// Zero-based transient retry attempt index derived from JetStream's
    /// 1-based `delivered` count.
    pub fn retry_attempt(&self) -> u32 {
        let zero_based = self.delivered.saturating_sub(1).max(0);
        u32::try_from(zero_based).unwrap_or(u32::MAX)
    }

    /// Creates a handle explicitly from parts (useful for unit tests and
    /// decoupled worker queues).
    #[allow(clippy::too_many_arguments)]
    pub fn from_parts(
        reply: Subject,
        stream: impl Into<Arc<str>>,
        consumer: impl Into<Arc<str>>,
        stream_sequence: u64,
        consumer_sequence: u64,
        delivered: i64,
        byte_len: usize,
        ack_policy: AckPolicy,
    ) -> Self {
        Self {
            reply,
            stream: stream.into(),
            consumer: consumer.into(),
            binding_idx: None,
            stream_sequence,
            consumer_sequence,
            delivered,
            byte_len,
            ack_policy,
        }
    }
}

/// One wire acknowledgement planned by [`plan_flush`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlannedAck {
    pub reply: Subject,
    pub stream_sequence: u64,
    pub consumer_sequence: u64,
    pub kind: QueuedAck,
}

/// Summary returned by [`AckBatcher::flush`] and [`AckBatcher::nack_all_immediate`].
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct FlushReport {
    pub acks_sent: usize,
    pub acks_collapsed: usize,
    pub naks_sent: usize,
    pub progress_sent: usize,
    pub terms_sent: usize,
    pub wire_writes: usize,
}
