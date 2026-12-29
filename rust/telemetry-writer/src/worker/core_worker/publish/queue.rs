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

use std::fmt::Write;
use std::sync::Arc;
use std::time::{Duration, Instant};

use async_nats::HeaderMap;
use bytes::Bytes;
use prost::Message;
use serviceradar_telemetry_proto::partition::{candidate_subject_into, state_input_subject_into};
use serviceradar_telemetry_proto::{Candidate, StateFamily, StateInput};
use tokio::task::JoinHandle;
use tracing::{debug, warn};

use super::schedule::Schedule;
use super::{
    DEFAULT_MAX_IN_FLIGHT_PUBS, INITIAL_PUBLISH_BACKOFF, PUBLISH_ATTEMPT_TIMEOUT, PublishAttempt,
    publish_once_with_timeout,
};
use crate::worker::nats::prost_encode_into;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(in crate::worker::core_worker) enum PubKind {
    Candidate,
    Deferred,
    DeferredState { waiting_store: bool },
    StateInput,
    Republish,
    Horizon(i64),
}

#[inline]
fn is_duplicate_in_process(reason: &str) -> bool {
    reason.contains("code 409, error code 10158")
}

/// One queued durable JetStream publication tied to source message `msg_idx`.
pub struct PendingPublish {
    pub msg_idx: u32,
    pub(in crate::worker::core_worker) kind: PubKind,
    pub subject: String,
    pub msg_id: String,
    pub encoded: Vec<u8>,
    pub(in crate::worker::core_worker) headers: HeaderMap,
    pub(in crate::worker::core_worker) payload: Bytes,
    /// Optional ordering key enforcing serial-within-key delivery (design D6).
    pub(in crate::worker::core_worker) order_key: Option<Arc<String>>,
    pub(in crate::worker::core_worker) attempts: u32,
    pub(in crate::worker::core_worker) next_attempt_at: Instant,
    pub(in crate::worker::core_worker) backoff: Duration,
}

struct InFlightPublish {
    item: PendingPublish,
    handle: JoinHandle<PublishAttempt>,
}

/// Summary produced when reaping completed publication attempts.
#[derive(Default)]
pub(in crate::worker::core_worker) struct ReapReport {
    pub(in crate::worker::core_worker) acked_candidates: Vec<u32>,
    pub(in crate::worker::core_worker) acked_state_inputs: Vec<u32>,
    pub(in crate::worker::core_worker) completed_republishes: Vec<u32>,
    pub(in crate::worker::core_worker) candidates_published: u64,
    pub(in crate::worker::core_worker) state_inputs_published: u64,
}

/// Bounded non-blocking publication scheduler enforcing serial-within-key order.
pub struct PendingPublishQueue {
    pub(super) schedule: Schedule,
    in_flight: Vec<InFlightPublish>,
    free: Vec<PendingPublish>,
    free_bytes: usize,
    report: ReapReport,
    pub(super) seen: crate::transforms::PendingSeenKeys,
    max_concurrent: usize,
    pub(super) source: Option<(u32, bool)>,
    max_pending: usize,
    max_backoff: Duration,
    attempt_timeout: Duration,
}

impl PendingPublish {
    pub(super) fn payload_len(&self) -> usize {
        self.encoded.len() + self.payload.len()
    }

    fn retained_bytes(&self) -> usize {
        self.subject.capacity()
            + self.msg_id.capacity()
            + self.encoded.capacity()
            + self.order_key.as_ref().map_or(0, |key| key.capacity())
    }
}

impl PendingPublishQueue {
    pub fn new(max_backoff: Duration) -> Self {
        Self::with_limits(
            DEFAULT_MAX_IN_FLIGHT_PUBS,
            crate::transforms::MAX_POOLED_OUTPUTS,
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
            schedule: Schedule::new(max_pending),
            in_flight: Vec::with_capacity(max_concurrent),
            free: Vec::with_capacity(max_pending),
            free_bytes: 0,
            report: ReapReport::default(),
            seen: Default::default(),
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
    pub fn is_empty(&self) -> bool {
        self.source.is_none() && self.schedule.pending == 0
    }

    #[inline]
    pub(in crate::worker::core_worker) fn is_saturated(&self) -> bool {
        self.source.is_some() || !self.can_admit(1)
    }

    pub(in crate::worker::core_worker) fn pending_bytes(&self) -> usize {
        self.schedule.bytes
    }

    pub(super) fn can_admit(&self, bytes: usize) -> bool {
        self.schedule.pending == 0
            || (self.schedule.pending < self.max_pending
                && bytes
                    <= crate::transforms::MAX_PENDING_BYTES.saturating_sub(self.schedule.bytes))
    }

    pub(in crate::worker::core_worker) fn next_wake_at(&self) -> Option<Instant> {
        self.schedule.next().filter(|&due| due > Instant::now())
    }

    pub fn has_due(&self, now: Instant) -> bool {
        self.in_flight.len() < self.max_concurrent && self.schedule.next().is_some_and(|t| t <= now)
    }

    pub(in crate::worker::core_worker) fn push(&mut self, item: PendingPublish) {
        assert!(self.can_admit(item.payload_len()));
        self.schedule.push(item);
    }

    fn slot(&mut self, msg_idx: u32, kind: PubKind, now: Instant) -> PendingPublish {
        if let Some(mut slot) = self.free.pop() {
            self.free_bytes -= slot.retained_bytes();
            slot.msg_idx = msg_idx;
            slot.kind = kind;
            slot.attempts = 0;
            slot.next_attempt_at = now;
            slot.backoff = INITIAL_PUBLISH_BACKOFF;
            slot.msg_id.clear();
            return slot;
        }
        PendingPublish {
            msg_idx,
            kind,
            subject: String::with_capacity(64),
            msg_id: String::with_capacity(64),
            encoded: Vec::with_capacity(256),
            headers: HeaderMap::new(),
            payload: Bytes::new(),
            order_key: Some(Arc::new(String::with_capacity(64))),
            attempts: 0,
            next_attempt_at: now,
            backoff: INITIAL_PUBLISH_BACKOFF,
        }
    }

    pub fn enqueue_candidate(
        &mut self,
        id: u32,
        candidate: &Candidate,
        deferred: bool,
        now: Instant,
    ) -> bool {
        if !self.can_admit(candidate.encoded_len()) {
            return false;
        }
        let kind = if deferred {
            PubKind::Deferred
        } else {
            PubKind::Candidate
        };
        let mut item = self.slot(id, kind, now);
        candidate_subject_into(
            &mut item.subject,
            candidate.block as u8,
            candidate.virtual_partition as u16,
        );
        for byte in &candidate.candidate_id {
            write!(item.msg_id, "{byte:02x}").unwrap();
        }
        let key = Arc::get_mut(item.order_key.as_mut().unwrap()).unwrap();
        key.clear();
        write!(key, "cand:{}:{}", candidate.rule_id, candidate.group_key).unwrap();
        prost_encode_into(candidate, &mut item.encoded);
        self.push(item);
        true
    }

    pub fn enqueue_state(
        &mut self,
        id: u32,
        input: &StateInput,
        waiting_store: bool,
        now: Instant,
    ) -> bool {
        if !self.can_admit(input.encoded_len()) {
            return false;
        }
        let family = StateFamily::try_from(input.family).expect("validated state family");
        let kind = if matches!(
            family,
            StateFamily::EdgeRecordLedger | StateFamily::TraceSummaryRefresh
        ) {
            PubKind::DeferredState { waiting_store }
        } else {
            PubKind::StateInput
        };
        let mut item = self.slot(id, kind, now);
        state_input_subject_into(&mut item.subject, family, input.block as u8);
        item.msg_id.push_str(&input.idempotency_key);
        let key = Arc::get_mut(item.order_key.as_mut().unwrap()).unwrap();
        key.clear();
        key.push_str("state:");
        key.push_str(&item.subject);
        prost_encode_into(input, &mut item.encoded);
        self.push(item);
        true
    }

    pub fn pop_due(&mut self, now: Instant) -> Option<PendingPublish> {
        if self.in_flight.len() >= self.max_concurrent {
            return None;
        }
        self.schedule.pop_due(now)
    }

    pub fn complete(&mut self, mut item: PendingPublish) {
        self.schedule.complete(&item);
        if !item.payload.is_empty()
            && !matches!(item.kind, PubKind::Republish | PubKind::Horizon(_))
        {
            if !item.payload.is_unique() {
                return;
            }
            item.encoded = std::mem::take(&mut item.payload).into();
        }
        if matches!(
            item.kind,
            PubKind::Candidate | PubKind::StateInput | PubKind::DeferredState { .. }
        ) && self.free.len() < crate::transforms::MAX_POOLED_OUTPUTS
            && self.free_bytes + item.retained_bytes() <= crate::transforms::MAX_POOL_BYTES
        {
            self.free_bytes += item.retained_bytes();
            self.free.push(item);
        }
    }

    pub fn release_deferred_publications(&mut self, msg_idx: u32) {
        if self.source == Some((msg_idx, true)) {
            self.source = Some((msg_idx, false));
        }
        self.schedule.release_store(msg_idx);
    }

    pub(in crate::worker::core_worker) fn cancel_message(&mut self, msg_idx: u32) {
        if self.source.is_some_and(|(id, _)| id == msg_idx) {
            self.source = None;
        }
        self.seen.cancel(msg_idx);
        let mut heads = Vec::new();
        self.in_flight.retain(|p| {
            if p.item.msg_idx != msg_idx {
                return true;
            }
            p.handle.abort();
            self.schedule.pending -= 1;
            self.schedule.bytes -= p.item.payload_len();
            heads.extend(p.item.order_key.clone());
            false
        });
        self.schedule.cancel(msg_idx, heads);
    }

    pub(super) fn record_acked(&mut self, item: PendingPublish, report: &mut ReapReport) {
        match item.kind {
            PubKind::Deferred => unreachable!(),
            PubKind::Candidate => {
                report.candidates_published += 1;
                report.acked_candidates.push(item.msg_idx);
            }
            PubKind::Republish | PubKind::Horizon(_) => {
                report.completed_republishes.push(item.msg_idx);
            }
            PubKind::StateInput | PubKind::DeferredState { .. } => {
                report.state_inputs_published += 1;
                report.acked_state_inputs.push(item.msg_idx);
                self.seen.ack(item.msg_idx);
            }
        }
        self.complete(item);
    }

    /// Records a failed/missing/timed-out attempt with bounded retry backoff.
    pub(super) fn record_failed(&mut self, mut item: PendingPublish, reason: &str, now: Instant) {
        item.attempts = item.attempts.saturating_add(1);
        if item.attempts.is_power_of_two() {
            if item.attempts == 1 && is_duplicate_in_process(reason) {
                debug!(
                    subject = %item.subject,
                    attempt = item.attempts,
                    retry_in = ?item.backoff,
                    error = reason,
                    "JetStream publish collided with in-flight dedup; retrying non-blocking"
                );
            } else {
                warn!(
                    subject = %item.subject,
                    attempt = item.attempts,
                    retry_in = ?item.backoff,
                    error = reason,
                    "JetStream publish failed; retrying non-blocking"
                );
            }
        }
        item.next_attempt_at = now + item.backoff;
        item.backoff = (item.backoff * 2).min(self.max_backoff);
        self.schedule.retry(item);
    }

    pub(super) fn record_attempt(
        &mut self,
        item: PendingPublish,
        outcome: PublishAttempt,
        now: Instant,
        report: &mut ReapReport,
    ) {
        let reason = match outcome {
            PublishAttempt::Acked(_) => return self.record_acked(item, report),
            PublishAttempt::NoStream => "stream missing",
            PublishAttempt::TimedOut => "attempt timed out",
            PublishAttempt::Failed(ref msg) => msg.as_str(),
        };
        if matches!(item.kind, PubKind::Horizon(_)) {
            self.schedule.complete(&item);
            warn!(subject = %item.subject, error = reason, "dropping optional Horizon status");
            report.completed_republishes.push(item.msg_idx);
        } else {
            self.record_failed(item, reason, now);
        }
    }

    pub(in crate::worker::core_worker) fn abort_in_flight(&mut self) {
        for active in self.in_flight.drain(..) {
            active.handle.abort();
            self.schedule.complete(&active.item);
        }
    }

    pub(in crate::worker::core_worker) async fn reap_finished(
        &mut self,
        now: Instant,
    ) -> &mut ReapReport {
        let mut report = std::mem::take(&mut self.report);
        report.candidates_published = 0;
        report.state_inputs_published = 0;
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
        self.report = report;
        &mut self.report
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
        while let Some(mut item) = self.pop_due(now) {
            let js = js.clone();
            let subject = item.subject.clone();
            let mut headers = item.headers.clone();
            if !item.msg_id.is_empty() {
                headers.insert("Nats-Msg-Id", item.msg_id.as_str());
            }
            if !item.encoded.is_empty() {
                item.payload = Bytes::from(std::mem::take(&mut item.encoded));
            }
            let payload = item.payload.clone();
            let timeout = self.attempt_timeout;
            let kind = item.kind;
            let handle = tokio::task::spawn_local(async move {
                if let PubKind::Horizon(expires_us) = kind
                    && chrono::Utc::now().timestamp_micros() > expires_us
                {
                    return PublishAttempt::Failed("expired".into());
                }
                publish_once_with_timeout(&js, subject, headers, payload, timeout, deadline).await
            });
            self.in_flight.push(InFlightPublish { item, handle });
        }
    }
}

#[test]
fn large_publications_resume_after_outage_with_bounded_payload_bytes() {
    let mut queue = PendingPublishQueue::new(Duration::from_secs(1));
    let mut out = crate::transforms::TransformOutputs::default();
    for id in 0..64 {
        out.candidates.push(Candidate {
            group_key: format!("example-{id}"),
            inline_payload_json: "x".repeat(300 * 1024),
            ..Default::default()
        });
    }
    queue.stage_outputs(1, false, &mut out);
    let now = Instant::now();
    queue.fill(&mut out, now);
    assert!(!out.candidates.is_empty());
    let bytes = queue.pending_bytes();
    assert!((15 * 1024 * 1024..=16 * 1024 * 1024).contains(&bytes));
    while let Some(item) = queue.pop_due(now) {
        queue.record_failed(item, "unavailable", now);
    }
    queue.fill(&mut out, now);
    assert_eq!(queue.pending_bytes(), bytes);
    let mut delivered = std::collections::HashSet::new();
    let later = now + Duration::from_secs(2);
    while !queue.is_empty() {
        queue.fill(&mut out, later);
        assert!(queue.pending_bytes() <= 16 * 1024 * 1024);
        let item = queue.pop_due(later).unwrap();
        let candidate = Candidate::decode(item.encoded.as_slice()).unwrap();
        assert_eq!(candidate.inline_payload_json.len(), 300 * 1024);
        assert!(delivered.insert(candidate.group_key));
        queue.complete(item);
    }
    assert_eq!(delivered.len(), 64);
    assert_eq!(queue.pending_bytes(), 0);
    let retained: usize = queue
        .free
        .iter()
        .map(|item| {
            item.encoded.capacity()
                + item.subject.capacity()
                + item.msg_id.capacity()
                + item.order_key.as_ref().unwrap().capacity()
        })
        .sum();
    assert!((300 * 1024..=16 * 1024 * 1024).contains(&retained));
    assert_eq!(queue.free_bytes, retained);
}
