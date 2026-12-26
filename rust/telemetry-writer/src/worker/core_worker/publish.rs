// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Non-blocking bounded JetStream publication scheduler for candidates
//! (inline and post-commit deferred), state inputs, and republishes.
//!
//! Replaces synchronous infinite retry loops so a full or missing destination
//! stream never blocks lease renewal, progress heartbeats, other table flushes,
//! or pulls (design D2, D6, D13; R15, R23, R24).

mod queue;
#[cfg(test)]
mod tests;

use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

use async_nats::HeaderMap;
use async_nats::jetstream::context::PublishErrorKind;
use async_nats::jetstream::publish::PublishAck;
use bytes::Bytes;
use jetstream_pull::AckBatcher;
use serviceradar_telemetry_proto::{StateFamily, state_input_subject};
use tracing::{debug, warn};

pub(super) use self::queue::{
    PendingPublish, PendingPublishQueue, PubKind, candidate_to_pending, msg_id_headers,
};
use super::ingest::clone_handle;
use super::{CoreWorker, Io};
use crate::worker::nats::prost_encode_bytes;

pub(super) const INITIAL_PUBLISH_BACKOFF: Duration = Duration::from_millis(100);
pub(super) const PUBLISH_ATTEMPT_TIMEOUT: Duration = Duration::from_secs(2);
pub(super) const DEFAULT_MAX_IN_FLIGHT_PUBS: usize = 32;
pub(super) const DEFAULT_MAX_PENDING_PUBS: usize = 4_096;
pub(super) const DEFAULT_MAX_PUBLISH_ATTEMPTS: u32 = 32;

/// Outcome of a single bounded JetStream publish attempt.
pub(super) enum PublishAttempt {
    Acked(PublishAck),
    NoStream,
    Failed(String),
    TimedOut,
}

/// Performs exactly one JetStream publish attempt bounded by `timeout` (and
/// optional `deadline`). Never sleeps or loops indefinitely.
pub(super) async fn publish_once_with_timeout(
    js: &async_nats::jetstream::Context,
    subject: String,
    headers: HeaderMap,
    payload: Bytes,
    timeout: Duration,
    deadline: Option<Instant>,
) -> PublishAttempt {
    let remaining = match deadline {
        Some(d) => {
            let r = d.saturating_duration_since(Instant::now());
            if r.is_zero() {
                return PublishAttempt::TimedOut;
            }
            r.min(timeout)
        }
        None => timeout,
    };
    let fut = async {
        match js.publish_with_headers(subject, headers, payload).await {
            Ok(ack_fut) => ack_fut.await,
            Err(err) => Err(err),
        }
    };
    match tokio::time::timeout(remaining, fut).await {
        Ok(Ok(ack)) => PublishAttempt::Acked(ack),
        Ok(Err(err)) if err.kind() == PublishErrorKind::StreamNotFound => PublishAttempt::NoStream,
        Ok(Err(err)) => PublishAttempt::Failed(err.to_string()),
        Err(_) => PublishAttempt::TimedOut,
    }
}

impl CoreWorker {
    /// Enqueues immediate outputs (inline candidates, state inputs, republishes)
    /// and stashes oversized `deferred_candidates` for post-commit release (R23).
    /// Returns `(inline_and_republish_count, deferred_count, state_input_count)`.
    pub(super) fn queue_outputs(
        &mut self,
        msg_idx: u32,
        table_loads: u32,
        outputs: &mut crate::transforms::TransformOutputs,
        now: Instant,
    ) -> (u32, u32, u32) {
        let mut cand_acks = 0u32;
        for candidate in outputs.candidates.drain(..) {
            self.pending_pubs
                .push(candidate_to_pending(msg_idx, &candidate, now));
            cand_acks = cand_acks.saturating_add(1);
        }
        let mut state_acks = 0u32;
        for input in outputs.state_inputs.drain(..) {
            let Ok(family) = StateFamily::try_from(input.family) else {
                warn!(
                    family = input.family,
                    "state input with unknown family dropped"
                );
                continue;
            };
            let subject = state_input_subject(family, input.block as u8);
            self.pending_pubs.push(PendingPublish {
                msg_idx,
                kind: PubKind::StateInput,
                subject: subject.clone(),
                headers: msg_id_headers(&input.idempotency_key),
                payload: prost_encode_bytes(&input),
                order_key: Some(format!("state:{subject}")),
                attempts: 0,
                next_attempt_at: now,
                backoff: INITIAL_PUBLISH_BACKOFF,
            });
            state_acks = state_acks.saturating_add(1);
        }
        let seen_keys = std::mem::take(&mut outputs.pending_seen_keys);
        self.pending_pubs
            .register_state_tracking(msg_idx, state_acks, seen_keys);

        for republish in outputs.republishes.drain(..) {
            let mut headers = HeaderMap::new();
            for (k, v) in &republish.headers {
                headers.insert(k.as_str(), v.as_str());
            }
            self.pending_pubs.push(PendingPublish {
                msg_idx,
                kind: PubKind::Republish,
                subject: republish.subject,
                headers,
                payload: republish.payload,
                order_key: None,
                attempts: 0,
                next_attempt_at: now,
                backoff: INITIAL_PUBLISH_BACKOFF,
            });
            cand_acks = cand_acks.saturating_add(1);
        }

        let mut deferred_acks = 0u32;
        if !outputs.deferred_candidates.is_empty() {
            let deferred = std::mem::take(&mut outputs.deferred_candidates);
            if table_loads > 0 {
                deferred_acks = deferred.len() as u32;
                self.pending_pubs
                    .stash_deferred_candidates(msg_idx, deferred);
            } else {
                warn!(
                    msg_idx,
                    count = deferred.len(),
                    "dropping deferred reference-only candidates without table loads"
                );
            }
        }
        (cand_acks, deferred_acks, state_acks)
    }

    pub(super) fn notify(
        &mut self,
        io: &Io,
        notification: &serviceradar_telemetry_proto::FlushNotification,
    ) {
        while self.notifications.try_join_next().is_some() {}
        if self.notifications.len() >= DEFAULT_MAX_IN_FLIGHT_PUBS {
            debug!("flush notification capacity exhausted");
            return;
        }
        let subject = serviceradar_telemetry_proto::notify_subject(&notification.dataset);
        let payload = prost_encode_bytes(notification);
        let client = io.client.clone();
        self.notifications.spawn_local(async move {
            let send = client.publish(subject, payload);
            if !matches!(tokio::time::timeout(PUBLISH_ATTEMPT_TIMEOUT, send).await, Ok(Ok(()))) {
                debug!("flush notification publish failed");
            }
        });
    }

    /// Reaps completed JetStream publishes, commits `SeenSet` keys ONLY after
    /// all `state_inputs` of a message are PubAck'd (R15), hands back exhausted
    /// messages via delayed `-NAK` (never `+ACK`/`+TERM`), and spawns due items.
    pub(super) async fn advance_publications(&mut self, io: &mut Io, deadline: Option<Instant>) {
        let deadline = self.lease_deadline(deadline);
        let now = Instant::now();
        let report = self.pending_pubs.reap_finished(now).await;
        if report.candidates_published > 0 {
            self.metrics
                .candidates_published
                .fetch_add(report.candidates_published, Ordering::Relaxed);
        }
        if report.state_inputs_published > 0 {
            self.metrics
                .state_inputs_published
                .fetch_add(report.state_inputs_published, Ordering::Relaxed);
        }
        if !report.commit_seen_keys.is_empty() {
            crate::transforms::commit_seen_keys(&report.commit_seen_keys);
        }
        for msg_idx in report
            .acked_candidates
            .into_iter()
            .chain(report.acked_republishes)
        {
            self.tracker.complete_candidate_ack(msg_idx);
        }
        for msg_idx in report.acked_state_inputs {
            self.tracker.complete_state_ack(msg_idx);
        }
        for msg_idx in report.exhausted_messages {
            self.hand_back_failed_publish(io, msg_idx, deadline).await;
        }
        self.pending_pubs.spawn_due(&io.js, Instant::now(), deadline);
    }

    async fn hand_back_failed_publish(
        &mut self,
        io: &mut Io,
        msg_idx: u32,
        deadline: Option<Instant>,
    ) {
        let Some(handle) = self.tracker.mark_dead_lettered(msg_idx) else {
            return;
        };
        let handle = clone_handle(handle);
        let bi = self.binding_index(&handle.stream, &handle.consumer);
        let delay = self.publish_backoff_max;
        let mut batcher = AckBatcher::new(
            io.client.clone(),
            async_nats::jetstream::consumer::AckPolicy::Explicit,
            false,
        );
        let settle = clone_handle(&handle);
        let fut = batcher.send_backoff_nak(handle, delay);
        let res = match deadline {
            Some(d) => match tokio::time::timeout_at(d.into(), fut).await {
                Ok(r) => r,
                Err(_) => return,
            },
            None => fut.await,
        };
        if let Ok(()) = res {
            self.tracker.retire_after_nak(msg_idx);
            if let Some(bi) = bi {
                if let Some(session) = self.bindings[bi].session.as_mut() {
                    session.mark_settled(&settle);
                }
                self.held.remove(&(bi, settle.consumer_sequence));
            }
            self.metrics.messages_naked.fetch_add(1, Ordering::Relaxed);
        }
    }
}
