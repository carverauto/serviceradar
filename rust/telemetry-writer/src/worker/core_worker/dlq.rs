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
    stream: std::sync::Arc<str>,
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
    pub(super) fn dead_letter(
        &mut self,
        msg_idx: u32,
        target: DlqTarget,
        reason: &str,
        detail: &str,
    ) {
        let Some(state) = self
            .tracker
            .get(msg_idx)
            .filter(|state| !state.dead_lettered)
        else {
            return;
        };
        let handle = &state.handle;
        let (stream, consumer) = (handle.stream.clone(), handle.consumer.clone());
        let (stream_seq, consumer_seq) = (handle.stream_sequence, handle.consumer_sequence);
        let Some(bi) = self.binding_index(handle) else {
            warn!(%stream, %consumer, "dead letter for an unknown binding");
            return;
        };
        let key = (bi, consumer_seq);
        let Some(source) = self.held.get(&key) else {
            warn!(%stream, stream_seq, "dead letter without its source message");
            return;
        };
        let (subject, headers, payload) = build_dead_letter(source, target, handle, reason, detail);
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
        self.pending_pubs.cancel_message(msg_idx);
        self.tracker.mark_dead_lettered(msg_idx);
        self.pending_dlqs.push_back(pending);
    }

    pub(super) fn advance_dlqs(&mut self, io: &Io, deadline: Option<Instant>) {
        let deadline = self.lease_deadline(deadline);
        while self.notifications.try_join_next().is_some() {}
        while let Some(result) = self.dlq_tasks.try_join_next() {
            let (item, proof) = result.expect("DLQ task failed");
            if let Some(proof) = proof {
                if let Some(handle) = self.tracker.take_after_dlq(item.msg_idx, &proof) {
                    self.held.remove(&(item.bi, item.consumer_seq));
                    if let Some(session) = self.bindings[item.bi].session.as_mut() {
                        session.mark_settled(&handle);
                    }
                    self.metrics.dead_letters.fetch_add(1, Ordering::Relaxed);
                }
            } else if let Some(retry) = schedule_dlq_retry(item, deadline) {
                self.pending_dlqs.push_back(retry);
            }
        }
        for _ in 0..self.pending_dlqs.len() {
            let now = Instant::now();
            if self.dlq_tasks.len() >= 32 || deadline.is_some_and(|d| now >= d) {
                break;
            }
            let Some(item) = self.pending_dlqs.pop_front() else {
                break;
            };
            if item.next_attempt_at > now {
                self.pending_dlqs.push_back(item);
                continue;
            }
            let Some(state) = self.tracker.get(item.msg_idx) else {
                continue;
            };
            let handle = super::ingest::clone_handle(&state.handle);
            let js = io.js.clone();
            let client = io.client.clone();
            self.dlq_tasks.spawn_local(async move {
                let result = publish_once_with_timeout(
                    &js, item.subject.clone(), item.headers.clone(), item.payload.clone(),
                    DLQ_ATTEMPT_TIMEOUT, deadline,
                ).await;
                let proof = match result {
                    PublishAttempt::Acked(ack) => DlqPubAckProof::from_jetstream_ack(&ack).ok(),
                    _ => None,
                };
                if let Some(proof) = &proof {
                    let mut batcher = AckBatcher::new(client, AckPolicy::Explicit, false);
                    let limit = bounded_retry_sleep(DLQ_ATTEMPT_TIMEOUT, deadline, Instant::now());
                    let Some(limit) = limit else { return (item, None) };
                    let settle = async {
                        if item.subject.starts_with(EDGE_DLQ_PREFIX) {
                            batcher.queue_ack(handle);
                            batcher.flush().await.map(|_| ())
                        } else {
                            batcher.term_after_dlq(handle, proof.clone()).await
                        }
                    };
                    if !matches!(tokio::time::timeout(limit, settle).await, Ok(Ok(_))) {
                        warn!(stream = %item.stream, stream_seq = item.stream_seq, "DLQ settlement failed");
                        return (item, None);
                    }
                } else {
                    warn!(subject = %item.subject, "DLQ publish unconfirmed");
                }
                (item, proof)
            });
        }
    }

    pub(super) fn next_dlq_wake_at(&self) -> Option<Instant> {
        self.pending_dlqs.iter().map(|d| d.next_attempt_at).min()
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
    handle: &jetstream_pull::AckHandle,
    reason: &str,
    detail: &str,
) -> (String, HeaderMap, Bytes) {
    let stream = handle.stream.as_ref();
    let stream_seq = handle.stream_sequence;
    let msg = &source.message;
    let msg_id = format!("dlq:{stream}:{stream_seq}");
    let edge = target == DlqTarget::Edge
        || matches!(
            source.dataset,
            DatasetId::EdgeRecord | DatasetId::EdgeRecordAudit | DatasetId::EdgeRecordRecovery
        );
    if edge && let Some(mut subject) = edge_dlq_subject(msg.subject.as_str()) {
        let mut headers = HeaderMap::new();
        for (key, values) in msg.headers.iter().flat_map(|h| h.iter()) {
            let lower = AsRef::<str>::as_ref(key).to_ascii_lowercase();
            if lower == "nats-msg-id" {
                if let Some(id) = values.first() {
                    headers.insert("Sr-Edge-Dlq-Source-Msg-Id", id.as_str());
                }
            } else if !lower.starts_with("nats-") && !lower.starts_with("sr-edge-dlq-") {
                for value in values {
                    headers.append(key.clone(), value.clone());
                }
            }
        }
        if let Some((contract, version, event, agent)) =
            crate::transforms::edge_record::dead_letter_identity(&msg.payload)
        {
            let token = contract
                .split(|c: char| !c.is_ascii_alphanumeric() && !matches!(c, '_' | '-'))
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join("_")
                .to_ascii_lowercase();
            let token = token.trim_matches('_');
            let token = if token.is_empty() { "unknown" } else { token };
            subject.push_str(&format!(".{token}.v{version}"));
            headers.insert(
                "Sr-Edge-Dlq-Contract",
                sanitize_header(&format!("{contract}/{version}")).as_str(),
            );
            headers.insert("Sr-Edge-Dlq-Event-Id", event.as_str());
            headers.insert("Sr-Edge-Dlq-Agent-Id", sanitize_header(&agent).as_str());
        } else {
            subject.push_str(".unknown.v0");
        }
        let lane = subject[EDGE_DLQ_PREFIX.len()..]
            .split('.')
            .next()
            .unwrap_or_default();
        let expected = format!("TELEMETRY_EDGE_RECORD_DLQ_V1_{}", lane.to_ascii_uppercase());
        let now = chrono::Utc::now().to_rfc3339();
        headers.insert("Nats-Expected-Stream", expected.as_str());
        headers.insert(
            "Nats-Msg-Id",
            format!("edge-dlq:{stream}:{stream_seq}").as_str(),
        );
        headers.insert("Sr-Edge-Dlq-Version", "1");
        headers.insert("Sr-Edge-Dlq-Source-Subject", msg.subject.as_str());
        headers.insert("Sr-Edge-Dlq-Reason", sanitize_header(reason).as_str());
        headers.insert(
            "Sr-Edge-Dlq-Reason-Detail",
            sanitize_header(detail).as_str(),
        );
        headers.insert("Sr-Edge-Dlq-Source-Stream", stream);
        headers.insert(
            "Sr-Edge-Dlq-Source-Sequence",
            stream_seq.to_string().as_str(),
        );
        headers.insert(
            "Sr-Edge-Dlq-Attempts",
            handle.delivered.to_string().as_str(),
        );
        headers.insert("Sr-Edge-Dlq-First-Failed-At", now.as_str());
        headers.insert("Sr-Edge-Dlq-Last-Failed-At", now.as_str());
        if let Some(stored) = super::ingest::published_us_from_reply(handle.reply.as_str())
            .and_then(chrono::DateTime::from_timestamp_micros)
        {
            headers.insert("Sr-Edge-Dlq-Stored-At", stored.to_rfc3339().as_str());
        }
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
