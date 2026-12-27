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
    DEFAULT_MAX_IN_FLIGHT_PUBS, DEFAULT_MAX_PENDING_PUBS,
    INITIAL_PUBLISH_BACKOFF, PUBLISH_ATTEMPT_TIMEOUT, PublishAttempt, publish_once_with_timeout,
};
use crate::worker::nats::prost_encode_bytes;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(in crate::worker::core_worker) enum PubKind {
    Candidate,
    Deferred,
    Ledger { waiting_store: bool },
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
}

/// Summary produced when reaping completed publication attempts.
#[derive(Default)]
pub(in crate::worker::core_worker) struct ReapReport {
    pub(in crate::worker::core_worker) acked_candidates: Vec<u32>,
    pub(in crate::worker::core_worker) acked_state_inputs: Vec<u32>,
    pub(in crate::worker::core_worker) acked_republishes: Vec<u32>,
    pub(in crate::worker::core_worker) commit_seen_keys: Vec<u64>,
    pub(in crate::worker::core_worker) candidates_published: u64,
    pub(in crate::worker::core_worker) state_inputs_published: u64,
}

/// Bounded non-blocking publication scheduler enforcing serial-within-key order.
pub(in crate::worker::core_worker) struct PendingPublishQueue {
    pub(super) queued: VecDeque<PendingPublish>,
    in_flight: Vec<InFlightPublish>,
    in_flight_keys: HashSet<String>,
    msg_states: HashMap<u32, MsgPubState>,
    max_concurrent: usize,
    pub(super) source: Option<(u32, bool)>,
    max_pending: usize,
    max_backoff: Duration,
    attempt_timeout: Duration,
}

impl PendingPublishQueue {
    pub(in crate::worker::core_worker) fn new(max_backoff: Duration) -> Self {
        Self::with_limits(
            DEFAULT_MAX_IN_FLIGHT_PUBS,
            DEFAULT_MAX_PENDING_PUBS,
            max_backoff,
            PUBLISH_ATTEMPT_TIMEOUT,
        )
    }

    pub(in crate::worker::core_worker) fn with_limits(
        max_concurrent: usize,
        max_pending: usize,
        max_backoff: Duration,
        attempt_timeout: Duration,
    ) -> Self {
        Self {
            source: None,
            queued: VecDeque::new(),
            in_flight: Vec::new(),
            in_flight_keys: HashSet::new(),
            msg_states: HashMap::new(),
            max_concurrent: max_concurrent.max(1),
            max_pending: max_pending.max(1),
            max_backoff: max_backoff.max(INITIAL_PUBLISH_BACKOFF),
            attempt_timeout,
        }
    }

    pub(in crate::worker::core_worker) fn set_max_backoff(&mut self, max_backoff: Duration) {
        self.max_backoff = max_backoff.max(INITIAL_PUBLISH_BACKOFF);
    }

    #[inline]
    pub(in crate::worker::core_worker) fn is_empty(&self) -> bool {
        self.source.is_none() && self.queued.is_empty() && self.in_flight.is_empty()
    }

    #[inline]
    pub(in crate::worker::core_worker) fn is_saturated(&self) -> bool {
        self.source.is_some() || self.headroom() == 0
    }

    pub(super) fn headroom(&self) -> usize {
        self.max_pending - self.queued.len() - self.in_flight.len()
    }

    pub(in crate::worker::core_worker) fn next_wake_at(&self) -> Option<Instant> {
        let now = Instant::now();
        self.queued
            .iter()
            .filter(|p| p.kind != PubKind::Deferred && p.next_attempt_at > now)
            .map(|p| p.next_attempt_at)
            .min()
    }


    pub(in crate::worker::core_worker) fn push(&mut self, item: PendingPublish) {
        assert!(self.headroom() > 0);
        self.queued.push_back(item);
    }

    pub(in crate::worker::core_worker) fn register_state_tracking(
        &mut self,
        msg_idx: u32,
        count: u32,
        seen_keys: Vec<u64>,
    ) {
        if count == 0 {
            return;
        }
        self.msg_states.insert(
            msg_idx,
            MsgPubState {
                remaining_state_inputs: count,
                pending_seen_keys: seen_keys,
            },
        );
    }

    /// Stashes oversized reference-only candidates until all table loads for
    /// `msg_idx` commit to the store (R23).
    pub(in crate::worker::core_worker) fn stash_deferred_candidates(
        &mut self,
        msg_idx: u32,
        candidates: &[Candidate],
    ) {
        for candidate in candidates {
            let mut item = candidate_to_pending(msg_idx, candidate, Instant::now());
            item.kind = PubKind::Deferred;
            self.push(item);
        }
    }

    pub(in crate::worker::core_worker) fn release_deferred_publications(
        &mut self,
        msg_idx: u32,
        now: Instant,
    ) {
        if self.source == Some((msg_idx, true)) {
            self.source = Some((msg_idx, false));
        }
        for item in &mut self.queued {
            if item.msg_idx == msg_idx {
                item.kind = match item.kind {
                    PubKind::Deferred => PubKind::Candidate,
                    PubKind::Ledger { waiting_store: true } => PubKind::Ledger { waiting_store: false },
                    _ => continue,
                };
                item.next_attempt_at = now;
            }
        }
    }

    pub(in crate::worker::core_worker) fn cancel_message(&mut self, msg_idx: u32) {
        if self.source.is_some_and(|(id, _)| id == msg_idx) {
            self.source = None;
        }
        self.msg_states.remove(&msg_idx);
        self.queued.retain(|p| p.msg_idx != msg_idx);
        self.in_flight.retain(|p| {
            if p.item.msg_idx != msg_idx {
                return true;
            }
            p.handle.abort();
            if let Some(key) = &p.item.order_key {
                self.in_flight_keys.remove(key);
            }
            false
        });
    }

    /// Records a successfully acknowledged publication attempt (R15).
    pub(super) fn record_acked(&mut self, item: PendingPublish, report: &mut ReapReport) {
        if let Some(key) = &item.order_key {
            self.in_flight_keys.remove(key);
        }
        match item.kind {
            PubKind::Deferred => unreachable!(),
            PubKind::Candidate => {
                report.candidates_published += 1;
                report.acked_candidates.push(item.msg_idx);
            }
            PubKind::Republish => {
                report.acked_republishes.push(item.msg_idx);
            }
            PubKind::StateInput | PubKind::Ledger { .. } => {
                report.state_inputs_published += 1;
                report.acked_state_inputs.push(item.msg_idx);
                if let Some(state) = self.msg_states.get_mut(&item.msg_idx) {
                    state.remaining_state_inputs = state.remaining_state_inputs.saturating_sub(1);
                    if state.remaining_state_inputs == 0 {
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
    ) {
        if let Some(key) = &item.order_key {
            self.in_flight_keys.remove(key);
        }
        item.attempts = item.attempts.saturating_add(1);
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
        assert!(self.headroom() > 0);
        self.queued.push_front(item);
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
            PublishAttempt::NoStream => self.record_failed(item, "stream missing", now),
            PublishAttempt::TimedOut => self.record_failed(item, "attempt timed out", now),
            PublishAttempt::Failed(msg) => self.record_failed(item, &msg, now),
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
            idx = 0;
        }
        report
    }

    pub(super) fn waiting_on_dependencies(&self, item: &PendingPublish) -> bool {
        match item.kind {
                PubKind::Deferred | PubKind::Ledger { waiting_store: true } => true,
                PubKind::Ledger { waiting_store: false } => self.queued.iter()
                    .chain(self.in_flight.iter().map(|active| &active.item))
                    .any(|p| p.msg_idx == item.msg_idx && p.kind == PubKind::Republish),
                _ => false,
            }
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
        while remaining > 0 {
            remaining -= 1;
            let Some(item) = self.queued.pop_front() else {
                break;
            };
            if self.in_flight.len() >= self.max_concurrent {
                self.queued.push_back(item);
                continue;
            }
            if let Some(key) = &item.order_key
                && (self.in_flight_keys.contains(key) || blocked_keys.contains(key))
            {
                self.queued.push_back(item);
                continue;
            }
            if self.waiting_on_dependencies(&item) || item.next_attempt_at > now {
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

    #[cfg(test)]
    pub(super) fn deferred_count(&self) -> usize {
        self.queued.iter().filter(|p| p.kind == PubKind::Deferred).count()
    }

    #[cfg(test)]
    pub(super) fn queued_count(&self) -> usize {
        self.queued.len() - self.deferred_count()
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
