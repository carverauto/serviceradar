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

//! Thread-local rule-index cache, promotion/stateful alert candidate routing,
//! and bounded worker-local state-input deduplication.

use std::cell::RefCell;
use std::sync::Arc;

use serde_json::{Map, Value};
use serviceradar_rule_index::{
    CompiledRuleIndex, PromotionMatch, PromotionRule, RecordView, RuleSetSnapshot, Signal,
    StatefulRule,
};
use serviceradar_telemetry_proto::{
    Candidate, CandidateKind, PromotionAlertRequest, StateFamily, StateInput, block_for_key,
    block_for_pair, candidate_id_v1, fire_key_uuidv7, state_input, virtual_partition_for_pair,
};
use snapshot_client::RuleSetSnapshot as ClientRuleSetSnapshot;

use crate::arena::{RowError, TableRowSink};
use crate::coalescer::{DEFAULT_SEEN_SET_CAPACITY, SeenSet};
use crate::tables::TableId;
use crate::transforms::ids::{deterministic_uuid_v7_bytes, timestamp_ms_from_micros};
use crate::transforms::{MessageView, TransformContext, TransformOutputs};

use super::wire;

#[inline]
pub(crate) fn block_for_key_u8(key: &str) -> u8 {
    block_for_key(key)
}

/// Maps a rule-index match to its candidate kind: a recovery match is
/// published as `RecoveryMatch`, never as a firing `Match`.
#[inline]
pub(crate) fn candidate_kind(recovery_match: bool) -> CandidateKind {
    if recovery_match {
        CandidateKind::RecoveryMatch
    } else {
        CandidateKind::Match
    }
}

// ---------------------------------------------------------------------------
// Thread-local compiled caches for rule-index and Zen bundles (cold paths)
// ---------------------------------------------------------------------------

struct CachedRuleIndex {
    raw_payload: Arc<[u8]>,
    index: Option<CompiledRuleIndex>,
}

thread_local! {
    static RULE_INDEX_CACHE: RefCell<Option<CachedRuleIndex>> = const { RefCell::new(None) };
    static STATE_INPUT_SEEN: RefCell<Option<SeenSet>> = const { RefCell::new(None) };
}

/// Computes the stable 64-bit hash key used for `STATE_INPUT_SEEN` staging.
#[inline]
pub(crate) fn seen_key_for(key: &str) -> u64 {
    let mut h = 0xcbf2_9ce4_8422_2325u64;
    for &b in key.as_bytes() {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x100_0000_01b3);
    }
    // splitmix64 avalanche finalizer (zero heap allocations).
    h = (h ^ (h >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    h = (h ^ (h >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    h ^ (h >> 31)
}

/// Checks whether `key` is already committed in `STATE_INPUT_SEEN` or staged in
/// `outputs.pending_seen_keys`. When new, stages the key hash in
/// `outputs.pending_seen_keys` without mutating `STATE_INPUT_SEEN`; callers
/// MUST call [`commit_seen_keys`] only after the state input receives a PubAck.
pub(crate) fn mark_state_input_seen(key: &str, outputs: &mut TransformOutputs) -> bool {
    let key_hash = seen_key_for(key);
    if outputs.pending_seen_keys.contains(&key_hash) {
        return false;
    }
    let already_committed = STATE_INPUT_SEEN.with(|cell| {
        let guard = cell.borrow();
        guard.as_ref().is_some_and(|seen| seen.contains(key_hash))
    });
    if already_committed {
        return false;
    }
    outputs.pending_seen_keys.push(key_hash);
    true
}

/// Commits staged `SeenSet` deduplication keys into the thread-local
/// `STATE_INPUT_SEEN` set after successful publication PubAck.
pub fn commit_seen_keys(keys: &[u64]) {
    if keys.is_empty() {
        return;
    }
    STATE_INPUT_SEEN.with(|cell| {
        let mut guard = cell.borrow_mut();
        let seen = guard.get_or_insert_with(|| SeenSet::new(DEFAULT_SEEN_SET_CAPACITY));
        for &k in keys {
            let _ = seen.insert_key(k);
        }
    });
}

pub(crate) fn with_compiled_rule_index<R>(
    snap: &ClientRuleSetSnapshot,
    f: impl FnOnce(&CompiledRuleIndex) -> R,
) -> Option<R> {
    if snap.stateful_rules.is_empty()
        && snap.promotion_rules.is_empty()
        && snap.event_rules.is_empty()
        && snap.metric_rules.is_empty()
        && snap.log_rules.is_empty()
    {
        return None;
    }
    RULE_INDEX_CACHE.with(|cell| {
        let mut cache = cell.borrow_mut();
        let needs_rebuild = !matches!(
            cache.as_ref(),
            Some(c) if Arc::ptr_eq(&c.raw_payload, &snap.raw_payload)
        );
        if needs_rebuild {
            let compiled = compile_rule_snapshot(snap);
            *cache = Some(CachedRuleIndex {
                raw_payload: Arc::clone(&snap.raw_payload),
                index: compiled,
            });
        }
        cache.as_ref().and_then(|c| c.index.as_ref()).map(f)
    })
}

fn compile_rule_snapshot(snap: &ClientRuleSetSnapshot) -> Option<CompiledRuleIndex> {
    if let Ok(parsed) = serde_json::from_slice::<RuleSetSnapshot>(&snap.raw_payload)
        && (!parsed.event_rules.is_empty()
            || !parsed.metric_rules.is_empty()
            || !parsed.log_rules.is_empty()
            || (snap.stateful_rules.is_empty() && !parsed.promotion_rules.is_empty()))
    {
        return CompiledRuleIndex::compile(parsed).ok();
    }
    let mut converted = RuleSetSnapshot::default();
    for raw in &snap.stateful_rules {
        if let Ok(rule) = serde_json::from_value::<StatefulRule>(raw.clone()) {
            match rule.signal {
                Signal::Event => converted.event_rules.push(rule),
                Signal::Metric => converted.metric_rules.push(rule),
                Signal::Log => converted.log_rules.push(rule),
            }
        }
    }
    for raw in &snap.promotion_rules {
        if let Ok(rule) = serde_json::from_value::<PromotionRule>(raw.clone()) {
            converted.promotion_rules.push(rule);
        }
    }
    if converted.event_rules.is_empty()
        && converted.metric_rules.is_empty()
        && converted.log_rules.is_empty()
        && converted.promotion_rules.is_empty()
    {
        return None;
    }
    CompiledRuleIndex::compile(converted).ok()
}

// ---------------------------------------------------------------------------
// Promotion & stateful alert candidate routing
// ---------------------------------------------------------------------------

#[allow(clippy::too_many_arguments)]
pub(super) fn evaluate_log_rules(
    snap: &ClientRuleSetSnapshot,
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
    log_uuid: &[u8; 16],
    timestamp_us: i64,
    severity_number: Option<i32>,
    severity_text: Option<&str>,
    body: Option<&str>,
    service_name: Option<&str>,
    source: Option<&str>,
    source_ip: Option<&str>,
    trace_id: Option<&str>,
    span_id: Option<&str>,
    device_uid: Option<&str>,
    mut attrs: Value,
    resource_attrs: Value,
) -> Result<(), RowError> {
    let mut log_id_buf = [0u8; 36];
    crate::transforms::ids::format_uuid_bytes_lower(log_uuid, &mut log_id_buf);
    let log_id = std::str::from_utf8(&log_id_buf).unwrap_or("");

    // Ensure `attributes.serviceradar.ingest.subject` is visible to rule-index.
    if let Value::Object(ref mut m) = attrs {
        let ingest = m
            .entry("serviceradar.ingest".to_owned())
            .or_insert_with(|| Value::Object(Map::new()));
        if let Value::Object(im) = ingest {
            im.entry("subject".to_owned())
                .or_insert_with(|| Value::String(msg.subject.to_owned()));
        }
    }

    let mut rec = Map::new();
    rec.insert("id".to_owned(), Value::String(log_id.to_owned()));
    rec.insert("timestamp_us".to_owned(), Value::from(timestamp_us));
    if let Some(n) = severity_number {
        rec.insert("severity_number".to_owned(), Value::from(n));
    }
    if let Some(t) = severity_text {
        rec.insert("severity_text".to_owned(), Value::String(t.to_owned()));
    }
    if let Some(b) = body {
        rec.insert("body".to_owned(), Value::String(b.to_owned()));
    }
    if let Some(s) = service_name {
        rec.insert("service_name".to_owned(), Value::String(s.to_owned()));
    }
    if let Some(s) = source {
        rec.insert("source".to_owned(), Value::String(s.to_owned()));
    }
    if let Some(ip) = source_ip {
        rec.insert("source_ip".to_owned(), Value::String(ip.to_owned()));
    }
    if let Some(d) = device_uid {
        rec.insert("device_uid".to_owned(), Value::String(d.to_owned()));
    }
    rec.insert("attributes".to_owned(), attrs);
    rec.insert("resource_attributes".to_owned(), resource_attrs);
    let rec_val = Value::Object(rec);
    let view = RecordView::from_log(&rec_val);

    let Some(match_out) = with_compiled_rule_index(snap, |idx| idx.match_log(&view)) else {
        return Ok(());
    };

    // Emit stateful alert candidates.
    let max_inline_bytes = ctx.candidate_inline_max_bytes();
    for cand in match_out.candidates {
        let vp = virtual_partition_for_pair(&cand.rule_id, &cand.group_key);
        let block = block_for_pair(&cand.rule_id, &cand.group_key);
        let kind = candidate_kind(cand.recovery_match);
        let cid = candidate_id_v1(&cand.rule_id, log_id, kind);
        let group_values_json =
            serde_json::to_string(&cand.group_values).unwrap_or_else(|_| "{}".to_owned());
        let read_fields_json =
            serde_json::to_string(&cand.rule_read_fields).unwrap_or_else(|_| "[]".to_owned());
        let inline_payload_json =
            serde_json::to_string(&rec_val).unwrap_or_else(|_| "{}".to_owned());
        crate::transforms::push_candidate_with_limit(
            outputs,
            Candidate {
                candidate_id: cid.to_vec(),
                rule_id: cand.rule_id,
                rule_revision: cand.rule_revision,
                kind: kind as i32,
                group_key: cand.group_key,
                group_values_json,
                block: u32::from(block),
                virtual_partition: u32::from(vp),
                signal_type: "log".to_owned(),
                metric_violation_increment: 0,
                recovery_match: cand.recovery_match,
                record_id: log_id.to_owned(),
                record_timestamp_ns: timestamp_us.saturating_mul(1_000),
                inline_payload_json,
                truncated_to_reference: false,
                stored_table: "logs".to_owned(),
                stored_record_ref: log_id.to_owned(),
                rule_read_fields_json: read_fields_json,
                seasonal_disposition: String::new(),
            },
            max_inline_bytes,
        );
    }

    // Emit promoted OCSF events and optional PromotionAlertRequest state inputs.
    for pm in match_out.promotions {
        emit_promoted_event(
            msg,
            ctx,
            sinks,
            outputs,
            &pm,
            log_id,
            timestamp_us,
            body,
            service_name,
            source,
            source_ip,
            trace_id,
            span_id,
            device_uid,
            &rec_val,
        )?;
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn emit_promoted_event(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
    pm: &PromotionMatch,
    log_id: &str,
    timestamp_us: i64,
    body: Option<&str>,
    service_name: Option<&str>,
    source: Option<&str>,
    source_ip: Option<&str>,
    trace_id: Option<&str>,
    span_id: Option<&str>,
    device_uid: Option<&str>,
    log_val: &Value,
) -> Result<(), RowError> {
    let ts_ms = timestamp_ms_from_micros(timestamp_us);
    let seed = format!("event:promo:{}:{log_id}", pm.rule_id);
    let event_uuid = deterministic_uuid_v7_bytes(ts_ms, seed.as_bytes());
    let mut event_id_buf = [0u8; 36];
    crate::transforms::ids::format_uuid_bytes_lower(&event_uuid, &mut event_id_buf);
    let event_id = std::str::from_utf8(&event_id_buf).unwrap_or("");

    let ov = &pm.event_overrides;
    let class_uid = ov.get("class_uid").and_then(Value::as_i64).unwrap_or(1008) as i32;
    let category_uid = ov.get("category_uid").and_then(Value::as_i64).unwrap_or(1) as i32;
    let activity_id = ov.get("activity_id").and_then(Value::as_i64).unwrap_or(1) as i32;
    let type_uid = class_uid.saturating_mul(100).saturating_add(activity_id);
    let severity_id = pm.resolved_severity_id.clamp(0, 6) as i32;
    let severity = match severity_id {
        1 => "Informational",
        2 => "Low",
        3 => "Medium",
        4 => "High",
        5 => "Critical",
        6 => "Fatal",
        _ => "Unknown",
    };
    let message = ov
        .get("message")
        .and_then(Value::as_str)
        .or(body)
        .unwrap_or("");
    let event_type = ov.get("event_type").and_then(Value::as_str);

    let device_json = device_uid
        .map(|uid| {
            let mut s = String::with_capacity(uid.len() + 12);
            s.push_str("{\"uid\":");
            wire::push_json_str(&mut s, uid);
            s.push('}');
            s
        })
        .unwrap_or_else(|| "{}".to_owned());
    let meta_json = format!(
        "{{\"promotion_rule_id\":{},\"log_id\":{}}}",
        serde_json::to_string(&pm.rule_id).unwrap_or_else(|_| "\"\"".to_owned()),
        serde_json::to_string(log_id).unwrap_or_else(|_| "\"\"".to_owned())
    );

    if let Some(sink) = wire::find_sink(sinks, TableId::Events) {
        sink.begin_row(ctx.msg_idx);
        sink.push_uuid(&event_uuid); // 0: id
        sink.push_timestamp_micros(timestamp_us); // 1: time
        sink.push_i32(class_uid); // 2: class_uid
        sink.push_i32(category_uid); // 3: category_uid
        sink.push_i32(type_uid); // 4: type_uid
        sink.push_i32(activity_id); // 5: activity_id
        sink.push_i32(severity_id); // 6: severity_id
        sink.push_str(severity); // 7: severity
        sink.push_opt_str(source); // 8: source
        sink.push_opt_str(source_ip); // 9: src_endpoint_ip
        sink.push_null(); // 10: firewall_rule_name
        sink.push_str("log"); // 11: source_type
        sink.push_str(message); // 12: message
        sink.push_str("Create"); // 13: activity_name
        sink.push_null(); // 14: status
        sink.push_null(); // 15: status_id
        sink.push_str(msg.subject); // 16: log_name
        sink.push_opt_str(service_name); // 17: log_provider
        sink.push_opt_str(trace_id); // 18: trace_id
        sink.push_opt_str(span_id); // 19: span_id
        sink.push_str(severity); // 20: log_level
        sink.push_json_raw(&meta_json); // 21: metadata
        sink.push_json_raw("{}"); // 22: unmapped
        sink.push_json_raw(&device_json); // 23: device
        sink.push_json_raw("[]"); // 24: observables
        sink.push_null(); // 25: status_code
        sink.push_null(); // 26: status_detail
        sink.push_null(); // 27: log_version
        sink.push_json_raw("{}"); // 28: actor
        sink.push_json_raw("{}"); // 29: src_endpoint
        sink.push_json_raw("{}"); // 30: dst_endpoint
        sink.push_opt_str(body); // 31: raw_data
        sink.push_timestamp_micros(msg.received_at_us); // 32: created_at
        sink.push_opt_str(event_type); // 33: event_type
        sink.end_row()?;
    }

    if pm.should_create_promotion_alert {
        let fire_key = fire_key_uuidv7(ts_ms, &pm.rule_id, event_id).to_string();
        let block = u32::from(block_for_key(&fire_key));
        let alert_config_json = pm
            .alert_config
            .as_ref()
            .and_then(|c| serde_json::to_string(c).ok())
            .unwrap_or_else(|| "{}".to_owned());
        let event_summary_json = serde_json::to_string(log_val).unwrap_or_else(|_| "{}".to_owned());
        outputs.state_inputs.push(StateInput {
            family: StateFamily::PromotionAlert as i32,
            contract_version: 1,
            idempotency_key: fire_key.clone(),
            block,
            source_stream: msg.stream.to_owned(),
            source_sequence: msg.stream_seq,
            source_subject: msg.subject.to_owned(),
            received_at_ns: msg.received_at_us.saturating_mul(1_000),
            payload: Some(state_input::Payload::PromotionAlertRequest(
                PromotionAlertRequest {
                    promotion_rule_id: pm.rule_id.clone(),
                    event_id: event_id.to_owned(),
                    fire_key,
                    alert_config_json,
                    title: pm.rule_name.clone(),
                    description: message.to_owned(),
                    severity: severity.to_owned(),
                    severity_id,
                    device_uid: device_uid.unwrap_or("").to_owned(),
                    service_name: service_name.unwrap_or("").to_owned(),
                    event_timestamp_ns: timestamp_us.saturating_mul(1_000),
                    event_summary_json,
                },
            )),
        });
    }
    Ok(())
}
