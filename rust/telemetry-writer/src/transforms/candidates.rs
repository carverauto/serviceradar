use std::fmt::Write;

use serde_json::Value;
use serviceradar_rule_index::{GroupValue, Node, RecordView, Signal};

use serviceradar_telemetry_proto::{
    Candidate, block_for_pair, candidate_id_v1, virtual_partition_for_pair,
};

use super::{TransformOutputs, logs::wire::push_json_str, push_candidate_with_limit};

fn field_key(dst: &mut String, key: &str) {
    if !dst.ends_with('{') {
        dst.push(',');
    }
    push_json_str(dst, key);
    dst.push(':');
}

pub(super) fn node_field(dst: &mut String, key: &str, value: Node<'_>) {
    field_key(dst, key);
    value.write_json(dst);
}

pub(super) fn string_field(dst: &mut String, key: &str, value: &str) {
    field_key(dst, key);
    push_json_str(dst, value);
}

fn acquire(outputs: &mut TransformOutputs, rule: &str, revision: u64, recovery: bool, id: &str) -> Candidate {
    let mut c = outputs.candidate_pool.pop().unwrap_or_default();
    prost::Message::clear(&mut c);
    for field in [
        &mut c.group_key, &mut c.group_values_json, &mut c.record_id,
        &mut c.signal_type,
    ] {
        field.reserve(96);
    }
    c.stored_record_ref.reserve(256);
    c.rule_read_fields_json.reserve(256);
    c.inline_payload_json.reserve(4096);
    c.stored_table.reserve(24);
    c.recovery_match = recovery;
    let kind = super::logs::candidate_kind(recovery);
    c.candidate_id.extend_from_slice(&candidate_id_v1(rule, id, kind));
    c.rule_id.push_str(rule);
    c.rule_revision = revision;
    c.kind = kind as i32;
    c
}

pub(super) fn emit_json(
    outputs: &mut TransformOutputs,
    limit: usize,
    matches: Vec<serviceradar_rule_index::CandidateMatch>,
    signal: &str,
    id: &str,
    timestamp_us: i64,
    record: &Value,
) {
    if matches.is_empty() {
        return;
    }
    let payload = record.to_string();
    for m in matches {
        let mut c = acquire(outputs, &m.rule_id, m.rule_revision, m.recovery_match, id);
        c.group_key.push_str(&m.group_key);
        c.group_values_json.push('{');
        for (key, value) in &m.group_values {
            string_field(&mut c.group_values_json, key, value);
        }
        c.group_values_json.push('}');
        if signal == "event" && m.requires_seasonal_disposition {
            c.seasonal_disposition.push_str("pending");
        }
        finish(outputs, c, limit, &m.rule_read_fields, signal, id, timestamp_us, record.into(), &payload);
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) fn emit<'k, 'v>(
    outputs: &mut TransformOutputs,
    limit: usize,
    rule: &str,
    revision: u64,
    fields: &[String],
    violated: bool,
    recovery: bool,
    signal: &str,
    group: &mut dyn Iterator<Item = (&'k str, GroupValue<'v>)>,
    id: &str,
    timestamp_us: i64,
    record: Node<'_>,
    payload: &str,
) {
    let mut c = acquire(outputs, rule, revision, recovery, id);
    c.group_values_json.push('{');
    for (key, value) in group {
        if !c.group_key.is_empty() { c.group_key.push('|'); }
        c.group_key.push_str(key);
        c.group_key.push('=');
        let start = c.group_key.len();
        write!(c.group_key, "{value}").unwrap();
        string_field(&mut c.group_values_json, key, &c.group_key[start..]);
    }
    if c.group_key.is_empty() {
        c.group_key.push_str("global");
    }
    c.group_values_json.push('}');
    c.metric_violation_increment = i64::from(violated);
    finish(outputs, c, limit, fields, signal, id, timestamp_us, record, payload);
}

#[allow(clippy::too_many_arguments)]
fn finish(
    outputs: &mut TransformOutputs, mut c: Candidate, limit: usize, fields: &[String],
    signal: &str, id: &str, timestamp_us: i64, record: Node<'_>, payload: &str,
) {
    c.virtual_partition = u32::from(virtual_partition_for_pair(&c.rule_id, &c.group_key));
    c.block = u32::from(block_for_pair(&c.rule_id, &c.group_key));
    c.signal_type.push_str(signal);
    c.record_id.push_str(id);
    if signal == "metric" {
        metric_reference(&mut c.stored_record_ref, record, timestamp_us);
    } else {
        c.stored_record_ref.push_str(id);
    }
    c.record_timestamp_ns = timestamp_us.saturating_mul(1_000);
    c.stored_table.push_str(match signal {
        "metric" => "timeseries_metrics",
        "event" => "events",
        _ => "logs",
    });
    c.rule_read_fields_json.push('[');
    for (index, field) in fields.iter().enumerate() {
        if index != 0 {
            c.rule_read_fields_json.push(',');
        }
        push_json_str(&mut c.rule_read_fields_json, field);
    }
    c.rule_read_fields_json.push(']');
    c.inline_payload_json.push_str(payload);
    push_candidate_with_limit(outputs, c, limit, Some((record, fields)));
}

fn metric_reference(dst: &mut String, record: Node<'_>, timestamp_us: i64) {
    write!(dst, "{{\"timestamp_us\":{timestamp_us}").unwrap();
    for key in ["gateway_id", "series_key", "partition", "metric_name", "device_id"] {
        if let Some(text) = record.get(key).and_then(Node::as_str) {
            string_field(dst, key, text);
        } else {
            write!(dst, ",\"{key}\":null").unwrap();
        }
    }
    dst.push('}');
}

fn project(dst: &mut String, view: &RecordView<'_>, signal: Signal, groups: &str, key: &str, budget: usize) {
    if let Some(name) = key.strip_prefix("group.") {
        if let Some(value) = view.borrowed_group_value(name) {
            if let GroupValue::Text(text) = value {
                string_field(dst, key, text);
            } else {
                if dst.len() > 1 { dst.push(','); }
                push_json_str(dst, key);
                write!(dst, ":\"{value}\"").unwrap();
            }
        } else if let Ok(value) = sonic_rs::get_from_str(groups, &[name]) {
            if dst.len() > 1 { dst.push(','); }
            push_json_str(dst, key);
            dst.push(':');
            dst.push_str(value.as_raw_str());
        }
        return;
    }
    let raw = view.raw;
    let text = match key {
        "subject_prefix" | "subject" => view.subject,
        "body" => view.body,
        "service_name" => view.service_name,
        "severity_text" => view.severity_text,
        "event_type" => view.event_type,
        "device_uid" => view.device_uid,
        _ => None,
    };
    if let Some(value) = text {
        if value.len() <= budget {
            string_field(dst, key, value);
        }
        return;
    }
    let value = if key == "severity_number" && signal == Signal::Event {
        raw.get("severity_id")
    } else {
        view.projected_field(signal, key)
    };
    if let Some(value) = value {
        if value.as_str().is_some_and(|s| s.len() > budget) { return; }
        node_field(dst, key, value);
    }
}

pub(super) fn bound_reference(
    c: &mut serviceradar_telemetry_proto::Candidate,
    limit: usize,
    borrowed: Option<(Node<'_>, &[String])>,
) {
    use prost::Message;
    use sha2::{Digest, Sha256};
    let owned;
    let (record, fields) = if let Some(pair) = borrowed {
        pair
    } else {
        owned = (
            serde_json::from_str::<Value>(&c.inline_payload_json).unwrap_or_default(),
            serde_json::from_str::<Vec<String>>(&c.rule_read_fields_json).unwrap_or_default(),
        );
        (Node::from(&owned.0), owned.1.as_slice())
    };
    c.inline_payload_json.clear();
    c.rule_read_fields_json.clear();
    c.rule_read_fields_json.push_str("{}");
    if c.encoded_len() > 524_288 {
        c.group_values_json = "{}".into();
        if c.group_key.len() > 131_072 {
            c.group_key = format!("sha256:{}", hex::encode(Sha256::digest(c.group_key.as_bytes())));
            c.virtual_partition = u32::from(virtual_partition_for_pair(&c.rule_id, &c.group_key));
            c.block = u32::from(block_for_pair(&c.rule_id, &c.group_key));
        }
    }
    let (signal, view) = match c.signal_type.as_str() {
        "metric" => (Signal::Metric, RecordView::from_metric(record)),
        "event" => (Signal::Event, RecordView::from_event(record)),
        _ => (Signal::Log, RecordView::from_log(record)),
    };
    for key in fields {
        let dst = &mut c.rule_read_fields_json;
        dst.pop();
        let before = dst.len();
        project(dst, &view, signal, &c.group_values_json, key, limit);
        dst.push('}');
        if c.encoded_len() > limit {
            c.rule_read_fields_json.truncate(before);
            c.rule_read_fields_json.push('}');
        }
    }
}

#[test]
fn encoded_envelope_and_large_group_force_reference() {
    use prost::Message;
    let mut out = TransformOutputs::default();
    for size in [12, 1_100_000] {
        let c = serviceradar_telemetry_proto::Candidate {
            group_key: "x".repeat(size), inline_payload_json: "a".repeat(95),
            rule_id: "rule".into(), stored_record_ref: "row".into(), ..Default::default()
        };
        push_candidate_with_limit(&mut out, c, 100, None);
        let r = out.deferred_candidates.last().unwrap();
        assert!(r.truncated_to_reference && r.encoded_len() <= 524_288);
        assert_eq!(r.stored_record_ref, "row");
    }
}
