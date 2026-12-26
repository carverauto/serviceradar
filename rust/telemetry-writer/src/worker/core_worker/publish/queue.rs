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

//! Pure + `LocalSet`-backed bounded non-blocking JetStream publication queue.

use std::collections::{HashMap, HashSet, VecDeque};
use std::time::{Duration, Instant};

use async_nats::HeaderMap;
use bytes::Bytes;
use serviceradar_telemetry_proto::{Candidate, candidate_subject};
use tokio::task::JoinHandle;
use tracing::warn;

use super::{
    DEFAULT_MAX_IN_FLIGHT_PUBS, DEFAULT_MAX_PENDING_PUBS, DEFAULT_MAX_PUBLISH_ATTEMPTS,
    INITIAL_PUBLISH_BACKOFF, PUBLISH_ATTEMPT_TIMEOUT, PublishAttempt, publish_once_with_timeout,
};
use crate::worker::nats::prost_encode_bytes;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(in crate::worker::core_worker) enum PubKind {
    Candidate,
    StateInput,
    Republish,
}

/// One queued durable JetStream publication tied to source message `msg_idx`.
pub(in crate::worker::core_worker) struct PendingPublish {
    pub(in crate::worker::core_worker) msg_idx: u32,
    pub(in crate::worker::core_worker) kind: PubKind,
    pub(in crate::worker::core_worker) subject: String,
    pub(in crate::worker::core_worker) headers: HeaderMap,
    pub(in crate::worker::core_worker) payload: Bytes,
    /// Optional ordering key enforcing serial-within-key delivery (design D6).
    pub(in crate::worker::core_worker) order_key: Option<String>,
    pub(in crate::worker::core_worker) attempts: u32,
    pub(in crate::worker::core_worker) next_attempt_at: Instant,
    pub(in crate::worker::core_worker) backoff: Duration,
}

struct InFlightPublish {
    item: PendingPublish,
    handle: JoinHandle<PublishAttempt>,
}

/// Per-message state tracking `state_inputs` completion before committing
/// staged `SeenSet` keys (R15).
#[derive(Debug, Default)]
pub(in crate::worker::core_worker) struct MsgPubState {
    pub(in crate::worker::core_worker) remaining_state_inputs: u32,
    pub(in crate::worker::core_worker) pending_seen_keys: Vec<u64>,
    pub(in crate::worker::core_worker) failed: bool,
}

/// Summary produced when reaping completed publication attempts.
#[derive(Default)]
pub(in crate::worker::core_worker) struct ReapReport {
    pub(in crate::worker::core_worker) acked_candidates: Vec<u32>,
    pub(in crate::worker::core_worker) acked_state_inputs: Vec<u32>,
    pub(in crate::worker::core_worker) acked_republishes: Vec<u32>,
    pub(in crate::worker::core_worker) commit_seen_keys: Vec<u64>,
    pub(in crate::worker::core_worker) exhausted_messages: Vec<u32>,
    pub(in crate::worker::core_worker) candidates_published: u64,
    pub(in crate::worker::core_worker) state_inputs_published: u64,
}

/// Bounded non-blocking publication scheduler enforcing serial-within-key order.
pub(in crate::worker::core_worker) struct PendingPublishQueue {
    pub(super) queued: VecDeque<PendingPublish>,
    in_flight: Vec<InFlightPublish>,
    in_flight_keys: HashSet<String>,
    msg_states: HashMap<u32, MsgPubState>,
    deferred_candidates: HashMap<u32, Vec<Candidate>>,
    cancelled_msgs: HashSet<u32>,
    max_concurrent: usize,
    max_pending: usize,
    max_attempts: u32,
    max_backoff: Duration,
    attempt_timeout: Duration,
}

impl PendingPublishQueue {
    pub(in crate::worker::core_worker) fn new(max_backoff: Duration) -> Self {
        Self::with_limits(
            DEFAULT_MAX_IN_FLIGHT_PUBS,
            DEFAULT_MAX_PENDING_PUBS,
            DEFAULT_MAX_PUBLISH_ATTEMPTS,
            max_backoff,
            PUBLISH_ATTEMPT_TIMEOUT,
        )
    }

    pub(in crate::worker::core_worker) fn with_limits(
        max_concurrent: usize,
        max_pending: usize,
        max_attempts: u32,
        max_backoff: Duration,
        attempt_timeout: Duration,
    ) -> Self {
        Self {
            queued: VecDeque::new(),
            in_flight: Vec::new(),
            in_flight_keys: HashSet::new(),
            msg_states: HashMap::new(),
            deferred_candidates: HashMap::new(),
            cancelled_msgs: HashSet::new(),
            max_concurrent: max_concurrent.max(1),
            max_pending: max_pending.max(1),
            max_attempts: max_attempts.max(1),
            max_backoff: max_backoff.max(INITIAL_PUBLISH_BACKOFF),
            attempt_timeout,
        }
    }

    pub(in crate::worker::core_worker) fn set_max_backoff(&mut self, max_backoff: Duration) {
        self.max_backoff = max_backoff.max(INITIAL_PUBLISH_BACKOFF);
    }

    #[inline]
    pub(in crate::worker::core_worker) fn is_empty(&self) -> bool {
        self.queued.is_empty() && self.in_flight.is_empty()
    }

    #[inline]
    pub(in crate::worker::core_worker) fn is_saturated(&self) -> bool {
        self.queued.len() + self.in_flight.len() >= self.max_pending
    }

    pub(in crate::worker::core_worker) fn next_wake_at(&self) -> Option<Instant> {
        self.queued.iter().map(|p| p.next_attempt_at).min()
    }

    pub(in crate::worker::core_worker) fn has_in_flight(&self) -> bool {
        !self.in_flight.is_empty()
    }

    pub(in crate::worker::core_worker) fn push(&mut self, item: PendingPublish) {
        self.queued.push_back(item);
    }

    pub(in crate::worker::core_worker) fn register_state_tracking(
        &mut self,
        msg_idx: u32,
        count: u32,
        seen_keys: Vec<u64>,
    ) {
        if count == 0 && seen_keys.is_empty() {
            return;
        }
        self.msg_states.insert(
            msg_idx,
            MsgPubState {
                remaining_state_inputs: count,
                pending_seen_keys: seen_keys,
                failed: false,
            },
        );
    }

    /// Stashes oversized reference-only candidates until all table loads for
    /// `msg_idx` commit to the store (R23).
    pub(in crate::worker::core_worker) fn stash_deferred_candidates(
        &mut self,
        msg_idx: u32,
        candidates: Vec<Candidate>,
    ) {
        if !candidates.is_empty() {
            self.deferred_candidates.insert(msg_idx, candidates);
        }
    }

    /// Promotes stashed deferred candidates for `msg_idx` into the live
    /// publication queue after all of `msg_idx`'s table rows have committed.
    pub(in crate::worker::core_worker) fn release_deferred_candidates(
        &mut self,
        msg_idx: u32,
        now: Instant,
    ) {
        let Some(candidates) = self.deferred_candidates.remove(&msg_idx) else {
            return;
        };
        if self.cancelled_msgs.contains(&msg_idx) {
            return;
        }
        for candidate in candidates {
            self.push(candidate_to_pending(msg_idx, &candidate, now));
        }
    }

    /// Drops stashed deferred candidates and cancels queued publishes for a
    /// dead-lettered/poisoned message without committing its seen keys (R15/R23).
    pub(in crate::worker::core_worker) fn cancel_message(&mut self, msg_idx: u32) {
        self.deferred_candidates.remove(&msg_idx);
        self.cancelled_msgs.insert(msg_idx);
        if let Some(state) = self.msg_states.get_mut(&msg_idx) {
            state.failed = true;
            state.pending_seen_keys.clear();
        }
        self.queued.retain(|p| p.msg_idx != msg_idx);
    }

    /// Records a successfully acknowledged publication attempt (R15).
    pub(super) fn record_acked(&mut self, item: PendingPublish, report: &mut ReapReport) {
        if let Some(key) = &item.order_key {
            self.in_flight_keys.remove(key);
        }
        if self.cancelled_msgs.contains(&item.msg_idx) {
            return;
        }
        match item.kind {
            PubKind::Candidate => {
                report.candidates_published += 1;
                report.acked_candidates.push(item.msg_idx);
            }
            PubKind::Republish => {
                report.acked_republishes.push(item.msg_idx);
            }
            PubKind::StateInput => {
                report.state_inputs_published += 1;
                report.acked_state_inputs.push(item.msg_idx);
                if let Some(state) = self.msg_states.get_mut(&item.msg_idx) {
                    state.remaining_state_inputs = state.remaining_state_inputs.saturating_sub(1);
                    if state.remaining_state_inputs == 0 && !state.failed {
                        let keys = std::mem::take(&mut state.pending_seen_keys);
                        self.msg_states.remove(&item.msg_idx);
                        report.commit_seen_keys.extend(keys);
                    }
                }
            }
        }
    }

    /// Records a failed/missing/timed-out attempt with bounded retry backoff.
    pub(super) fn record_failed(
        &mut self,
        mut item: PendingPublish,
        reason: &str,
        now: Instant,
        report: &mut ReapReport,
    ) {
        if let Some(key) = &item.order_key {
            self.in_flight_keys.remove(key);
        }
        if self.cancelled_msgs.contains(&item.msg_idx) {
            return;
        }
        item.attempts = item.attempts.saturating_add(1);
        if item.attempts >= self.max_attempts {
            warn!(
                subject = %item.subject,
                msg_idx = item.msg_idx,
                attempts = item.attempts,
                error = reason,
                "JetStream publish exhausted retry budget; handing source message back"
            );
            self.cancel_message(item.msg_idx);
            report.exhausted_messages.push(item.msg_idx);
            return;
        }
        if item.attempts.is_power_of_two() {
            warn!(
                subject = %item.subject,
                attempt = item.attempts,
                retry_in = ?item.backoff,
                error = reason,
                "JetStream publish failed; retrying non-blocking"
            );
        }
        item.next_attempt_at = now + item.backoff;
        item.backoff = (item.backoff * 2).min(self.max_backoff);
        self.queued.push_back(item);
    }

    pub(super) fn record_attempt(
        &mut self,
        item: PendingPublish,
        outcome: PublishAttempt,
        now: Instant,
        report: &mut ReapReport,
    ) {
        match outcome {
            PublishAttempt::Acked(_) => self.record_acked(item, report),
            PublishAttempt::NoStream => self.record_failed(item, "stream missing", now, report),
            PublishAttempt::TimedOut => self.record_failed(item, "attempt timed out", now, report),
            PublishAttempt::Failed(msg) => self.record_failed(item, &msg, now, report),
        }
    }

    pub(in crate::worker::core_worker) fn abort_in_flight(&mut self) {
        for active in self.in_flight.drain(..) {
            active.handle.abort();
        }
        self.in_flight_keys.clear();
    }

    pub(in crate::worker::core_worker) async fn reap_finished(
        &mut self,
        now: Instant,
    ) -> ReapReport {
        let mut report = ReapReport::default();
        let mut idx = 0;
        while idx < self.in_flight.len() {
            if !self.in_flight[idx].handle.is_finished() {
                idx += 1;
                continue;
            }
            let active = self.in_flight.swap_remove(idx);
            let outcome = match active.handle.await {
                Ok(res) => res,
                Err(err) => PublishAttempt::Failed(format!("spawned publish task failed: {err}")),
            };
            self.record_attempt(active.item, outcome, now, &mut report);
        }
        report
    }

    pub(in crate::worker::core_worker) fn spawn_due(
        &mut self,
        js: &async_nats::jetstream::Context,
        now: Instant,
        deadline: Option<Instant>,
    ) {
        if deadline.is_some_and(|d| now >= d) {
            return;
        }
        let mut blocked_keys: HashSet<String> = HashSet::new();
        let mut remaining = self.queued.len();
        while remaining > 0 && self.in_flight.len() < self.max_concurrent {
            remaining -= 1;
            let Some(item) = self.queued.pop_front() else {
                break;
            };
            if self.cancelled_msgs.contains(&item.msg_idx) {
                continue;
            }
            if let Some(key) = &item.order_key
                && (self.in_flight_keys.contains(key) || blocked_keys.contains(key))
            {
                self.queued.push_back(item);
                continue;
            }
            if item.next_attempt_at > now {
                if let Some(key) = &item.order_key {
                    blocked_keys.insert(key.clone());
                }
                self.queued.push_back(item);
                continue;
            }
            if let Some(key) = &item.order_key {
                self.in_flight_keys.insert(key.clone());
            }
            let js = js.clone();
            let subject = item.subject.clone();
            let headers = item.headers.clone();
            let payload = item.payload.clone();
            let timeout = self.attempt_timeout;
            let handle = tokio::task::spawn_local(async move {
                publish_once_with_timeout(&js, subject, headers, payload, timeout, deadline).await
            });
            self.in_flight.push(InFlightPublish { item, handle });
        }
    }

    pub(in crate::worker::core_worker) fn clear_cancelled(&mut self, msg_idx: u32) {
        if self.in_flight.iter().all(|p| p.item.msg_idx != msg_idx) {
            self.cancelled_msgs.remove(&msg_idx);
            self.msg_states.remove(&msg_idx);
        }
    }

    #[cfg(test)]
    pub(super) fn deferred_count(&self) -> usize {
        self.deferred_candidates.values().map(Vec::len).sum()
    }

    #[cfg(test)]
    pub(super) fn queued_count(&self) -> usize {
        self.queued.len()
    }

    #[cfg(test)]
    pub(super) fn queued_subjects(&self) -> Vec<&str> {
        self.queued.iter().map(|p| p.subject.as_str()).collect()
    }
}

pub(in crate::worker::core_worker) fn msg_id_headers(id: &str) -> HeaderMap {
    let mut headers = HeaderMap::new();
    if !id.is_empty() {
        headers.insert("Nats-Msg-Id", id);
    }
    headers
}

pub(in crate::worker::core_worker) fn candidate_to_pending(
    msg_idx: u32,
    candidate: &Candidate,
    now: Instant,
) -> PendingPublish {
    let subject = candidate_subject(candidate.block as u8, candidate.virtual_partition as u16);
    let id = hex::encode(&candidate.candidate_id);
    let order_key = format!("cand:{}:{}", candidate.rule_id, candidate.group_key);
    PendingPublish {
        msg_idx,
        kind: PubKind::Candidate,
        subject,
        headers: msg_id_headers(&id),
        payload: prost_encode_bytes(candidate),
        order_key: Some(order_key),
        attempts: 0,
        next_attempt_at: now,
        backoff: INITIAL_PUBLISH_BACKOFF,
    }
}
