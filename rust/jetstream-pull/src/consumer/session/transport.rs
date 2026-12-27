//! Pull transport helpers: delivery acceptance, buffered-delivery draining,
//! and `409 Message Size Exceeds MaxBytes` handling.

use std::time::{Duration, Instant};

use async_nats::jetstream::Message;
use async_nats::{StatusCode, Subscriber};
use futures::{FutureExt, StreamExt};
use tracing::{trace, warn};

use super::PullSession;
use crate::ack::AckHandle;
use crate::capacity::{PullSettlement, PullSettlementReason};
use crate::consumer::PulledMessage;
use crate::{PullError, Result};

pub(super) fn recovery_wait(info: &async_nats::jetstream::consumer::Info) -> Duration {
    let schedule = &info.config.backoff;
    let step = if info.num_redelivered == 0 {
        schedule.first()
    } else {
        schedule.last()
    };
    step.copied().unwrap_or(info.config.ack_wait)
}

impl PullSession {
    pub fn progress_interval(&self) -> Duration {
        let broker = &self.consumer.cached_info().config;
        broker.backoff.first().into_iter().copied()
            .chain([broker.ack_wait])
            .filter(|wait| !wait.is_zero())
            .map(|wait| wait / 2)
            .fold(self.config.in_progress_interval, Duration::min)
    }

    pub fn next_heartbeat(&self) -> Option<Instant> {
        if self.in_flight.is_empty() {
            return None;
        }
        self.in_flight.next_heartbeat(self.progress_interval())
    }

    pub(super) fn accept_message(
        &mut self,
        raw: async_nats::Message,
        received_at: Instant,
    ) -> Result<(PulledMessage, Option<PullSettlement>)> {
        let byte_len = raw.length;
        let js_msg = Message {
            message: raw,
            context: self.js.take().expect("session context"),
        };
        let parsed = AckHandle::from_message(
            &js_msg, self.ack_policy, &self.identity.0, &self.identity.1,
        );
        self.js = Some(js_msg.context);
        let (handle, pending) = parsed?;
        self.in_flight.insert(&handle, received_at);
        let settlement = self.capacity.record_message(byte_len, received_at);
        Ok((
            PulledMessage {
                local_retries: 0,
                message: js_msg.message,
                pending,
                handle,
                byte_len,
            },
            settlement,
        ))
    }

    fn drain_subscriber(&mut self, subscriber: &mut Subscriber) {
        while let Some(Some(raw)) = subscriber.next().now_or_never() {
            if raw.status.unwrap_or(StatusCode::OK) != StatusCode::OK {
                continue;
            }
            match self.accept_message(raw, Instant::now()) {
                Ok((pulled, _)) => self.buffered.push_back(pulled),
                Err(err) => warn!(
                    stream = %self.stream_name(),
                    consumer = %self.consumer_name(),
                    error = %err,
                    "dropping buffered pull delivery without a usable ack subject"
                ),
            }
        }
    }

    pub(super) fn handle_oversize(&mut self) -> Result<Option<PulledMessage>> {
        let settlement = self
            .capacity
            .settle_active_pull(PullSettlementReason::MessageSizeExceedsMaxBytes);
        let Some(settlement) = settlement else {
            return Ok(None);
        };
        if settlement.received_messages > 0 {
            self.finish_pull_transport(PullSettlement {
                reason: PullSettlementReason::ByteBudgetExhausted,
                ..settlement
            });
            return Ok(self.buffered.pop_front());
        }
        let requested = settlement.requested_bytes;
        self.finish_pull_transport(settlement);
        self.capacity.record_oversize(requested);
        let achievable = self.achievable_max_bytes();
        if achievable <= requested && self.buffered.is_empty() {
            return Err(self.oversize_error(achievable));
        }
        Ok(self.buffered.pop_front())
    }

    pub(super) fn achievable_max_bytes(&self) -> usize {
        let limit = self.consumer.cached_info().config.max_bytes;
        match usize::try_from(limit) {
            Ok(limit) if limit > 0 => self.config.max_bytes.min(limit),
            _ => self.config.max_bytes,
        }
    }

    pub(super) fn oversize_error(&self, max_bytes: usize) -> PullError {
        PullError::MessageExceedsMaxBytes {
            stream: self.stream_name().to_string(),
            consumer: self.consumer_name().to_string(),
            max_bytes,
        }
    }

    pub(super) fn finish_pull_transport(&mut self, settlement: PullSettlement) {
        trace!(
            stream = %self.stream_name(),
            consumer = %self.consumer_name(),
            reason = ?settlement.reason,
            requested = settlement.requested_messages,
            received = settlement.received_messages,
            released = settlement.released_messages,
            released_bytes = settlement.released_bytes,
            "settled pull request"
        );
        if let Some(mut subscriber) = self.subscriber.take() {
            self.drain_subscriber(&mut subscriber);
        }
        self.inbox = None;
        self.last_settlement = Some(settlement);
    }
}
