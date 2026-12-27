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

use serde_json::{Map, Value};
use serviceradar_rule_index::Node;
use serviceradar_rule_index::RecordView;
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

thread_local! {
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
    original: (&str, &str),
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

    let match_out = snap.index.match_log(&view);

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
            Some(((&rec_val).into(), &cand.rule_read_fields)),
        );
    }

    // Emit promoted OCSF events and optional PromotionAlertRequest state inputs.
    for pm in match_out.promotions {
        emit_promoted_event(
            msg,
            ctx,
            sinks,
            outputs,
            &pm.rule_id, &pm.rule_name, &pm.event_overrides,
            log_id,
            timestamp_us,
            body,
            service_name,
            source,
            source_ip,
            trace_id,
            span_id,
            device_uid,
            Node::from(&rec_val),
            original,
        )?;
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub(super) fn emit_promoted_event(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
    rule_id: &str,
    rule_name: &str,
    ov: &Map<String, Value>,
    log_id: &str,
    timestamp_us: i64,
    body: Option<&str>,
    service_name: Option<&str>,
    source: Option<&str>,
    source_ip: Option<&str>,
    trace_id: Option<&str>,
    span_id: Option<&str>,
    device_uid: Option<&str>,
    log_val: Node<'_>,
    (attrs, resource): (&str, &str),
) -> Result<(), RowError> {
    let ts_ms = timestamp_ms_from_micros(timestamp_us);
    use std::fmt::Write as _;
    let seed = &mut outputs.promotion_metadata;
    seed.clear();
    write!(seed, "event:promo:{}:{log_id}", rule_id).unwrap();
    let event_uuid = deterministic_uuid_v7_bytes(ts_ms, seed.as_bytes());
    let mut event_id_buf = [0u8; 36];
    crate::transforms::ids::format_uuid_bytes_lower(&event_uuid, &mut event_id_buf);
    let event_id = std::str::from_utf8(&event_id_buf).unwrap_or("");

    let text = |key: &str| ov.get(key).and_then(Value::as_str);
    let number = |key: &str| ov.get(key).and_then(|v| v.as_i64().and_then(|n| i32::try_from(n).ok())
        .or_else(|| v.as_str()?.parse::<i32>().ok()));
    let class_uid = number("class_uid").unwrap_or(1008);
    let category_uid = number("category_uid").unwrap_or(1);
    let activity_id = number("activity_id").unwrap_or(1);
    let activity = match activity_id {
        1 => "Create", 2 => "Read", 3 => "Update", 4 => "Delete", _ => "Unknown",
    };
    let type_uid = number("type_uid").unwrap_or_else(|| class_uid.saturating_mul(100).saturating_add(activity_id));
    let status_id = number("status_id").unwrap_or(1);
    let severity_id = serviceradar_rule_index::resolve_promotion_severity(log_val, ov).clamp(0, 6) as i32;
    let severity = match severity_id {
        1 => "Informational",
        2 => "Low",
        3 => "Medium",
        4 => "High",
        5 => "Critical",
        6 => "Fatal",
        _ => "Unknown",
    };
    let message = text("message").or(body).unwrap_or("Log promotion event");
    let attributes = log_val.get("attributes").unwrap_or_else(|| Node::from(&Value::Null));
    let event_type = text("event_type").or_else(|| attributes.get("event_type")?.as_str());
    let device_override = ov.get("device").map(Node::from).or_else(|| attributes.get("device")).filter(|v| v.is_object());
    let device_uid = device_override.and_then(|v| v.get("uid")?.as_str())
        .or_else(|| attributes.get("device_uid")?.as_str())
        .or_else(|| attributes.get("device.uid")?.as_str()).or(device_uid);
    let device_json = &mut outputs.promotion_device;
    device_json.clear();
    if let Some(device) = device_override {
        device.write_json(device_json);
    } else {
        device_json.push('{');
        if let Some(uid) = device_uid {
            super::super::candidates::string_field(device_json, "uid", uid);
        }
        device_json.push('}');
    }
    let meta_json = &mut outputs.promotion_metadata;
    meta_json.clear();
    meta_json.push('{');
    super::super::candidates::string_field(meta_json, "promotion_rule_id", rule_id);
    super::super::candidates::string_field(meta_json, "log_id", log_id);
    meta_json.push('}');

    let mut unmapped = std::mem::take(&mut outputs.promotion_unmapped);
    unmapped.clear();
    write!(unmapped, "{{\"log_attributes\":{attrs},\"log_resource_attributes\":{resource}}}").unwrap();
    let mut docs = std::mem::take(&mut outputs.promotion_docs);
    let [actor, src, dst, observables] = &mut docs;
    for (field, key, default) in [
        (&mut *actor, "actor", "{}"), (&mut *src, "src_endpoint", "{}"),
        (&mut *dst, "dst_endpoint", "{}"), (&mut *observables, "observables", "[]"),
    ] {
        field.clear();
        if let Some(value) = ov.get(key).filter(|v| !v.is_null()) {
            write!(field, "{value}").unwrap();
        } else {
            field.push_str(default);
        }
    }
    if !ov.contains_key("actor") && let Some(name) = service_name {
        actor.pop();
        super::super::candidates::string_field(actor, "app_name", name);
        actor.push('}');
    }
    if let Some(extra) = ov.get("metadata").and_then(Value::as_object) {
        let mut meta: Value = serde_json::from_str(meta_json).unwrap();
        meta.as_object_mut().unwrap().extend(extra.clone());
        *meta_json = meta.to_string();
    }
    let mut source_ip = ov.get("src_endpoint").and_then(|v| v.get("ip")?.as_str()).or(source_ip);
    if attributes.get("event_type").and_then(Node::as_str) == Some("waf.finding") {
        use serde_json::json;
        source_ip = attributes.get("waf").and_then(|w| w.get("client_ip"))
            .or_else(|| attributes.get("waf.client_ip")).and_then(Node::as_str);
        let mut waf = Map::new();
        if let Some(nested) = attributes.get("waf") {
            nested.for_each_field(|key, value| {
                waf.insert(key.to_owned(), serde_json::to_value(value).unwrap());
            });
        }
        attributes.for_each_field(|key, value| {
            if let Some(key) = key.strip_prefix("waf.") {
                waf.insert(key.to_owned(), serde_json::to_value(value).unwrap());
            }
        });
        *src = source_ip.map_or_else(|| "{}".into(), |ip| json!({"ip":ip}).to_string());
        let mut obs = Vec::new();
        for (key, kind, id) in [("client_ip","IP Address",2), ("rule_id","WAF Rule ID",99), ("request_path","URL Path",99)] {
            if let Some(name) = waf.get(key).filter(|v| !v.is_null() && *v != "") {
                obs.push(json!({"name":name,"type":kind,"type_id":id}));
            }
        }
        *observables = Value::Array(obs).to_string();
        let mut signal = json!({"kind":"waf"});
        for (k, value) in [("source", waf.get("source").map(Node::from).or_else(|| attributes.get("security.signal.source"))),
            ("request_id", waf.get("request_id").map(Node::from))] {
            if let Some(v) = value.filter(|v| !v.is_null() && v.as_str() != Some("")) { signal[k] = json!(v); }
        }
        let mut meta: Value = serde_json::from_str(meta_json).unwrap();
        meta["security_signal"] = signal;
        *meta_json = meta.to_string();
        unmapped.pop();
        write!(unmapped, ",\"waf\":{}}}", Value::Object(waf)).unwrap();
    }
    let metadata = std::mem::take(meta_json);
    let device = std::mem::take(device_json);
    let row = crate::transforms::events::EventRowFields {
        id: event_uuid, time_us: timestamp_us, class_uid, category_uid, type_uid, activity_id,
        severity_id, severity: Some(severity), source, src_endpoint_ip: source_ip,
        firewall_rule_name: None, source_type: Some("log"), message: Some(message),
        activity_name: text("activity_name").or(Some(activity)),
        status: text("status").or(Some(crate::transforms::events::status_name(status_id))), status_id: Some(status_id),
        log_name: ov.get("log_name").and_then(Value::as_str).filter(|v| !v.is_empty()).or(Some(msg.subject)), log_provider: text("log_provider").or(service_name).or(Some("unknown")), trace_id, span_id,
        log_level: text("log_level").or_else(|| log_val.get("severity_text")?.as_str()), metadata_json: &metadata, unmapped_json: &unmapped,
        device_json: &device, observables_json: observables, status_code: text("status_code"), status_detail: text("status_detail"),
        log_version: text("log_version"), actor_json: actor, src_endpoint_json: src, dst_endpoint_json: dst,
        raw_data: body, created_at_us: msg.received_at_us, event_type,
    };
    if let Some(sink) = wire::find_sink(sinks, TableId::Events) {
        crate::transforms::events::write_event_row(sink, ctx.msg_idx, &row)?;
        crate::transforms::events::match_row(ctx, &row, event_id, outputs);
    }
    outputs.promotion_docs = docs;
    outputs.promotion_unmapped = unmapped;
    outputs.promotion_metadata = metadata;
    outputs.promotion_device = device;

    if serviceradar_rule_index::promotion_alert_enabled(ov, i64::from(severity_id)) {
        let mut input = outputs.alert_pool.pop().unwrap_or_else(|| StateInput {
            family: StateFamily::PromotionAlert as i32,
            contract_version: 1,
            payload: Some(state_input::Payload::PromotionAlertRequest(PromotionAlertRequest::default())),
            ..Default::default()
        });
        let Some(state_input::Payload::PromotionAlertRequest(req)) = input.payload.as_mut() else {
            unreachable!()
        };
        req.fire_key.clear();
        write!(req.fire_key, "{}", fire_key_uuidv7(ts_ms, rule_id, event_id)).unwrap();
        input.block = u32::from(block_for_key(&req.fire_key));
        input.idempotency_key.clone_from(&req.fire_key);
        input.source_sequence = msg.stream_seq;
        input.received_at_ns = msg.received_at_us.saturating_mul(1_000);
        for (dst, value) in [
            (&mut input.source_stream, msg.stream), (&mut input.source_subject, msg.subject),
            (&mut req.promotion_rule_id, rule_id), (&mut req.event_id, event_id),
            (&mut req.title, rule_name), (&mut req.description, message),
            (&mut req.severity, severity), (&mut req.device_uid, device_uid.unwrap_or("")),
            (&mut req.service_name, service_name.unwrap_or("")),
        ] {
            dst.clear();
            dst.push_str(value);
        }
        req.severity_id = severity_id;
        req.event_timestamp_ns = timestamp_us.saturating_mul(1_000);
        req.alert_config_json.clear();
        if let Some(config) = ov.get("alert").and_then(Value::as_object) {
            let mut bytes = std::mem::take(&mut req.alert_config_json).into_bytes();
            serde_json::to_writer(&mut bytes, config).unwrap();
            req.alert_config_json = String::from_utf8(bytes).unwrap();
        } else {
            req.alert_config_json.push_str("{}");
        }
        outputs.state_inputs.push(input);
    }
    Ok(())
}
