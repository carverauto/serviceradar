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

//! Shared OCSF/log row writers, parsing helpers, and stateful rule candidate routing.

use std::borrow::Cow;

use chrono::DateTime;
use serde_json::{Map, Value};
use serviceradar_rule_index::RecordView;
use serviceradar_telemetry_proto::partition::{
    block_for_partition, candidate_id_v1, virtual_partition_for_pair,
};
use serviceradar_telemetry_proto::{Candidate, StateFamily, StateInput, state_input};
use sha2::{Digest, Sha256};
use sonic_rs::{JsonNumberTrait, JsonType, JsonValueTrait, LazyValue};
use uuid::Uuid;

use crate::arena::{RowError, TableRowSink};
use crate::tables::TableId;
use crate::transforms::ids::encode_hex_lower;
use crate::transforms::logs::candidate_kind;
use crate::transforms::{
    MessageView, TransformContext, TransformOutputs, push_candidate_with_limit,
};

pub(super) const OCSF_ACTIVITY_CREATE: i32 = 1;

/// Fast indexed sink lookup (single bounds + tag check on the hot path).
#[inline]
pub(crate) fn sink_for(sinks: &mut [TableRowSink], table: TableId) -> Option<&mut TableRowSink> {
    let idx = table.index();
    if sinks.get(idx).is_some_and(|s| s.table() == table) {
        return Some(&mut sinks[idx]);
    }
    sinks.iter_mut().find(|s| s.table() == table)
}

/// Parses a UUID string as raw bytes only if it is an RFC 9562 UUIDv7.
#[inline]
pub(crate) fn parse_uuid_v7_bytes(raw: &str) -> Option<[u8; 16]> {
    let bytes = *Uuid::parse_str(raw.trim()).ok()?.as_bytes();
    ((bytes[6] & 0xf0) == 0x70 && (bytes[8] & 0xc0) == 0x80).then_some(bytes)
}

/// Parses an RFC 3339 timestamp or Unix epoch (s/ms/us/ns) into Unix microseconds.
pub(crate) fn parse_timestamp_micros(raw: &str) -> Option<i64> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }
    if let Ok(dt) = DateTime::parse_from_rfc3339(s) {
        return Some(dt.timestamp_micros());
    }
    if let Ok(naive) = chrono::NaiveDateTime::parse_from_str(s, "%Y-%m-%d %H:%M:%S%.f") {
        return Some(naive.and_utc().timestamp_micros());
    }
    if let Ok(naive) = chrono::NaiveDateTime::parse_from_str(s, "%Y-%m-%dT%H:%M:%S%.f") {
        return Some(naive.and_utc().timestamp_micros());
    }
    if let Ok(n) = s.parse::<i64>() {
        return epoch_i64_to_micros(n);
    }
    None
}

/// Converts a positive Unix epoch integer in s/ms/us/ns into microseconds.
#[inline]
pub(crate) fn epoch_i64_to_micros(value: i64) -> Option<i64> {
    if value <= 0 {
        return None;
    }
    let abs = value.unsigned_abs();
    if abs >= 1_000_000_000_000_000_000 {
        // nanoseconds
        Some(value / 1_000)
    } else if abs >= 1_000_000_000_000_000 {
        // microseconds
        Some(value)
    } else if abs >= 1_000_000_000_000 {
        // milliseconds
        value.checked_mul(1_000)
    } else {
        // seconds
        value.checked_mul(1_000_000)
    }
}

/// Parses a `serde_json::Value` timestamp (string or integer/float) into Unix microseconds.
pub(crate) fn parse_value_timestamp_micros(v: &Value) -> Option<i64> {
    match v {
        Value::String(s) => parse_timestamp_micros(s),
        Value::Number(n) => {
            if let Some(i) = n.as_i64() {
                epoch_i64_to_micros(i)
            } else {
                n.as_f64().and_then(|f| epoch_i64_to_micros(f as i64))
            }
        }
        _ => None,
    }
}

/// Parses a borrowed `sonic_rs::LazyValue` timestamp (string or number) into Unix microseconds.
pub(crate) fn parse_lazy_timestamp_micros(v: &LazyValue<'_>) -> Option<i64> {
    match v.get_type() {
        JsonType::String => v.as_str().and_then(parse_timestamp_micros),
        JsonType::Number => {
            let n = v.as_number()?;
            match n.as_i64() {
                Some(i) => epoch_i64_to_micros(i),
                None => n.as_f64().and_then(|f| epoch_i64_to_micros(f as i64)),
            }
        }
        _ => None,
    }
}

#[inline]
pub(crate) fn sha256_hex(bytes: &[u8]) -> [u8; 64] {
    let digest = Sha256::digest(bytes);
    let mut hex = [0u8; 64];
    encode_hex_lower(&digest, &mut hex);
    hex
}

#[inline]
#[allow(dead_code)]
pub(crate) fn json_str_or<'a>(v: Option<&'a Value>, default: &'a str) -> &'a str {
    v.and_then(Value::as_str).unwrap_or(default)
}

#[inline]
pub(crate) fn non_empty_trimmed(s: Option<&str>) -> Option<&str> {
    s.map(str::trim).filter(|t| !t.is_empty())
}

pub(super) fn val_non_empty_str(v: Option<&Value>) -> Option<&str> {
    v.and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

pub(crate) fn severity_name(severity_id: i32) -> &'static str {
    match severity_id {
        0 => "Unknown",
        1 => "Informational",
        2 => "Low",
        3 => "Medium",
        4 => "High",
        5 => "Critical",
        6 => "Fatal",
        _ => "Unknown",
    }
}

pub(super) fn status_name(status_id: i32) -> &'static str {
    match status_id {
        0 => "Unknown",
        1 => "Success",
        2 => "Failure",
        99 => "Other",
        _ => "Unknown",
    }
}

pub(super) fn normalize_raw_utf8(data: &[u8]) -> Cow<'_, str> {
    match std::str::from_utf8(data) {
        Ok(s) => Cow::Borrowed(s),
        Err(_) => {
            // Base64-encode invalid UTF-8 only on the rare non-UTF8 path.
            const TABLE: &[u8; 64] =
                b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
            let mut out = String::with_capacity(data.len().div_ceil(3) * 4);
            for chunk in data.chunks(3) {
                let b0 = chunk[0] as usize;
                let b1 = chunk.get(1).copied().unwrap_or(0) as usize;
                let b2 = chunk.get(2).copied().unwrap_or(0) as usize;
                out.push(TABLE[b0 >> 2] as char);
                out.push(TABLE[((b0 & 0x03) << 4) | (b1 >> 4)] as char);
                if chunk.len() > 1 {
                    out.push(TABLE[((b1 & 0x0f) << 2) | (b2 >> 6)] as char);
                } else {
                    out.push('=');
                }
                if chunk.len() > 2 {
                    out.push(TABLE[b2 & 0x3f] as char);
                } else {
                    out.push('=');
                }
            }
            Cow::Owned(out)
        }
    }
}

/// Complete 34-column OCSF event row ready to stream into `TableId::Events`.
pub(crate) struct EventRowFields<'a> {
    pub id: [u8; 16],
    pub time_us: i64,
    pub class_uid: i32,
    pub category_uid: i32,
    pub type_uid: i32,
    pub activity_id: i32,
    pub severity_id: i32,
    pub severity: Option<&'a str>,
    pub source: Option<&'a str>,
    pub src_endpoint_ip: Option<&'a str>,
    pub firewall_rule_name: Option<&'a str>,
    pub source_type: Option<&'a str>,
    pub message: Option<&'a str>,
    pub activity_name: Option<&'a str>,
    pub status: Option<&'a str>,
    pub status_id: Option<i32>,
    pub log_name: Option<&'a str>,
    pub log_provider: Option<&'a str>,
    pub trace_id: Option<&'a str>,
    pub span_id: Option<&'a str>,
    pub log_level: Option<&'a str>,
    pub metadata_json: &'a str,
    pub unmapped_json: &'a str,
    pub device_json: &'a str,
    pub observables_json: &'a str,
    pub status_code: Option<&'a str>,
    pub status_detail: Option<&'a str>,
    pub log_version: Option<&'a str>,
    pub actor_json: &'a str,
    pub src_endpoint_json: &'a str,
    pub dst_endpoint_json: &'a str,
    pub raw_data: Option<&'a str>,
    pub created_at_us: i64,
    pub event_type: Option<&'a str>,
}

/// Writes all 34 columns of `TableId::Events` in exact `EVENTS_COLUMNS` order.
pub(crate) fn write_event_row(
    sink: &mut TableRowSink,
    msg_idx: u32,
    r: &EventRowFields<'_>,
) -> Result<(), RowError> {
    debug_assert_eq!(sink.table(), TableId::Events);
    sink.begin_row(msg_idx);
    sink.push_uuid(&r.id); // 0 id
    sink.push_timestamp_micros(r.time_us); // 1 time
    sink.push_i32(r.class_uid); // 2 class_uid
    sink.push_i32(r.category_uid); // 3 category_uid
    sink.push_i32(r.type_uid); // 4 type_uid
    sink.push_i32(r.activity_id); // 5 activity_id
    sink.push_i32(r.severity_id); // 6 severity_id
    sink.push_opt_str(r.severity); // 7 severity
    sink.push_opt_str(r.source); // 8 source
    sink.push_opt_str(r.src_endpoint_ip); // 9 src_endpoint_ip
    sink.push_opt_str(r.firewall_rule_name); // 10 firewall_rule_name
    sink.push_opt_str(r.source_type); // 11 source_type
    sink.push_opt_str(r.message); // 12 message
    sink.push_opt_str(r.activity_name); // 13 activity_name
    sink.push_opt_str(r.status); // 14 status
    sink.push_opt_i32(r.status_id); // 15 status_id
    sink.push_opt_str(r.log_name); // 16 log_name
    sink.push_opt_str(r.log_provider); // 17 log_provider
    sink.push_opt_str(r.trace_id); // 18 trace_id
    sink.push_opt_str(r.span_id); // 19 span_id
    sink.push_opt_str(r.log_level); // 20 log_level
    sink.push_json_raw(r.metadata_json); // 21 metadata
    sink.push_json_raw(r.unmapped_json); // 22 unmapped
    sink.push_json_raw(r.device_json); // 23 device
    sink.push_json_raw(r.observables_json); // 24 observables
    sink.push_opt_str(r.status_code); // 25 status_code
    sink.push_opt_str(r.status_detail); // 26 status_detail
    sink.push_opt_str(r.log_version); // 27 log_version
    sink.push_json_raw(r.actor_json); // 28 actor
    sink.push_json_raw(r.src_endpoint_json); // 29 src_endpoint
    sink.push_json_raw(r.dst_endpoint_json); // 30 dst_endpoint
    sink.push_opt_str(r.raw_data); // 31 raw_data
    sink.push_timestamp_micros(r.created_at_us); // 32 created_at
    sink.push_opt_str(r.event_type); // 33 event_type
    sink.end_row()
}

/// Complete 24-column log row ready to stream into `TableId::Logs`.
pub(crate) struct LogRowFields<'a> {
    pub id: [u8; 16],
    pub timestamp_us: i64,
    pub ingest_identity: &'a str,
    pub severity_text: Option<&'a str>,
    pub severity_number: Option<i32>,
    pub body: Option<&'a str>,
    pub service_name: Option<&'a str>,
    pub source: Option<&'a str>,
    pub ingest_agent_id: &'a str,
    pub ingest_partition: &'a str,
    pub trace_id: Option<&'a str>,
    pub span_id: Option<&'a str>,
    pub event_name: Option<&'a str>,
    pub source_ip: Option<&'a str>,
    pub service_version: Option<&'a str>,
    pub observed_timestamp_us: Option<i64>,
    pub trace_flags: Option<i32>,
    pub service_instance: Option<&'a str>,
    pub scope_name: Option<&'a str>,
    pub scope_version: Option<&'a str>,
    pub scope_attributes_json: &'a str,
    pub attributes_json: &'a str,
    pub resource_attributes_json: &'a str,
    pub created_at_us: i64,
}

/// Writes all 24 columns of `TableId::Logs` in exact `LOGS_COLUMNS` order.
pub(crate) fn write_log_row(
    sink: &mut TableRowSink,
    msg_idx: u32,
    r: &LogRowFields<'_>,
) -> Result<(), RowError> {
    debug_assert_eq!(sink.table(), TableId::Logs);
    sink.begin_row(msg_idx);
    sink.push_uuid(&r.id); // 0 id
    sink.push_timestamp_micros(r.timestamp_us); // 1 timestamp
    sink.push_str(r.ingest_identity); // 2 ingest_identity
    sink.push_opt_str(r.severity_text); // 3 severity_text
    sink.push_opt_i32(r.severity_number); // 4 severity_number
    sink.push_opt_str(r.body); // 5 body
    sink.push_opt_str(r.service_name); // 6 service_name
    sink.push_opt_str(r.source); // 7 source
    sink.push_str(r.ingest_agent_id); // 8 ingest_agent_id
    sink.push_str(r.ingest_partition); // 9 ingest_partition
    sink.push_opt_str(r.trace_id); // 10 trace_id
    sink.push_opt_str(r.span_id); // 11 span_id
    sink.push_opt_str(r.event_name); // 12 event_name
    sink.push_opt_str(r.source_ip); // 13 source_ip
    sink.push_opt_str(r.service_version); // 14 service_version
    sink.push_opt_timestamp_micros(r.observed_timestamp_us); // 15 observed_timestamp
    sink.push_opt_i32(r.trace_flags); // 16 trace_flags
    sink.push_opt_str(r.service_instance); // 17 service_instance
    sink.push_opt_str(r.scope_name); // 18 scope_name
    sink.push_opt_str(r.scope_version); // 19 scope_version
    sink.push_json_raw(r.scope_attributes_json); // 20 scope_attributes
    sink.push_json_raw(r.attributes_json); // 21 attributes
    sink.push_json_raw(r.resource_attributes_json); // 22 resource_attributes
    sink.push_timestamp_micros(r.created_at_us); // 23 created_at
    sink.end_row()
}

/// Evaluates stateful alert event rules from the loaded `rule_set` snapshot and
/// pushes matching `Candidate`s into `outputs.candidates` (or
/// `outputs.deferred_candidates` when exceeding `candidate_inline_max_bytes`).
pub(crate) fn emit_event_candidates(
    ctx: &TransformContext<'_>,
    event_id_str: &str,
    event_time_us: i64,
    event_json: &Value,
    stored_table: &str,
    outputs: &mut TransformOutputs,
) {
    let Some(rule_snap) = ctx.snapshots.rule_set.load() else {
        return;
    };
    let view = RecordView::from_event(event_json);
    let matches = rule_snap.value.index.match_event(&view);
    if matches.is_empty() {
        return;
    }

    let max_inline_bytes = ctx.candidate_inline_max_bytes();
    let record_timestamp_ns = event_time_us.saturating_mul(1_000);
    let inline_payload_json = serde_json::to_string(event_json).unwrap_or_default();

    for cand in matches {
        let disposition = if cand.requires_seasonal_disposition {
            match event_json.pointer("/unmapped/anomaly/seasonal_disposition")
                .or_else(|| event_json.pointer("/unmapped/anomaly/state"))
                .and_then(serde_json::Value::as_str)
            {
                Some("suppress" | "suppressed") => continue,
                Some("pass" | "pass_through" | "open" | "anomaly_open" | "anomalous") => "pass",
                _ => "pending",
            }
        } else {
            ""
        };
        let kind = if disposition == "pending" {
            serviceradar_telemetry_proto::CandidateKind::Control
        } else {
            candidate_kind(cand.recovery_match)
        };
        let vp = virtual_partition_for_pair(&cand.rule_id, &cand.group_key);
        let block = u32::from(block_for_partition(vp));
        let candidate_id = candidate_id_v1(&cand.rule_id, event_id_str, kind);
        let group_values_json =
            serde_json::to_string(&cand.group_values).unwrap_or_else(|_| "{}".to_owned());
        let rule_read_fields_json =
            serde_json::to_string(&cand.rule_read_fields).unwrap_or_else(|_| "[]".to_owned());

        push_candidate_with_limit(
            outputs,
            Candidate {
                candidate_id: candidate_id.to_vec(),
                rule_id: cand.rule_id,
                rule_revision: cand.rule_revision,
                kind: kind as i32,
                group_key: cand.group_key,
                group_values_json,
                block,
                virtual_partition: u32::from(vp),
                signal_type: "event".to_owned(),
                metric_violation_increment: 0,
                recovery_match: cand.recovery_match,
                record_id: event_id_str.to_owned(),
                record_timestamp_ns,
                inline_payload_json: inline_payload_json.clone(),
                truncated_to_reference: false,
                stored_table: stored_table.to_owned(),
                stored_record_ref: event_id_str.to_owned(),
                rule_read_fields_json,
                seasonal_disposition: disposition.to_owned(),
            },
            max_inline_bytes,
        );
    }
}

/// Helper to build a `StateInput` envelope.
#[inline]
pub(crate) fn make_state_input(
    msg: &MessageView<'_>,
    family: StateFamily,
    idempotency_key: String,
    block: u32,
    payload: state_input::Payload,
) -> StateInput {
    StateInput {
        family: family as i32,
        contract_version: 1,
        idempotency_key,
        block,
        source_stream: msg.stream.to_owned(),
        source_sequence: msg.stream_seq,
        source_subject: msg.subject.to_owned(),
        received_at_ns: msg.received_at_us.saturating_mul(1_000),
        payload: Some(payload),
    }
}

/// Builds a lightweight JSON representation of an OCSF event for rule matching.
pub(super) fn build_event_match_json(r: &EventRowFields<'_>, id_str: &str) -> Value {
    let mut obj = Map::new();
    obj.insert("id".to_owned(), Value::String(id_str.to_owned()));
    obj.insert("class_uid".to_owned(), Value::from(r.class_uid));
    obj.insert("category_uid".to_owned(), Value::from(r.category_uid));
    obj.insert("type_uid".to_owned(), Value::from(r.type_uid));
    obj.insert("activity_id".to_owned(), Value::from(r.activity_id));
    obj.insert("severity_id".to_owned(), Value::from(r.severity_id));
    if let Some(s) = r.severity {
        obj.insert("severity".to_owned(), Value::String(s.to_owned()));
    }
    if let Some(s) = r.source {
        obj.insert("source".to_owned(), Value::String(s.to_owned()));
    }
    if let Some(s) = r.source_type {
        obj.insert("source_type".to_owned(), Value::String(s.to_owned()));
    }
    if let Some(s) = r.message {
        obj.insert("message".to_owned(), Value::String(s.to_owned()));
    }
    if let Some(s) = r.log_name {
        obj.insert("log_name".to_owned(), Value::String(s.to_owned()));
    }
    if let Some(s) = r.log_provider {
        obj.insert("log_provider".to_owned(), Value::String(s.to_owned()));
    }
    if let Some(s) = r.log_level {
        obj.insert("log_level".to_owned(), Value::String(s.to_owned()));
    }
    if let Some(s) = r.event_type {
        obj.insert("event_type".to_owned(), Value::String(s.to_owned()));
    }
    if let Ok(v) = serde_json::from_str::<Value>(r.metadata_json) {
        obj.insert("metadata".to_owned(), v);
    }
    if let Ok(v) = serde_json::from_str::<Value>(r.device_json) {
        obj.insert("device".to_owned(), v);
    }
    if let Ok(v) = serde_json::from_str::<Value>(r.unmapped_json) {
        obj.insert("unmapped".to_owned(), v);
    }
    Value::Object(obj)
}
