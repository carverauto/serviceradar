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

//! Per-message path: decode/transform into the table sinks, publish derived
//! outputs, then hand the encoded rows directly to the per-table coalescers.

use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

use async_nats::HeaderMap;
use jetstream_pull::{AckBatcher, PulledMessage};
use tracing::warn;

use super::dlq::DlqTarget;
use super::{CoreWorker, HeldSource, Io};
use crate::coalescer::handoff_sinks_to_coalescers;
use crate::tables::DatasetId;
use crate::transforms::{
    MessageView, TransformContext, TransformOutcome, dispatch_dataset, extract_leaf_source_header,
};
use crate::worker::health::unix_now_ns;
use crate::worker::routing::{delivery_dataset, logical_subject};

/// What the transform asked for, after sinks were inspected.
enum Disposition {
    Store,
    DeadLetter(DlqTarget, String, String),
    Retry,
}

impl CoreWorker {
    pub(super) async fn ingest(&mut self, io: &mut Io, bi: usize, mut pulled: PulledMessage) {
        pulled.handle.binding_idx = Some(bi);
        let block = self.bindings[bi].lease_block_id;
        if block.is_some_and(|id| !self.leases.holds_block(id)) {
            self.handback.push(pulled.handle);
            return;
        }
        let handle = &pulled.handle;
        let received_at_us =
            published_us_from_reply(handle.reply.as_str()).unwrap_or_else(|| unix_now_ns() / 1_000);
        let message = &pulled.message;
        let mut logical = crate::transforms::logs::wire::StackStr::<1024>::new();
        let raw = message.subject.as_str();
        let normalized = logical_subject(raw, &mut logical);
        let subject = normalized.as_ref();
        let binding = self.bindings[bi].binding.dataset;
        let content_type = header(message.headers.as_ref(), "Content-Type");
        let otlp_signal = header(message.headers.as_ref(), "Sr-Otlp-Signal");
        let route = {
            let settings = matches!(binding, DatasetId::Logs | DatasetId::Events)
                .then(|| self.snapshots.settings.load())
                .flatten();
            delivery_dataset(
                binding,
                raw,
                subject,
                content_type,
                otlp_signal,
                pulled.retry_attempt(),
                settings.as_ref().map(|s| &s.value),
            )
        };
        let routed = route.as_ref().copied().unwrap_or(binding);
        let dataset = if self.active.contains(&routed) {
            routed
        } else {
            DatasetId::Default
        };

        if dataset == DatasetId::EdgeRecordQuarantine {
            self.metrics.quarantined.fetch_add(1, Ordering::Relaxed);
        }
        self.arena.reset_scratch();
        self.outputs.clear();
        let disposition = {
            let headers = message.headers.as_ref();
            let view = MessageView {
                subject,
                payload: &message.payload,
                nats_msg_id: header(headers, "Nats-Msg-Id"),
                stream: self.bindings[bi].binding.stream,
                stream_seq: handle.stream_sequence,
                ingest_identity: header(headers, "Sr-Ingest-Identity").unwrap_or(""),
                ingest_agent_id: header(headers, "Sr-Agent-Id").unwrap_or(""),
                ingest_partition: header(headers, "Sr-Partition").unwrap_or(""),
                log_schema: header(headers, "Sr-Log-Schema"),
                content_type,
                otlp_signal,
                leaf_source: headers.and_then(|h| {
                    extract_leaf_source_header(h.iter().flat_map(|(k, vs)| {
                        vs.iter()
                            .map(move |v| (AsRef::<str>::as_ref(k), v.as_str()))
                    }))
                }),
                late_admission_grant: header(headers, "Sr-Edge-Late-Admission-Grant"),
                edge_transport_provenance: header(headers, "Sr-Edge-Transport-Provenance"),
                reply_to: Some(handle.reply.as_str()),
                ruleset_id: header(headers, "Sr-Ruleset-Id"),
                received_at_us,
            };
            if view.leaf_source.is_some() {
                self.metrics
                    .leaf_source_messages
                    .fetch_add(1, Ordering::Relaxed);
            }
            let ctx = TransformContext {
                snapshots: &self.snapshots,
                starrocks_enabled: self.starrocks,
                msg_idx: 0,
            };
            let result = match route {
                Err(outcome) => Ok(outcome),
                Ok(_) => dispatch_dataset(
                    dataset,
                    &view,
                    &ctx,
                    &mut self.arena,
                    &mut self.sinks,
                    &mut self.outputs,
                ),
            };
            if headers.is_some() {
                for state in &mut self.outputs.state_inputs {
                    if let Some(
                        serviceradar_telemetry_proto::state_input::Payload::EdgeRecordLedgerInput(
                            input,
                        ),
                    ) = &mut state.payload
                    {
                        input.headers = headers
                            .into_iter()
                            .flat_map(|h| h.iter())
                            .flat_map(|(key, values)| {
                                values.iter().map(move |value| {
                                    serviceradar_telemetry_proto::HeaderEntry {
                                        key: AsRef::<str>::as_ref(key).to_owned(),
                                        value: value.as_str().to_owned(),
                                    }
                                })
                            })
                            .collect();
                    }
                }
            }
            let unstored = match &result {
                Ok(TransformOutcome::AckUnstored)
                    if !matches!(
                        dataset,
                        DatasetId::Flows
                            | DatasetId::FlowAttributionObservations
                            | DatasetId::FlowAttributionUpdates
                    ) =>
                {
                    self.outputs.unstored_records.max(1)
                }
                Ok(TransformOutcome::Stored | TransformOutcome::AckUnstored) => {
                    self.outputs.unstored_records
                }
                _ => 0,
            };
            if unstored > 0 {
                let mut counts = self.metrics.unstored.lock().unwrap();
                if let Some(count) = counts.get_mut(dataset.as_str()) {
                    *count += unstored;
                } else {
                    counts.insert(dataset.as_str().to_owned(), unstored);
                }
            }
            let disposition = classify(result, self.sinks.iter().any(|s| !s.rejected().is_empty()));
            if matches!(disposition, Disposition::Store)
                && super::seasonal::needed(&self.outputs)
                && {
                    let limit = Duration::from_millis(500);
                    let deadline =
                        Instant::now() + self.leases.remaining().unwrap_or(limit).min(limit);
                    let lookup = super::seasonal::resolve(&mut self.outputs, &io.client, deadline);
                    super::acks::broker_wait(
                        &mut self.bindings,
                        &mut self.shutdown_rx,
                        false,
                        deadline,
                        lookup,
                    )
                    .await
                        != Some(Ok(()))
                }
            {
                tracing::warn!("seasonal lookup unavailable, retrying delivery");
                Disposition::Retry
            } else {
                disposition
            }
        };

        if block.is_some_and(|id| !self.leases.holds_block(id)) {
            self.clear_sinks();
            self.outputs.clear();
            self.handback.push(pulled.handle);
            return;
        }
        match disposition {
            Disposition::Retry => {
                self.clear_sinks();
                self.outputs.clear();
                let state = &mut self.bindings[bi];
                if state.binding.block_leased {
                    state
                        .session
                        .as_mut()
                        .expect("active pull")
                        .requeue_ordered(pulled);
                } else {
                    self.retry_later(io, bi, pulled.handle).await;
                }
            }
            Disposition::DeadLetter(target, reason, detail) => {
                self.clear_sinks();
                self.outputs.clear();
                let key = (bi, handle.consumer_sequence);
                let msg_idx = self.tracker.register(pulled.handle);
                self.held.insert(
                    key,
                    HeldSource {
                        message: pulled.message,
                        dataset,
                    },
                );
                self.dead_letter(msg_idx, target, &reason, &detail);
            }
            Disposition::Store => {
                let key = (bi, handle.consumer_sequence);
                let msg_idx = self.tracker.register(pulled.handle);
                self.held.insert(
                    key,
                    HeldSource {
                        message: pulled.message,
                        dataset,
                    },
                );
                let now = Instant::now();
                for idx in 0..self.sinks.len() {
                    if self.sinks[idx].row_count() > 0 {
                        self.include_source(self.sinks[idx].table().index(), dataset);
                    }
                }
                let loads = handoff_sinks_to_coalescers(
                    dataset,
                    msg_idx,
                    &mut self.sinks,
                    &mut self.coalescers,
                    &mut self.outputs,
                    now,
                );
                self.tracker.add_table_loads(msg_idx, loads);
                if !self.outputs.is_empty() {
                    self.queue_outputs(msg_idx, loads);
                    self.advance_publications(io, self.drain_deadline).await;
                }
                self.tracker.seal(msg_idx);
            }
        }
    }

    fn clear_sinks(&mut self) {
        for sink in &mut self.sinks {
            sink.clear_reuse();
        }
    }

    /// Hands a delivery back with the transient back-off ladder; never `+TERM`.
    async fn retry_later(&mut self, io: &mut Io, bi: usize, handle: jetstream_pull::AckHandle) {
        let state = &mut self.bindings[bi];
        let mut batcher = AckBatcher::new(
            io.client.clone(),
            async_nats::jetstream::consumer::AckPolicy::Explicit,
            false,
        );
        let settle = clone_handle(&handle);
        let delay = state.consumer.as_ref().and_then(|consumer| {
            let config = consumer.config();
            (!config.immediate_retry).then(|| config.retry_delay(handle.retry_attempt()))
        });
        let deadline = self
            .lease_deadline(Some(Instant::now() + Duration::from_secs(1)))
            .unwrap();
        let send = async {
            match delay {
                Some(delay) => batcher.send_backoff_nak(handle, delay).await,
                None => batcher.send_immediate_nak(handle).await,
            }
        };
        let result = super::acks::broker_wait(
            &mut self.bindings,
            &mut self.shutdown_rx,
            false,
            deadline,
            send,
        )
        .await;
        if result.is_none() && self.shutting_down() {
            self.handback.push(settle);
            return;
        }
        let state = &mut self.bindings[bi];
        if let Some(session) = state.session.as_mut() {
            session.mark_settled(&settle);
        }
        match result {
            Some(Ok(())) => {
                self.metrics.messages_naked.fetch_add(1, Ordering::Relaxed);
            }
            Some(Err(err)) => warn!(consumer = %state.durable, error = %err, "retry -NAK failed"),
            None => warn!(consumer = %state.durable, "retry -NAK timed out"),
        }
    }
}

/// Extracts the immutable broker `published` timestamp (in Unix microseconds)
/// directly from an ADR-15 `$JS.ACK.` reply subject, avoiding `time`/`chrono`
/// backend coupling and per-message allocations.
///
/// - v1 (7 tokens after `$JS.ACK.`): `<stream>.<consumer>.<del>.<sseq>.<cseq>.<published_ns>.<pending>`
/// - v2 (9+ tokens after `$JS.ACK.`): `<domain>.<acc>.<stream>.<consumer>.<del>.<sseq>.<cseq>.<published_ns>.<pending>[...]`
pub(super) fn published_us_from_reply(reply: &str) -> Option<i64> {
    let rest = reply.strip_prefix("$JS.ACK.")?;
    let mut tokens = [None; 10];
    let mut count = 0usize;
    for (slot, tok) in tokens.iter_mut().zip(rest.split('.')) {
        *slot = Some(tok);
        count += 1;
    }
    let idx = if count >= 9 {
        7
    } else if count == 7 {
        5
    } else {
        return None;
    };
    let nanos: i128 = tokens[idx]?.parse().ok()?;
    let micros = nanos / 1_000;
    (micros > 0).then(|| i64::try_from(micros).ok()).flatten()
}

fn classify(
    result: Result<TransformOutcome, crate::transforms::TransformError>,
    rows_rejected: bool,
) -> Disposition {
    match result {
        Err(err) => Disposition::DeadLetter(
            DlqTarget::Telemetry,
            "transform_error".to_owned(),
            err.to_string(),
        ),
        Ok(TransformOutcome::DeadLetter { reason, detail }) => {
            Disposition::DeadLetter(DlqTarget::Telemetry, reason, detail)
        }
        Ok(TransformOutcome::EdgeDeadLetter { reason, detail }) => {
            Disposition::DeadLetter(DlqTarget::Edge, reason, detail)
        }
        Ok(TransformOutcome::DeferRetry) => Disposition::Retry,
        Ok(TransformOutcome::Stored | TransformOutcome::AckUnstored) if rows_rejected => {
            Disposition::DeadLetter(
                DlqTarget::Telemetry,
                "row_encode_error".to_owned(),
                "a row could not be encoded for its table".to_owned(),
            )
        }
        Ok(TransformOutcome::Stored | TransformOutcome::AckUnstored) => Disposition::Store,
    }
}

/// Case-insensitive first value of header `name`, borrowed from the message.
pub(super) fn header<'a>(headers: Option<&'a HeaderMap>, name: &str) -> Option<&'a str> {
    headers?
        .iter()
        .find(|(k, _)| AsRef::<str>::as_ref(*k).eq_ignore_ascii_case(name))
        .and_then(|(_, values)| values.first())
        .map(|v| v.as_str())
}

pub(super) fn clone_handle(h: &jetstream_pull::AckHandle) -> jetstream_pull::AckHandle {
    let mut copy = jetstream_pull::AckHandle::from_parts(
        h.reply.clone(),
        h.stream.clone(),
        h.consumer.clone(),
        h.stream_sequence,
        h.consumer_sequence,
        h.delivered,
        h.byte_len,
        h.ack_policy,
    );
    copy.binding_idx = h.binding_idx;
    copy
}

#[cfg(test)]
mod tests {
    use super::published_us_from_reply;

    #[test]
    fn parses_broker_published_timestamp_from_v1_and_v2_ack_replies() {
        assert_eq!(
            published_us_from_reply("$JS.ACK.events.LOGS.1.42.42.1768478401000000000.0"),
            Some(1_768_478_401_000_000)
        );
        assert_eq!(
            published_us_from_reply(
                "$JS.ACK._.acc01.events.LOGS.1.42.42.1768478402500000000.3.tok"
            ),
            Some(1_768_478_402_500_000)
        );
        assert_eq!(published_us_from_reply("$JS.ACK.events.c.1.1.1.0.0"), None);
        assert_eq!(published_us_from_reply("not-a-js-ack"), None);
    }
}
