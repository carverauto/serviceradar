//! Pipelined acknowledgement batcher owned by a single worker.

use std::time::Duration;

use async_nats::Subject;
use async_nats::jetstream::AckKind;
use async_nats::jetstream::consumer::AckPolicy;
use tracing::{debug, info};

use super::{AckHandle, AckLedger, DlqPubAckProof, FlushReport, PlannedAck, QueuedAck};
use crate::config::PullConfig;
use crate::{PullError, Result};

/// Pipelined acknowledgement batcher owned by a single worker.
pub struct AckBatcher {
    client: async_nats::Client,
    ledger: AckLedger,
}

impl AckBatcher {
    /// Creates a new batcher bound to the given NATS client and consumer ack policy.
    pub fn new(client: async_nats::Client, policy: AckPolicy, ordered_single_worker: bool) -> Self {
        Self {
            client,
            ledger: AckLedger::new(policy, ordered_single_worker),
        }
    }

    /// Returns the consumer ack policy used by this batcher.
    pub fn policy(&self) -> AckPolicy {
        self.ledger.policy()
    }

    /// Returns whether cumulative `+ACK` collapsing is enabled.
    pub fn ordered_single_worker(&self) -> bool {
        self.ledger.ordered_single_worker()
    }

    /// Returns the total number of queued, unflushed acknowledgements.
    pub fn pending_len(&self) -> usize {
        self.ledger.pending_len()
    }

    /// Stream sequences on an [`AckPolicy::All`] consumer that were sent
    /// `-NAK` or `+WPI` and have not since been acknowledged or terminated.
    /// No cumulative `+ACK` is emitted at or past the lowest of them.
    pub fn unsettled_stream_sequences(&self) -> Vec<u64> {
        self.ledger.unsettled().collect()
    }

    /// Returns `true` if no acknowledgements are queued.
    pub fn is_empty(&self) -> bool {
        self.pending_len() == 0
    }

    /// Queues a positive `+ACK` for batched flush.
    pub fn queue_ack(&mut self, handle: AckHandle) {
        self.ledger.push(PlannedAck {
            reply: handle.reply,
            stream_sequence: handle.stream_sequence,
            consumer_sequence: handle.consumer_sequence,
            kind: QueuedAck::Ack,
        });
    }

    /// Queues a batch of positive `+ACK`s.
    pub fn queue_acks(&mut self, handles: impl IntoIterator<Item = AckHandle>) {
        for handle in handles {
            self.queue_ack(handle);
        }
    }

    /// Queues an immediate `-NAK` (`AckKind::Nak(None)`).
    ///
    /// Used for planned shutdown hand-back (D11) and immediate-retry streams
    /// such as exposure snapshots (#7833).
    pub fn queue_immediate_nak(&mut self, handle: AckHandle) {
        self.ledger.push(PlannedAck {
            reply: handle.reply,
            stream_sequence: handle.stream_sequence,
            consumer_sequence: handle.consumer_sequence,
            kind: QueuedAck::ImmediateNak,
        });
    }

    /// Queues a delayed `-NAK` (`AckKind::Nak(Some(delay))`) for transient store
    /// failures. Never sends `+TERM` (#7833).
    pub fn queue_backoff_nak(&mut self, handle: AckHandle, delay: Duration) {
        let kind = if delay.is_zero() {
            QueuedAck::ImmediateNak
        } else {
            QueuedAck::DelayedNak(delay)
        };
        self.ledger.push(PlannedAck {
            reply: handle.reply,
            stream_sequence: handle.stream_sequence,
            consumer_sequence: handle.consumer_sequence,
            kind,
        });
    }

    /// Queues a `-NAK` using [`PullConfig::retry_delay`] for this handle's
    /// delivery attempt count.
    ///
    /// If `config.immediate_retry` is `true`, queues an immediate `-NAK`.
    /// Never sends `+TERM` (#7833).
    pub fn queue_backoff_nak_for_attempt(
        &mut self,
        handle: AckHandle,
        config: &PullConfig,
    ) -> Duration {
        let delay = config.retry_delay(handle.retry_attempt());
        self.queue_backoff_nak(handle, delay);
        delay
    }

    /// Queues an in-progress `+WPI` heartbeat to extend `ack_wait`.
    pub fn queue_progress(&mut self, reply: Subject, stream_sequence: u64, consumer_sequence: u64) {
        self.ledger.push(PlannedAck {
            reply,
            stream_sequence,
            consumer_sequence,
            kind: QueuedAck::Progress,
        });
    }

    /// Flushes all queued acknowledgements in one pipelined write followed by a
    /// single `client.flush()`.
    pub async fn flush(&mut self) -> Result<FlushReport> {
        self.flush_with_in_flight(None).await
    }

    /// Same as [`Self::flush`], passing the lowest still-in-flight **stream**
    /// sequence so cumulative `+ACK` on [`AckPolicy::All`] never acknowledges
    /// a message that is still held.
    pub async fn flush_with_in_flight(
        &mut self,
        lowest_unacked_stream_sequence: Option<u64>,
    ) -> Result<FlushReport> {
        if self.ledger.pending_len() == 0 {
            return Ok(FlushReport::default());
        }

        let (to_emit, acks_collapsed) = self.ledger.take_plan(lowest_unacked_stream_sequence);

        let mut report = FlushReport {
            acks_collapsed,
            ..FlushReport::default()
        };

        for item in to_emit {
            match &item.kind {
                QueuedAck::Ack => report.acks_sent += 1,
                QueuedAck::ImmediateNak | QueuedAck::DelayedNak(_) => report.naks_sent += 1,
                QueuedAck::Progress => report.progress_sent += 1,
            }
            let payload = item.kind.into_wire_bytes();
            debug!(
                stream_sequence = item.stream_sequence,
                consumer_sequence = item.consumer_sequence,
                "publishing queued jetstream ack frame"
            );
            self.client
                .publish(item.reply, payload)
                .await
                .map_err(|err| PullError::Ack(format!("publish ack frame failed: {err}")))?;
            report.wire_writes += 1;
        }

        if report.wire_writes > 0 {
            self.client
                .flush()
                .await
                .map_err(|err| PullError::Ack(format!("flush ack frames failed: {err}")))?;
        }

        Ok(report)
    }

    /// Hands back all provided held messages immediately with `-NAK` in one
    /// pipelined flush (planned shutdown hand-back, D11).
    pub async fn nack_all_immediate(
        &mut self,
        handles: impl IntoIterator<Item = AckHandle>,
    ) -> Result<FlushReport> {
        for handle in handles {
            self.queue_immediate_nak(handle);
        }
        self.flush().await
    }

    /// Terminates a source message with `+TERM` **only** after a dead-letter
    /// copy has been confirmed with a [`DlqPubAckProof`].
    ///
    /// Flushes immediately so the audit trail and terminal ack stay coupled.
    ///
    /// Returns [`PullError::InvalidDlqProof`] without sending anything when
    /// the proof names the source message's own stream: a publish ack from
    /// the source stream does not prove a dead-letter copy exists.
    pub async fn term_after_dlq(&mut self, handle: AckHandle, proof: DlqPubAckProof) -> Result<()> {
        proof.verify_for(&handle)?;
        info!(
            stream = %handle.stream,
            consumer = %handle.consumer,
            stream_sequence = handle.stream_sequence,
            consumer_sequence = handle.consumer_sequence,
            delivered = handle.delivered,
            dlq_stream = %proof.stream(),
            dlq_sequence = proof.sequence(),
            "terminating source message after confirmed DLQ publish"
        );
        self.client
            .publish(handle.reply, AckKind::Term.into())
            .await
            .map_err(|err| PullError::Ack(format!("publish +TERM failed: {err}")))?;
        self.client
            .flush()
            .await
            .map_err(|err| PullError::Ack(format!("flush +TERM failed: {err}")))?;
        self.ledger.record_terminated(handle.stream_sequence);
        Ok(())
    }

    /// Sends a single immediate `-NAK` and flushes.
    pub async fn send_immediate_nak(&mut self, handle: AckHandle) -> Result<()> {
        self.ledger.record_sent_nak(handle.stream_sequence);
        self.client
            .publish(handle.reply, AckKind::Nak(None).into())
            .await
            .map_err(|err| PullError::Ack(format!("publish -NAK failed: {err}")))?;
        self.client
            .flush()
            .await
            .map_err(|err| PullError::Ack(format!("flush -NAK failed: {err}")))?;
        Ok(())
    }

    /// Sends a single delayed `-NAK` and flushes. Never sends `+TERM` (#7833).
    pub async fn send_backoff_nak(&mut self, handle: AckHandle, delay: Duration) -> Result<()> {
        self.ledger.record_sent_nak(handle.stream_sequence);
        let kind = if delay.is_zero() {
            AckKind::Nak(None)
        } else {
            AckKind::Nak(Some(delay))
        };
        self.client
            .publish(handle.reply, kind.into())
            .await
            .map_err(|err| PullError::Ack(format!("publish delayed -NAK failed: {err}")))?;
        self.client
            .flush()
            .await
            .map_err(|err| PullError::Ack(format!("flush delayed -NAK failed: {err}")))?;
        Ok(())
    }
}
