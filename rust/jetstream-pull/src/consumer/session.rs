//! Active long-poll pull session bound to a single consumer.

use std::collections::VecDeque;
use std::time::{Duration, Instant};

use async_nats::jetstream::Context;
use async_nats::jetstream::consumer::pull::BatchConfig;
use async_nats::jetstream::consumer::{self, AckPolicy, PullConsumer};
use async_nats::{Client, StatusCode, Subject, Subscriber};
use futures::{FutureExt, StreamExt};
use tracing::trace;

mod transport;

use super::PulledMessage;
use crate::ack::{AckBatcher, AckHandle, FlushReport};
use crate::capacity::{
    InFlightTracker, OversizeGate, PullCapacity, PullSettlement, PullSettlementReason,
    settle_delivery,
};
use crate::config::{EffectivePull, PullConfig};
use crate::{PullError, Result};

/// Active long-poll pull session bound to a single consumer.
pub struct PullSession {
    consumer: PullConsumer,
    identity: (std::sync::Arc<str>, std::sync::Arc<str>),
    js: Option<Context>,
    client: Client,
    config: PullConfig,
    ack_policy: AckPolicy,
    ordered_single_worker: bool,
    recover_after: Option<Instant>,
    capacity: PullCapacity,
    in_flight: InFlightTracker,
    inbox_prefix: String,
    pull_seq: u64,
    active_inbox: Option<Subject>,
    subscriber: Option<Subscriber>,
    buffered: VecDeque<PulledMessage>,
    last_settlement: Option<PullSettlement>,
}

const MESSAGE_SIZE_EXCEEDS_MAX_BYTES: &str = "Message Size Exceeds MaxBytes";
const BATCH_COMPLETED: &str = "Batch Completed";

impl PullSession {
    /// Constructs a new session around an already-bound [`PullConsumer`].
    pub fn new(
        consumer: PullConsumer,
        js: Context,
        client: Client,
        config: PullConfig,
        ordered_single_worker: bool,
    ) -> Self {
        let info = consumer.cached_info();
        let recover_after = (ordered_single_worker && info.num_ack_pending > 0).then(|| {
            Instant::now() + transport::recovery_wait(info)
        });
        let capacity = PullCapacity::new(config.max_messages, config.max_bytes);
        let inbox_prefix = client.new_inbox();
        Self {
            ack_policy: info.config.ack_policy,
            identity: (info.stream_name.as_str().into(), info.name.as_str().into()),
            consumer,
            js: Some(js),
            client,
            config,
            ordered_single_worker,
            recover_after,
            capacity,
            in_flight: InFlightTracker::new(),
            inbox_prefix,
            pull_seq: 0,
            active_inbox: None,
            subscriber: None,
            buffered: VecDeque::new(),
            last_settlement: None,
        }
    }

    /// Issues a long-poll pull sized by both internal capacity and the caller's
    /// free buffer budget.
    ///
    /// Returns `Ok(None)` when a pull is already active, no capacity is free,
    /// or a previous pull was refused with `409 Message Size Exceeds MaxBytes`
    /// and the byte budget has not grown since. Returns
    /// [`PullError::MessageExceedsMaxBytes`] when the largest pull this
    /// session may issue is still too small for the pending message.
    pub async fn pull(
        &mut self,
        caller_free_messages: usize,
        caller_free_bytes: usize,
    ) -> Result<Option<EffectivePull>> {
        if self.capacity.has_active_pull() {
            return Ok(None);
        }

        let mut free_messages = self.capacity.free_messages().min(caller_free_messages);
        if let Some(after) = self.recover_after {
            if Instant::now() < after || self.capacity.in_flight_messages() != 0 || !self.buffered.is_empty() {
                return Ok(None);
            }
            let info = self.consumer.info().await.map_err(|e| PullError::PullRequest(e.to_string()))?;
            if info.num_ack_pending == 0 {
                self.recover_after = None;
            } else {
                free_messages = free_messages.min(info.num_ack_pending as usize);
            }
        }
        let info = self.consumer.cached_info();
        let free_bytes = self.capacity.free_bytes().min(caller_free_bytes);

        let Some(effective) = self.config.effective_pull_params(
            free_messages,
            free_bytes,
            info.config.max_batch,
            info.config.max_bytes,
            info.config.max_expires,
        ) else {
            return Ok(None);
        };

        match self
            .capacity
            .oversize_gate(effective.max_bytes, self.achievable_max_bytes())
        {
            OversizeGate::Proceed => {}
            OversizeGate::WaitForCapacity => return Ok(None),
            OversizeGate::Exceeded { max_bytes } => return Err(self.oversize_error(max_bytes)),
        }

        self.ensure_subscriber().await?;
        self.pull_seq = self.pull_seq.wrapping_add(1);
        let inbox = Subject::from(format!("{}.{}", self.inbox_prefix, self.pull_seq));

        let batch_config = BatchConfig {
            batch: effective.batch,
            expires: Some(effective.expires),
            no_wait: false,
            max_bytes: effective.max_bytes,
            idle_heartbeat: effective.idle_heartbeat,
            ..Default::default()
        };

        // Commit pull tracking before sending the pull request so dropping this
        // future mid-request_batch cannot lose track of a live pull.
        self.capacity.begin_pull(
            effective.batch,
            effective.max_bytes,
            effective.expires,
            effective.idle_heartbeat,
            Instant::now(),
        )?;
        self.active_inbox = Some(inbox.clone());

        if let Err(err) = self.consumer.request_batch(batch_config, inbox).await {
            self.active_inbox = None;
            self.capacity
                .settle_active_pull(PullSettlementReason::Cancelled);
            return Err(PullError::PullRequest(err.to_string()));
        }
        trace!(
            stream = %self.stream_name(),
            consumer = %self.consumer_name(),
            batch = effective.batch,
            max_bytes = effective.max_bytes,
            expires = ?effective.expires,
            idle_heartbeat = ?effective.idle_heartbeat,
            "issued long-poll pull request"
        );
        Ok(Some(effective))
    }

    pub fn resume_handoff(&mut self, returned: &crate::lease::ReturnedDeliveries) {
        if self.recover_after.is_some() && returned.covers(self.consumer.cached_info()) {
            self.recover_after = Some(Instant::now());
        }
    }

    /// Clears predecessor recovery state when the same lease fence already
    /// completed recovery (no crashed predecessor exists).
    pub fn clear_recovery(&mut self) {
        self.recover_after = None;
    }

    /// Clamps an in-progress recovery deadline so a same-fence rebind never
    /// restarts or extends the predecessor wait.
    pub fn clamp_recovery_deadline(&mut self, deadline: Instant) {
        if let Some(current) = self.recover_after.as_mut() {
            *current = (*current).min(deadline);
        }
    }

    /// Current recovery wait deadline, if recovery is still active.
    pub fn recovery_deadline(&self) -> Option<Instant> {
        self.recover_after
    }

    pub fn requeue_ordered(&mut self, mut delivery: PulledMessage) {
        let attempt = delivery.retry_attempt();
        let delay = self.config.retry_delay(attempt);
        delivery.local_retries = delivery.local_retries.saturating_add(1);
        self.recover_after = Some(Instant::now() + delay);
        self.buffered.push_front(delivery);
    }

    /// Waits for the next message on the active pull until either a message
    /// arrives or the pull settles (completion, byte budget, status, expiry, or
    /// missed heartbeat).
    pub async fn next_message(&mut self) -> Result<Option<PulledMessage>> {
        self.next_message_inner(None, true).await
    }

    /// Same as [`Self::next_message`], returning `Ok(None)` if `wait` elapses
    /// before a message arrives **without** settling the still-open long-poll
    /// pull.
    pub async fn next_message_timeout(&mut self, wait: Duration) -> Result<Option<PulledMessage>> {
        self.next_message_inner(Some(Instant::now() + wait), true).await
    }

    pub async fn next_with_external_timer(&mut self) -> Result<Option<PulledMessage>> {
        self.next_message_inner(None, false).await
    }

    pub fn next_wake(&self, now: Instant) -> Option<Instant> {
        self.recover_after.filter(|&t| t > now)
            .or_else(|| self.capacity.next_timeout().map(|(t, _)| t))
    }

    pub fn is_recovering(&self) -> bool { self.recover_after.is_some() }

    async fn next_message_inner(
        &mut self,
        caller_deadline: Option<Instant>,
        own_timer: bool,
    ) -> Result<Option<PulledMessage>> {
        loop {
            if self.recover_after.is_some_and(|after| Instant::now() < after) {
                return Ok(None);
            }
            if let Some(buffered) = self.buffered.pop_front() {
                return Ok(Some(buffered));
            }
            if !self.capacity.has_active_pull() {
                self.drain_subscriber_nonblocking();
                return Ok(self.buffered.pop_front());
            }

            // Drain already-queued subscriber frames before evaluating local
            // timeouts so buffered idle heartbeats or messages keep the pull
            // alive instead of falsely settling MissedHeartbeat or Expired.
            let ready_msg = {
                let Some(sub) = self.subscriber.as_mut() else {
                    self.settle_active_pull(PullSettlementReason::Cancelled);
                    return Ok(self.buffered.pop_front());
                };
                sub.next().now_or_never()
            };

            let maybe_msg = if let Some(msg) = ready_msg {
                msg
            } else {
                let now = Instant::now();
                if let Some(settlement) = self.capacity.check_timeout(now) {
                    self.finish_pull_transport(settlement);
                    return Ok(self.buffered.pop_front());
                }

                let Some((pull_timeout_at, timeout_reason)) = self.capacity.next_timeout() else {
                    return Ok(None);
                };
                let (sleep_until, is_caller_wait) = match caller_deadline {
                    Some(cd) if cd < pull_timeout_at => (cd, true),
                    _ => (pull_timeout_at, false),
                };

                let polled = {
                    let Some(sub) = self.subscriber.as_mut() else {
                        self.settle_active_pull(PullSettlementReason::Cancelled);
                        return Ok(self.buffered.pop_front());
                    };
                    if own_timer {
                        tokio::select! {
                            biased;
                            msg = sub.next() => Some(msg),
                            _ = tokio::time::sleep_until(sleep_until.into()) => None,
                        }
                    } else {
                        Some(sub.next().await)
                    }
                };

                match polled {
                    Some(msg) => msg,
                    None => {
                        if is_caller_wait {
                            return Ok(None);
                        }
                        if let Some(settlement) = self.capacity.settle_active_pull(timeout_reason) {
                            self.finish_pull_transport(settlement);
                        }
                        return Ok(self.buffered.pop_front());
                    }
                }
            };

            let Some(raw) = maybe_msg else {
                self.subscriber = None;
                if let Some(settlement) = self
                    .capacity
                    .settle_active_pull(PullSettlementReason::Cancelled)
                {
                    self.finish_pull_transport(settlement);
                }
                return Ok(self.buffered.pop_front());
            };

            let received_at = Instant::now();
            let status = raw.status.unwrap_or(StatusCode::OK);
            // JetStream delivers OK messages with the original stream subject on
            // `raw.subject`, not the pull inbox; only control frames carry the
            // per-pull inbox subject.
            if status != StatusCode::OK && self.active_inbox.as_deref() != Some(raw.subject.as_str()) {
                trace!(
                    stream = %self.stream_name(),
                    consumer = %self.consumer_name(),
                    status = %status,
                    subject = %raw.subject,
                    active_inbox = ?self.active_inbox.as_deref(),
                    "ignoring stale pull control frame for previous inbox"
                );
                continue;
            }
            match status {
                StatusCode::IDLE_HEARTBEAT => {
                    self.capacity.record_heartbeat(received_at);
                    continue;
                }
                StatusCode::TIMEOUT => {
                    if let Some(settlement) = self
                        .capacity
                        .settle_active_pull(PullSettlementReason::ServerTimeout)
                    {
                        self.finish_pull_transport(settlement);
                    }
                    return Ok(self.buffered.pop_front());
                }
                StatusCode::NOT_FOUND => {
                    if let Some(settlement) = self
                        .capacity
                        .settle_active_pull(PullSettlementReason::ServerNoMessages)
                    {
                        self.finish_pull_transport(settlement);
                    }
                    return Ok(self.buffered.pop_front());
                }
                StatusCode::REQUEST_TERMINATED => {
                    let desc = raw.description.unwrap_or_default();
                    if desc == MESSAGE_SIZE_EXCEEDS_MAX_BYTES {
                        return self.handle_oversize();
                    }
                    if desc == BATCH_COMPLETED {
                        let reason = transport::batch_completed_reason(raw.headers.as_ref());
                        if let Some(settlement) = self.capacity.settle_active_pull(reason) {
                            self.finish_pull_transport(settlement);
                        }
                        return Ok(self.buffered.pop_front());
                    }
                    let settlement = self
                        .capacity
                        .settle_active_pull(PullSettlementReason::ServerTerminated(desc.clone()));
                    if let Some(s) = settlement {
                        self.finish_pull_transport(s);
                    }
                    if desc == "Consumer Deleted" {
                        self.drop_subscriber();
                        return Err(PullError::ConsumerDeleted {
                            stream: self.stream_name().to_string(),
                            consumer: self.consumer_name().to_string(),
                        });
                    }
                    if desc == "Consumer is push based" {
                        self.drop_subscriber();
                        return Err(PullError::ConsumerPushBased {
                            stream: self.stream_name().to_string(),
                            consumer: self.consumer_name().to_string(),
                        });
                    }
                    if desc.starts_with("Exceeded MaxRequest") {
                        return Err(PullError::RequestLimitExceeded {
                            stream: self.stream_name().to_string(),
                            consumer: self.consumer_name().to_string(),
                            description: desc,
                        });
                    }
                    return Ok(self.buffered.pop_front());
                }
                StatusCode::OK => {
                    let (pulled, settlement) = self.accept_message(raw, received_at)?;
                    if let Some(settlement) = settlement {
                        self.finish_pull_transport(settlement);
                    }
                    // JetStream delivers ready redeliveries before fresh messages.
                    // Once recover_after has elapsed, a fresh delivery proves all
                    // ready predecessor redeliveries have drained even if unrelated
                    // messages remain in ack_pending (e.g. long backoff).
                    if pulled.handle.delivered == 1
                        && self
                            .recover_after
                            .is_some_and(|after| received_at >= after)
                    {
                        self.recover_after = None;
                    }
                    return Ok(Some(pulled));
                }
                status => {
                    let desc = raw.description.unwrap_or_default();
                    if let Some(settlement) =
                        self.capacity
                            .settle_active_pull(PullSettlementReason::ServerTerminated(format!(
                                "{status} {desc}"
                            )))
                    {
                        self.finish_pull_transport(settlement);
                    }
                    return Err(PullError::PullProtocol(format!(
                        "unexpected JetStream pull status {status}: {desc}"
                    )));
                }
            }
        }
    }

    /// Explicitly settles any open pull request and releases all unconsumed
    /// capacity immediately (#7812).
    pub fn settle_active_pull(&mut self, reason: PullSettlementReason) -> Option<PullSettlement> {
        let settlement = self.capacity.settle_active_pull(reason)?;
        self.finish_pull_transport(settlement.clone());
        Some(settlement)
    }

    /// Marks a previously pulled message as settled, removing it from
    /// [`InFlightTracker`] and freeing its in-flight capacity.
    ///
    /// Idempotent: settling a delivery that is not tracked (already settled,
    /// or never pulled by this session) releases nothing.
    pub fn mark_settled(&mut self, handle: &AckHandle) {
        settle_delivery(
            &mut self.in_flight,
            &mut self.capacity,
            handle.consumer_sequence,
        );
    }

    /// Sends `+WPI` progress heartbeats in one pipelined flush for all held
    /// messages whose last progress heartbeat is older than
    /// `config.in_progress_interval`.
    ///
    /// A delivery's progress timestamp only advances after the flush
    /// succeeds, so a failed flush leaves it due on the next call.
    pub async fn send_due_heartbeats(&mut self, deadline: Instant) -> Result<usize> {
        let now = Instant::now();
        let due = self
            .in_flight
            .due_heartbeats(now, self.progress_interval());
        if due.is_empty() {
            return Ok(0);
        }
        let mut batcher = self.create_ack_batcher();
        let count = due.len();
        let mut sent = Vec::with_capacity(count);
        for (reply, stream_seq, consumer_seq) in due {
            sent.push(consumer_seq);
            batcher.queue_progress(reply, stream_seq, consumer_seq);
        }
        flush_progress(deadline, batcher.flush()).await?;
        self.in_flight.mark_progress_sent(sent, now);
        Ok(count)
    }

    /// Creates an [`AckBatcher`] configured for this session's ack policy and
    /// ownership mode.
    pub fn create_ack_batcher(&self) -> AckBatcher {
        AckBatcher::new(
            self.client.clone(),
            self.ack_policy,
            self.ordered_single_worker,
        )
    }

    /// Non-blockingly buffers any `StatusCode::OK` messages already queued on
    /// the persistent subscriber while no pull is active, without changing
    /// [`Self::last_settlement`].
    pub fn drain_ready(&mut self) {
        if !self.capacity.has_active_pull() {
            self.drain_subscriber_nonblocking();
        }
    }

    pub fn drain_buffered_handles(&mut self, handles: &mut Vec<AckHandle>) {
        if self
            .settle_active_pull(PullSettlementReason::Cancelled)
            .is_none()
        {
            self.drain_subscriber_nonblocking();
        }
        self.drop_subscriber();
        handles.extend(self.buffered.drain(..).map(|pulled| pulled.handle));
    }

    /// Planned shutdown hand-back (design D11):
    /// 1. Cancels any active pull request so no further messages arrive.
    /// 2. Collects every delivery already received but not yet returned by
    ///    [`Self::next_message`], so none is silently dropped.
    /// 3. Removes all of them, plus `held_handles`, from in-flight tracking.
    /// 4. Sends immediate `-NAK` (`AckKind::Nak(None)`) for every one of them
    ///    in one pipelined flush so another replica receives them right away.
    pub async fn shutdown_handoff(&mut self, held_handles: Vec<AckHandle>) -> Result<(FlushReport, crate::lease::ReturnedDeliveries)> {
        let mut handles = held_handles;
        self.drain_buffered_handles(&mut handles);
        let mut returned = crate::lease::ReturnedDeliveries::default();
        handles.sort_unstable_by_key(|h| h.stream_sequence);
        for handle in &handles {
            returned.record(handle);
            self.mark_settled(handle);
        }
        let mut batcher = self.create_ack_batcher();
        Ok((batcher.nack_all_immediate(handles).await?, returned))
    }

    pub fn update_pull_config(&mut self, config: PullConfig) {
        self.capacity.set_limits(config.max_messages, config.max_bytes);
        self.config = config;
    }

    /// Read-only access to pull capacity accounting.
    pub fn buffered_usage(&self) -> (usize, usize) {
        (self.buffered.len(), self.buffered.iter().map(|p| p.byte_len).sum())
    }

    pub fn capacity(&self) -> &PullCapacity {
        &self.capacity
    }

    /// Read-only access to tracked in-flight messages.
    pub fn in_flight(&self) -> &InFlightTracker {
        &self.in_flight
    }

    /// Details of the most recently settled pull, if any.
    pub fn last_settlement(&self) -> Option<&PullSettlement> {
        self.last_settlement.as_ref()
    }

    /// Consumer ack policy.
    pub fn ack_policy(&self) -> AckPolicy {
        self.ack_policy
    }

    /// Stream name.
    pub fn stream_name(&self) -> &str {
        &self.consumer.cached_info().stream_name
    }

    /// Consumer/durable name.
    pub fn consumer_name(&self) -> &str {
        &self.consumer.cached_info().name
    }

    /// Cached consumer metadata.
    pub fn consumer_info(&self) -> &consumer::Info {
        self.consumer.cached_info()
    }

    /// Pull configuration.
    pub fn config(&self) -> &PullConfig {
        &self.config
    }
}

async fn flush_progress(deadline: Instant, flush: impl std::future::Future<Output = Result<FlushReport>>) -> Result<FlushReport> {
    tokio::time::timeout_at(deadline.into(), flush).await
        .map_err(|_| PullError::Ack("progress deadline exceeded".into()))?
}

#[tokio::test]
async fn stalled_progress_cannot_consume_the_handback_interval() {
    let deadline = Instant::now() + Duration::from_millis(10);
    let flush = flush_progress(deadline, std::future::pending());
    assert!(matches!(tokio::time::timeout(Duration::from_secs(1), flush).await, Ok(Err(PullError::Ack(_)))));
}
