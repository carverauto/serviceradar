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

use std::sync::atomic::Ordering;

use async_nats::HeaderMap;
use async_nats::jetstream::consumer::AckPolicy;
use jetstream_pull::{AckBatcher, DlqPubAckProof};
use serviceradar_telemetry_proto::{DeadLetterEnvelope, HeaderEntry};
use tracing::warn;

use super::publish::{Published, publish_until_acked};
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum DlqTarget {
    Telemetry,
    Edge,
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
    /// Dead-letters tracked message `msg_idx`. On shutdown before the copy is
    /// acknowledged the message stays held and is handed back with `-NAK`.
    pub(super) async fn dead_letter(
        &mut self,
        io: &mut Io,
        msg_idx: u32,
        target: DlqTarget,
        reason: &str,
        detail: &str,
    ) {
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
        let max = std::time::Duration::from_secs(5);
        let proof = loop {
            if self
                .drain_deadline
                .is_some_and(|d| std::time::Instant::now() >= d)
            {
                return;
            }
            let publish_fut = publish_until_acked(
                &io.js,
                &self.shutdown_rx,
                subject.clone(),
                headers.clone(),
                payload.clone(),
                max,
            );
            let outcome = match self.drain_deadline {
                Some(d) => match tokio::time::timeout_at(d.into(), publish_fut).await {
                    Ok(res) => res,
                    Err(_) => return,
                },
                None => publish_fut.await,
            };
            match outcome {
                None => return,
                Some(Published::Acked(ack)) => match DlqPubAckProof::from_jetstream_ack(&ack) {
                    Ok(proof) => break proof,
                    Err(err) => warn!(%subject, error = %err, "invalid dead-letter PubAck"),
                },
                Some(Published::NoStream) => {
                    warn!(%subject, "dead-letter stream missing; retrying");
                }
            }
            let mut rx = self.shutdown_rx.clone();
            tokio::select! {
                _ = tokio::time::sleep(max) => {}
                _ = rx.changed() => return,
            }
        };

        let Some(handle) = self.tracker.take_after_dlq(msg_idx, &proof) else {
            return;
        };
        self.held.remove(&key);
        if let Some(session) = self.bindings[bi].session.as_mut() {
            session.mark_settled(&handle);
        }
        let mut batcher = AckBatcher::new(io.client.clone(), AckPolicy::Explicit, false);
        if let Err(err) = batcher.term_after_dlq(handle, proof).await {
            warn!(%stream, stream_seq, error = %err, "+TERM after dead letter failed; redelivery will dead-letter it again");
        }
        self.metrics.dead_letters.fetch_add(1, Ordering::Relaxed);
    }
}

fn build_dead_letter(
    source: &HeldSource,
    target: DlqTarget,
    stream: &str,
    stream_seq: u64,
    reason: &str,
    detail: &str,
) -> (String, HeaderMap, bytes::Bytes) {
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
}
