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

//! Dead letters: the copy goes to `TELEMETRY_DLQ_V1` (or, for edge records,
//! the edge-record dead-letter stream with the original bytes and headers),
//! and the source is ended with `+TERM` only after that copy has a PubAck.
//!
//! All retries are non-blocking and strictly bounded by `deadline` so a
//! missing DLQ stream never stalls unrelated ingestion or overruns shutdown
//! (R24).

use std::collections::VecDeque;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

use async_nats::HeaderMap;
use async_nats::jetstream::consumer::AckPolicy;
use bytes::Bytes;
use jetstream_pull::{AckBatcher, DlqPubAckProof};
use serviceradar_telemetry_proto::{DeadLetterEnvelope, HeaderEntry};
use tracing::warn;

use super::publish::{PublishAttempt, publish_once_with_timeout};
use super::{CoreWorker, HeldSource, Io};
use crate::tables::DatasetId;
use crate::worker::health::unix_now_ns;
use crate::worker::nats::prost_encode_bytes;

/// Subject prefix of the `TELEMETRY_DLQ_V1` stream.
pub(super) const TELEMETRY_DLQ_PREFIX: &str = "telemetry.dlq.v1";
const EDGE_DLQ_PREFIX: &str = "telemetry.edge-record-dlq.v1.";
const EDGE_SOURCE_PREFIXES: [&str; 2] = [
    "telemetry.edge-record.v1.",
    "telemetry.edge-record-audit.v1.",
];

const DLQ_ATTEMPT_TIMEOUT: Duration = Duration::from_secs(2);
const DLQ_INITIAL_BACKOFF: Duration = Duration::from_millis(100);
const DLQ_MAX_BACKOFF: Duration = Duration::from_secs(5);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum DlqTarget {
    Telemetry,
    Edge,
}

/// Queued dead-letter publication waiting for retry backoff.
pub(super) struct PendingDlq {
    msg_idx: u32,
    bi: usize,
    stream: String,
    stream_seq: u64,
    consumer_seq: u64,
    subject: String,
    headers: HeaderMap,
    payload: Bytes,
    next_attempt_at: Instant,
    backoff: Duration,
}

/// Computes the next retry sleep strictly clamped inside `deadline`.
/// Returns `None` if `deadline` has already elapsed.
pub(super) fn bounded_retry_sleep(
    backoff: Duration,
    deadline: Option<Instant>,
    now: Instant,
) -> Option<Duration> {
    match deadline {
        Some(d) => {
            let remaining = d.saturating_duration_since(now);
            (!remaining.is_zero()).then(|| backoff.min(remaining))
        }
        None => Some(backoff),
    }
}

/// Maps an edge-record source subject onto its dead-letter subject, keeping
/// the `<lane>.pNN.<contract>.v<version>` tail.
pub(super) fn edge_dlq_subject(source: &str) -> Option<String> {
    EDGE_SOURCE_PREFIXES
        .iter()
        .find_map(|prefix| source.strip_prefix(prefix))
        .filter(|tail| !tail.is_empty())
        .map(|tail| format!("{EDGE_DLQ_PREFIX}{tail}"))
}

impl CoreWorker {
    /// Attempts to dead-letter tracked message `msg_idx` once within
    /// `drain_deadline`. If the DLQ stream is missing or temporarily refuses,
    /// queues the DLQ publish for non-blocking retry so unrelated ingestion,
    /// leases, heartbeats, and shutdown deadlines are never blocked.
    pub(super) async fn dead_letter(
        &mut self,
        io: &mut Io,
        msg_idx: u32,
        target: DlqTarget,
        reason: &str,
        detail: &str,
    ) {
        self.pending_pubs.cancel_message(msg_idx);
        let Some(handle) = self.tracker.mark_dead_lettered(msg_idx) else {
            return;
        };
        let (stream, consumer) = (handle.stream.clone(), handle.consumer.clone());
        let (stream_seq, consumer_seq) = (handle.stream_sequence, handle.consumer_sequence);
        let Some(bi) = self.binding_index(&stream, &consumer) else {
            warn!(%stream, %consumer, "dead letter for an unknown binding");
            return;
        };
        let key = (bi, consumer_seq);
        let Some(source) = self.held.get(&key) else {
            warn!(%stream, stream_seq, "dead letter without its source message");
            return;
        };
        let (subject, headers, payload) =
            build_dead_letter(source, target, &stream, stream_seq, reason, detail);
        let pending = PendingDlq {
            msg_idx,
            bi,
            stream,
            stream_seq,
            consumer_seq,
            subject,
            headers,
            payload,
            next_attempt_at: Instant::now(),
            backoff: DLQ_INITIAL_BACKOFF,
        };
        let deadline = self.drain_deadline;
        if let Some(retry) = self.try_send_dlq(io, pending, deadline).await {
            self.pending_dlqs.push_back(retry);
        }
    }

    /// Advances due queued DLQ retries without sleeping past `deadline`.
    pub(super) async fn advance_dlqs(&mut self, io: &mut Io, deadline: Option<Instant>) {
        if self.pending_dlqs.is_empty() {
            return;
        }
        let now = Instant::now();
        if deadline.is_some_and(|d| now >= d) {
            return;
        }
        let mut remaining = self.pending_dlqs.len();
        let mut requeue = VecDeque::new();
        while remaining > 0 {
            remaining -= 1;
            let Some(item) = self.pending_dlqs.pop_front() else {
                break;
            };
            if deadline.is_some_and(|d| Instant::now() >= d) {
                requeue.push_back(item);
                break;
            }
            if item.next_attempt_at > now {
                requeue.push_back(item);
                continue;
            }
            if let Some(retry) = self.try_send_dlq(io, item, deadline).await {
                requeue.push_back(retry);
            }
        }
        while let Some(item) = self.pending_dlqs.pop_front() {
            requeue.push_back(item);
        }
        self.pending_dlqs = requeue;
    }

    pub(super) fn next_dlq_wake_at(&self) -> Option<Instant> {
        self.pending_dlqs.iter().map(|d| d.next_attempt_at).min()
    }

    async fn try_send_dlq(
        &mut self,
        io: &mut Io,
        item: PendingDlq,
        deadline: Option<Instant>,
    ) -> Option<PendingDlq> {
        let now = Instant::now();
        if deadline.is_some_and(|d| now >= d) {
            return Some(item);
        }
        let outcome = publish_once_with_timeout(
            &io.js,
            item.subject.clone(),
            item.headers.clone(),
            item.payload.clone(),
            DLQ_ATTEMPT_TIMEOUT,
            deadline,
        )
        .await;
        let proof = match outcome {
            PublishAttempt::Acked(ack) => match DlqPubAckProof::from_jetstream_ack(&ack) {
                Ok(proof) => proof,
                Err(err) => {
                    warn!(subject = %item.subject, error = %err, "invalid dead-letter PubAck");
                    return schedule_dlq_retry(item, deadline);
                }
            },
            PublishAttempt::NoStream => {
                warn!(subject = %item.subject, "dead-letter stream missing; retrying non-blocking");
                return schedule_dlq_retry(item, deadline);
            }
            PublishAttempt::Failed(err) => {
                warn!(subject = %item.subject, error = %err, "dead-letter publish failed; retrying non-blocking");
                return schedule_dlq_retry(item, deadline);
            }
            PublishAttempt::TimedOut => {
                warn!(subject = %item.subject, "dead-letter publish timed out; retrying non-blocking");
                return schedule_dlq_retry(item, deadline);
            }
        };

        let handle = self.tracker.take_after_dlq(item.msg_idx, &proof)?;
        self.held.remove(&(item.bi, item.consumer_seq));
        if let Some(session) = self.bindings[item.bi].session.as_mut() {
            session.mark_settled(&handle);
        }
        let mut batcher = AckBatcher::new(io.client.clone(), AckPolicy::Explicit, false);
        let fut = batcher.term_after_dlq(handle, proof);
        let res = match deadline {
            Some(d) => match tokio::time::timeout_at(d.into(), fut).await {
                Ok(r) => r,
                Err(_) => {
                    warn!(stream = %item.stream, stream_seq = item.stream_seq, "+TERM timed out at shutdown deadline");
                    return None;
                }
            },
            None => fut.await,
        };
        if let Err(err) = res {
            warn!(
                stream = %item.stream,
                stream_seq = item.stream_seq,
                error = %err,
                "+TERM after dead letter failed; redelivery will dead-letter it again"
            );
        }
        self.metrics.dead_letters.fetch_add(1, Ordering::Relaxed);
        None
    }
}

fn schedule_dlq_retry(mut item: PendingDlq, deadline: Option<Instant>) -> Option<PendingDlq> {
    let now = Instant::now();
    let delay = bounded_retry_sleep(item.backoff, deadline, now)?;
    item.next_attempt_at = now + delay;
    item.backoff = (item.backoff * 2).min(DLQ_MAX_BACKOFF);
    Some(item)
}

fn build_dead_letter(
    source: &HeldSource,
    target: DlqTarget,
    stream: &str,
    stream_seq: u64,
    reason: &str,
    detail: &str,
) -> (String, HeaderMap, Bytes) {
    let msg = &source.message;
    let msg_id = format!("dlq:{stream}:{stream_seq}");
    let edge = target == DlqTarget::Edge
        || matches!(
            source.dataset,
            DatasetId::EdgeRecord | DatasetId::EdgeRecordAudit | DatasetId::EdgeRecordRecovery
        );
    if edge && let Some(subject) = edge_dlq_subject(msg.subject.as_str()) {
        let mut headers = msg.headers.clone().unwrap_or_default();
        headers.insert("Nats-Msg-Id", msg_id.as_str());
        headers.insert("Sr-Dlq-Reason", sanitize_header(reason).as_str());
        headers.insert("Sr-Dlq-Detail", sanitize_header(detail).as_str());
        headers.insert("Sr-Dlq-Source-Stream", stream);
        headers.insert("Sr-Dlq-Source-Sequence", stream_seq.to_string().as_str());
        return (subject, headers, msg.payload.clone());
    }
    let envelope = DeadLetterEnvelope {
        source_stream: stream.to_owned(),
        source_subject: msg.subject.to_string(),
        source_sequence: stream_seq,
        reason: reason.to_owned(),
        error_detail: detail.to_owned(),
        failed_at_ns: unix_now_ns(),
        headers: msg
            .headers
            .iter()
            .flat_map(|h| h.iter())
            .flat_map(|(k, vs)| {
                vs.iter().map(move |v| HeaderEntry {
                    key: AsRef::<str>::as_ref(k).to_owned(),
                    value: v.as_str().to_owned(),
                })
            })
            .collect(),
        payload: msg.payload.to_vec(),
    };
    let mut headers = HeaderMap::new();
    headers.insert("Nats-Msg-Id", msg_id.as_str());
    let subject = format!("{TELEMETRY_DLQ_PREFIX}.{}", source.dataset.as_str());
    (subject, headers, prost_encode_bytes(&envelope))
}

fn sanitize_header(value: &str) -> String {
    value
        .chars()
        .map(|c| if c == '\r' || c == '\n' { ' ' } else { c })
        .take(512)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn edge_dlq_subject_keeps_the_lane_partition_and_contract() {
        assert_eq!(
            edge_dlq_subject("telemetry.edge-record.v1.bulk.p03.metrics.batch.v1").as_deref(),
            Some("telemetry.edge-record-dlq.v1.bulk.p03.metrics.batch.v1")
        );
        assert_eq!(
            edge_dlq_subject("telemetry.edge-record-audit.v1.bulk.p01.audit.v1").as_deref(),
            Some("telemetry.edge-record-dlq.v1.bulk.p01.audit.v1")
        );
        assert_eq!(edge_dlq_subject("telemetry.edge-record-recovery.v1"), None);
    }

    #[test]
    fn bounded_retry_sleep_never_exceeds_deadline() {
        let now = Instant::now();
        let deadline = now + Duration::from_millis(120);
        assert_eq!(
            bounded_retry_sleep(Duration::from_secs(5), Some(deadline), now),
            Some(Duration::from_millis(120))
        );
        assert_eq!(
            bounded_retry_sleep(Duration::from_secs(5), Some(now), now),
            None
        );
        assert_eq!(
            bounded_retry_sleep(Duration::from_secs(2), None, now),
            Some(Duration::from_secs(2))
        );
    }
}
