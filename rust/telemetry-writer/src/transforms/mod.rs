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

//! Sans-I/O transform interface shared across all datasets.
//!
//! Each dataset module under `transforms/` is implemented as a pure function
//! taking a [`MessageView`], worker-local [`ScratchArena`], table sinks,
//! snapshot references, and reusable [`TransformOutputs`].

mod candidates;
#[cfg(test)]
pub(crate) use candidates::{emit_json, seasonal_target};
mod seen;
pub use seen::{PendingSeenKeys, StagedKeys};
pub mod control_signals;
pub mod edge_record;
pub mod events;
pub mod exposure;
pub mod flows;
pub mod ids;
pub mod logs;
pub mod metrics;
pub mod misc;
pub mod otel;
mod rule_record;
#[cfg(test)]
mod unhandled_tests;

pub use ids::{
    LeafSourceInfo, deterministic_uuid_v7, deterministic_uuid_v7_bytes, extract_leaf_source_header,
    format_uuid_bytes_lower, length_prefixed_key_id, md5_digest, otel_span_id_hex,
    otel_trace_id_hex, otlp_attributes_hash_v2, timestamp_ms_from_micros,
};
pub use logs::rules_promo::commit_seen_keys;

use bytes::Bytes;
use serviceradar_telemetry_proto::{Candidate, StateInput};
use snapshot_client::{SnapshotRegistry, snapshots::MAX_CANDIDATE_BYTES};
use thiserror::Error;

use crate::arena::{ArenaError, ScratchArena, TableRowSink};
use crate::tables::DatasetId;

/// Borrowed zero-copy view of one incoming JetStream message.
#[derive(Debug, Clone, Copy)]
pub struct MessageView<'a> {
    pub subject: &'a str,
    pub payload: &'a [u8],
    pub nats_msg_id: Option<&'a str>,
    pub stream: &'a str,
    pub stream_seq: u64,
    pub ingest_identity: &'a str,
    pub ingest_agent_id: &'a str,
    pub ingest_partition: &'a str,
    pub log_schema: Option<&'a str>,
    pub content_type: Option<&'a str>,
    pub otlp_signal: Option<&'a str>,
    pub leaf_source: Option<LeafSourceInfo<'a>>,
    pub late_admission_grant: Option<&'a str>,
    /// Borrowed `Sr-Edge-Transport-Provenance` header (edge records only).
    pub edge_transport_provenance: Option<&'a str>,
    pub reply_to: Option<&'a str>,
    pub ruleset_id: Option<&'a str>,
    pub received_at_us: i64,
}

impl<'a> MessageView<'a> {
    /// Returns `"msg:<Nats-Msg-Id>"` if present, matching `StableId.message_identity/1`.
    #[inline]
    pub fn nats_msg_id_nonempty(&self) -> Option<&'a str> {
        self.nats_msg_id.filter(|s| !s.is_empty())
    }
}

/// Disposition returned by a pure transform for a single message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TransformOutcome {
    /// One or more rows were written to table sinks (and/or outputs queued).
    Stored,
    /// Valid message requiring no storage (e.g. flows without StarRocks, unmatched default).
    AckUnstored,
    /// Permanent decode/validation failure; copy to `TELEMETRY_DLQ_V1` before acking.
    DeadLetter { reason: String, detail: String },
    /// Permanent edge-record failure; copy original bytes/headers to edge DLQ before acking.
    EdgeDeadLetter { reason: String, detail: String },
    /// Transient retry requested (never `+TERM`).
    DeferRetry,
}

/// Outbound NATS publish emitted by a transform (e.g. `addons.records.<addon>.v1`,
/// `serviceradar.horizon.*`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RepublishRequest {
    pub horizon_expires_us: Option<i64>,
    pub subject: String,
    pub payload: Bytes,
    pub headers: Vec<(String, String)>,
}

/// Reusable worker-owned output vectors cleared between messages.
#[derive(Default)]
pub struct TransformOutputs {
    pub processing_time_us: Option<i64>,
    rule_records: [rule_record::RuleRecord; 6],
    promotion_unmapped: String,
    promotion_device: String,
    promotion_metadata: String,
    candidate_pool: Vec<Candidate>,
    candidate_pool_bytes: usize,
    projection: Vec<u8>,
    projected_bytes: usize,
    pub(crate) seasonal_order: Vec<(usize, &'static str)>,
    pub(crate) event_rows: Vec<String>,
    pub(crate) event_count: usize,
    pub(crate) availability_uid: String,
    pub(crate) mtr: Option<misc::MtrBroadcast>,
    pub candidates: Vec<Candidate>,
    pub deferred_candidates: Vec<Candidate>,
    promotion_docs: [String; 4],
    alert_pool: Vec<StateInput>,
    fact_pool: Vec<StateInput>,
    catalog_pool: Vec<StateInput>,
    trace_pool: Vec<StateInput>,
    interface_pool: Vec<StateInput>,
    bgp_pool: Vec<StateInput>,
    host_pool: Vec<StateInput>,
    pub state_inputs: Vec<StateInput>,
    pub republishes: Vec<RepublishRequest>,
    pub unstored_records: u64,
    pub pending_seen_keys: StagedKeys,
}

pub(crate) const MAX_POOLED_OUTPUTS: usize = 4_096;
pub(crate) const MAX_POOL_BYTES: usize = 16 * 1024 * 1024;
pub(crate) const MAX_PENDING_BYTES: usize = 16 * 1024 * 1024;

impl TransformOutputs {
    pub fn with_capacity(cap: usize) -> Self {
        Self {
            processing_time_us: None,
            rule_records: Default::default(),
            promotion_unmapped: String::new(),
            promotion_device: String::new(),
            promotion_metadata: String::new(),
            projection: Vec::new(),
            projected_bytes: 0,
            seasonal_order: Vec::new(),
            candidate_pool_bytes: 0,
            candidate_pool: Vec::with_capacity(cap.min(MAX_POOLED_OUTPUTS)),
            event_rows: Vec::new(),
            event_count: 0,
            availability_uid: String::new(),
            mtr: None,
            candidates: Vec::with_capacity(cap),
            deferred_candidates: Vec::with_capacity(cap / 4),
            promotion_docs: Default::default(),
            alert_pool: Vec::new(),
            fact_pool: Vec::new(),
            catalog_pool: Vec::new(),
            trace_pool: Vec::new(),
            interface_pool: Vec::new(),
            bgp_pool: Vec::new(),
            host_pool: Vec::new(),
            state_inputs: Vec::with_capacity(cap),
            republishes: Vec::with_capacity(cap / 4),
            unstored_records: 0,
            pending_seen_keys: StagedKeys::with_capacity(cap),
        }
    }

    fn observation(
        pool: &mut Vec<StateInput>,
        msg: &MessageView<'_>,
        key: &str,
        family: serviceradar_telemetry_proto::StateFamily,
        payload: impl FnOnce() -> serviceradar_telemetry_proto::state_input::Payload,
    ) -> StateInput {
        let mut input = pool.pop().unwrap_or_else(|| StateInput {
            contract_version: 1,
            family: family as i32,
            idempotency_key: String::with_capacity(256),
            source_stream: String::with_capacity(32),
            source_subject: String::with_capacity(64),
            payload: Some(payload()),
            ..Default::default()
        });
        key.clone_into(&mut input.idempotency_key);
        input.block = u32::from(serviceradar_telemetry_proto::block_for_key(key));
        msg.stream.clone_into(&mut input.source_stream);
        msg.subject.clone_into(&mut input.source_subject);
        input.source_sequence = msg.stream_seq;
        input.received_at_ns = msg.received_at_us.saturating_mul(1_000);
        input
    }

    fn emit_catalog(
        &mut self,
        msg: &MessageView<'_>,
        key_str: &str,
        signal: &str,
        service_name: &str,
        block: Option<u32>,
    ) {
        use serviceradar_telemetry_proto::{
            ServiceCatalogObservation, StateFamily, state_input::Payload,
        };
        let mut input = Self::observation(
            &mut self.catalog_pool,
            msg,
            key_str,
            StateFamily::ServiceCatalog,
            || {
                Payload::ServiceCatalogObservation(ServiceCatalogObservation {
                    signal: String::with_capacity(16),
                    service_names: vec![String::with_capacity(256)],
                    ..Default::default()
                })
            },
        );
        let Some(Payload::ServiceCatalogObservation(obs)) = &mut input.payload else {
            unreachable!()
        };
        if let Some(block) = block {
            input.block = block;
        }
        signal.clone_into(&mut obs.signal);
        service_name.clone_into(&mut obs.service_names[0]);
        obs.seen_at_ns = input.received_at_ns;
        self.state_inputs.push(input);
    }

    pub(crate) fn candidate_len(c: &Candidate) -> usize {
        c.candidate_id.len()
            + [
                &c.rule_id,
                &c.group_key,
                &c.group_values_json,
                &c.signal_type,
                &c.record_id,
                &c.stored_table,
                &c.stored_record_ref,
                &c.seasonal_disposition,
                &c.rule_read_fields_json,
                &c.inline_payload_json,
            ]
            .iter()
            .map(|s| s.len())
            .sum::<usize>()
    }

    pub(crate) fn candidate_bytes(c: &Candidate) -> usize {
        c.candidate_id.capacity()
            + [
                &c.rule_id,
                &c.group_key,
                &c.group_values_json,
                &c.signal_type,
                &c.record_id,
                &c.stored_table,
                &c.stored_record_ref,
                &c.seasonal_disposition,
                &c.rule_read_fields_json,
                &c.inline_payload_json,
            ]
            .iter()
            .map(|s| s.capacity())
            .sum::<usize>()
    }

    pub(crate) fn recycle_candidate(&mut self, candidate: Candidate) {
        let bytes = Self::candidate_bytes(&candidate);
        if self.candidate_pool.len() < MAX_POOLED_OUTPUTS
            && self.candidate_pool_bytes + bytes <= MAX_POOL_BYTES
        {
            self.candidate_pool_bytes += bytes;
            self.candidate_pool.push(candidate);
        }
    }

    pub(crate) fn recycle_deferred(&mut self) {
        while let Some(candidate) = self.deferred_candidates.pop() {
            self.recycle_candidate(candidate);
        }
    }

    pub(crate) fn recycle_input(&mut self, input: StateInput) {
        use serviceradar_telemetry_proto::state_input::Payload;
        match &input.payload {
            Some(Payload::PromotionAlertRequest(_)) => self.alert_pool.push(input),
            Some(Payload::DeviceSnmpFact(_)) => self.fact_pool.push(input),
            Some(Payload::ServiceCatalogObservation(_))
                if self.catalog_pool.len() < MAX_POOLED_OUTPUTS =>
            {
                self.catalog_pool.push(input)
            }
            Some(Payload::TraceSummaryRefreshRequest(_)) => self.trace_pool.push(input),
            Some(Payload::NetflowInterfaceCacheEntry(_)) => self.interface_pool.push(input),
            Some(Payload::BgpRoutingObservation(_)) => self.bgp_pool.push(input),
            Some(Payload::InterfaceHostObservation(_)) => self.host_pool.push(input),
            _ => {}
        }
    }

    pub fn clear(&mut self) {
        while let Some(candidate) = self.candidates.pop() {
            self.recycle_candidate(candidate);
        }
        self.recycle_deferred();
        while let Some(input) = self.state_inputs.pop() {
            self.recycle_input(input);
        }
        self.republishes.clear();
        self.unstored_records = 0;
        self.event_count = 0;
        self.projected_bytes = 0;
        self.availability_uid.clear();
        self.mtr = None;
        self.pending_seen_keys.clear();
        self.seasonal_order.clear();
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.candidates.is_empty()
            && self.deferred_candidates.is_empty()
            && self.state_inputs.is_empty()
            && self.republishes.is_empty()
            && self.pending_seen_keys.is_empty()
    }
}

/// Error returned by a transform when decoding or encoding fails unexpectedly.
#[derive(Debug, Error)]
pub enum TransformError {
    #[error("arena error: {0}")]
    Arena(#[from] ArenaError),

    #[error("invalid payload for {dataset}: {detail}")]
    InvalidPayload {
        dataset: &'static str,
        detail: String,
    },
}

/// Context passed into dataset transforms (read-only snapshots + backend mode).
pub struct TransformContext<'a> {
    pub snapshots: &'a SnapshotRegistry,
    pub starrocks_enabled: bool,
    pub msg_idx: u32,
}

impl<'a> TransformContext<'a> {
    /// Returns the active `candidate_inline_max_bytes` setting (default 512 KiB, min 1 byte).
    #[inline]
    pub fn candidate_inline_max_bytes(&self) -> usize {
        self.snapshots
            .settings
            .load()
            .and_then(|s| s.value.candidate_inline_max_bytes)
            .unwrap_or(MAX_CANDIDATE_BYTES)
    }
}

/// Routes a single message to the dataset's pure transform entrypoint.
pub fn dispatch_dataset(
    dataset: DatasetId,
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    match dataset {
        DatasetId::Logs | DatasetId::SnmpTraps => logs::transform(msg, ctx, arena, sinks, outputs),
        DatasetId::Metrics => metrics::transform(msg, ctx, arena, sinks, outputs),
        DatasetId::OtelMetrics => otel::transform_metrics(msg, ctx, arena, sinks, outputs),
        DatasetId::OtelTraces => otel::transform_traces(msg, ctx, arena, sinks, outputs),
        DatasetId::Flows => flows::transform_flows(msg, ctx, arena, sinks, outputs),
        DatasetId::FlowAttributionObservations => {
            flows::transform_attribution_observations(msg, ctx, arena, sinks, outputs)
        }
        DatasetId::FlowAttributionUpdates => {
            flows::transform_attribution_updates(msg, ctx, arena, sinks, outputs)
        }
        DatasetId::Events | DatasetId::PowerDns => {
            events::transform_events(dataset, msg, ctx, arena, sinks, outputs)
        }
        DatasetId::AxisMqtt => events::transform_axis_mqtt(msg, ctx, arena, sinks, outputs),
        DatasetId::Falco => events::transform_falco(msg, ctx, arena, sinks, outputs),
        DatasetId::RumBeacons => misc::transform_rum_beacons(msg, ctx, arena, sinks, outputs),
        DatasetId::AvailabilityTransitions => {
            misc::transform_availability_transitions(msg, ctx, arena, sinks, outputs)
        }
        DatasetId::Mtr => misc::transform_mtr(msg, ctx, arena, sinks, outputs),
        DatasetId::AdhocScan => misc::transform_adhoc_scan(msg, ctx, arena, sinks, outputs),
        DatasetId::ExposureTransitions => exposure::transform_transitions(msg, ctx, outputs),
        DatasetId::ExposureDimensions => exposure::transform_dimensions(msg, ctx, outputs),
        DatasetId::ExposureSnapshots => exposure::transform_snapshots(msg, ctx, outputs),
        DatasetId::Trivy => control_signals::transform_trivy(msg, ctx, arena, sinks, outputs),
        DatasetId::K8sNodes => {
            control_signals::transform_k8s_nodes(msg, ctx, arena, sinks, outputs)
        }
        DatasetId::K8sPublicEndpoints => {
            control_signals::transform_k8s_public_endpoints(msg, ctx, arena, sinks, outputs)
        }
        DatasetId::BmpRouterState => {
            control_signals::transform_bmp_router_state(msg, ctx, arena, sinks, outputs)
        }
        DatasetId::AnalyticsSignals => {
            control_signals::transform_analytics_signals(msg, ctx, arena, sinks, outputs)
        }
        DatasetId::EdgeRecord | DatasetId::EdgeRecordAudit | DatasetId::EdgeRecordRecovery => {
            edge_record::transform(msg, ctx, arena, sinks, outputs)
        }
        DatasetId::EdgeRecordQuarantine => {
            let summary = edge_record::quarantine_summary(msg.payload);
            tracing::warn!(
                stream = msg.stream,
                subject = msg.subject,
                sequence = msg.stream_seq,
                payload_bytes = msg.payload.len(),
                event_id = summary.event_id.as_deref(),
                origin_principal_id = summary.origin_principal_id.as_deref(),
                record_sha256 = summary.record_sha256.as_str(),
                production_issuer_key_id = summary.production_issuer_key_id.as_deref(),
                reason = summary.reason.as_deref(),
                "edge record held in security quarantine"
            );
            Ok(TransformOutcome::AckUnstored)
        }
        DatasetId::EdgeRecordDlq => Ok(TransformOutcome::AckUnstored),
        DatasetId::Default => {
            if is_expected_ignored_subject(msg.subject) {
                tracing::debug!(
                    stream = msg.stream,
                    subject = msg.subject,
                    sequence = msg.stream_seq,
                    payload_bytes = msg.payload.len(),
                    "default transform skipped expected ignored subject"
                );
            } else {
                tracing::warn!(
                    stream = msg.stream,
                    subject = msg.subject,
                    sequence = msg.stream_seq,
                    payload_bytes = msg.payload.len(),
                    "default transform received unexpected unhandled message"
                );
            }
            Ok(TransformOutcome::AckUnstored)
        }
    }
}

const EXPECTED_IGNORED_SUBJECTS: &[&str] = &[
    "logs.syslog",
    "logs.snmp",
    "logs.otel",
    "events.syslog",
    "events.snmp",
    "snmp.traps",
];

#[inline]
fn is_expected_ignored_subject(subject: &str) -> bool {
    EXPECTED_IGNORED_SUBJECTS.contains(&subject)
}

#[test]
fn output_recycling_retains_at_most_one_queue_of_each_kind() {
    use serviceradar_telemetry_proto::{ServiceCatalogObservation, state_input::Payload};

    let mut out = TransformOutputs::default();
    for _ in 0..4_097 {
        out.candidates.push(Candidate::default());
        out.deferred_candidates.push(Candidate::default());
        out.state_inputs.push(StateInput {
            payload: Some(Payload::ServiceCatalogObservation(
                ServiceCatalogObservation::default(),
            )),
            ..Default::default()
        });
    }
    out.clear();
    assert!(out.is_empty());
    assert_eq!(out.candidate_pool.len(), 4_096);
    assert_eq!(out.catalog_pool.len(), 4_096);
}
