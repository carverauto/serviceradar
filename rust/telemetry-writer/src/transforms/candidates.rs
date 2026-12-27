use std::fmt::Write;

use serde_json::Value;
use serviceradar_rule_index::RecordView;

use serviceradar_telemetry_proto::{
    CandidateKind, block_for_pair, candidate_id_v1, virtual_partition_for_pair,
};

use super::{TransformOutputs, logs::wire::push_json_str, push_candidate_with_limit};

pub(super) fn string_field(dst: &mut String, key: &str, value: &str) {
    if !dst.ends_with('{') {
        dst.push(',');
    }
    push_json_str(dst, key);
    dst.push(':');
    push_json_str(dst, value);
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
    group: &mut dyn Iterator<Item = (&'k str, &'v str)>,
    id: &str,
    timestamp_us: i64,
    record: &Value,
    payload: &str,
) {
    let mut c = outputs.candidate_pool.pop().unwrap_or_default();
    prost::Message::clear(&mut c);
    for field in [
        &mut c.group_key, &mut c.group_values_json, &mut c.record_id,
        &mut c.signal_type,
    ] {
        field.reserve(96);
    }
    c.stored_record_ref.reserve(256);
    c.rule_read_fields_json.reserve(128);
    c.inline_payload_json.reserve(4096);
    c.stored_table.reserve(24);
    c.recovery_match = recovery;
    let kind = if recovery { CandidateKind::RecoveryMatch } else { CandidateKind::Match };
    c.candidate_id.extend_from_slice(&candidate_id_v1(rule, id, kind));
    c.rule_id.push_str(rule);
    c.rule_revision = revision;
    c.kind = kind as i32;
    c.group_values_json.push('{');
    for (key, value) in group {
        if !c.group_key.is_empty() { c.group_key.push('|'); }
        write!(c.group_key, "{key}={value}").unwrap();
        string_field(&mut c.group_values_json, key, value);
    }
    if c.group_key.is_empty() {
        c.group_key.push_str("global");
    }
    c.group_values_json.push('}');
    c.virtual_partition = u32::from(virtual_partition_for_pair(rule, &c.group_key));
    c.block = u32::from(block_for_pair(rule, &c.group_key));
    c.signal_type.push_str(signal);
    c.metric_violation_increment = i64::from(violated);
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

pub(super) fn metric_reference(dst: &mut String, record: &Value, timestamp_us: i64) {
    write!(dst, "{{\"timestamp_us\":{timestamp_us}").unwrap();
    for key in ["gateway_id", "series_key", "partition", "metric_name", "device_id"] {
        if let Some(text) = record.get(key).and_then(Value::as_str) {
            string_field(dst, key, text);
        } else {
            write!(dst, ",\"{key}\":null").unwrap();
        }
    }
    dst.push('}');
}

fn field<'a>(record: &'a Value, key: &str) -> Option<&'a Value> {
    let mut current = record;
    let mut path = key;
    while let Some((head, tail)) = path.split_once('.') {
        if let Some(value) = current.get(path) { return Some(value); }
        current = current.get(head)?;
        path = tail;
    }
    current.get(path)
}

fn project(dst: &mut String, view: &RecordView<'_>, key: &str, budget: usize) {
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
    let unmapped = raw.get("unmapped");
    let value = if let Some(name) = key.strip_prefix("resource_attributes.") {
        if view.metric_name.is_some() {
            name.strip_prefix("serviceradar.").and_then(|k| {
                raw.get(if k == "metric" { "metric_name" } else { k })
            })
        } else {
            raw.get("resource_attributes")
                .or_else(|| unmapped?.get("log_resource_attributes")
                    .filter(|v| v.as_object().is_some_and(|m| !m.is_empty())))
                .or_else(|| raw.get("metadata"))
                .and_then(|v| field(v, name))
        }
    } else if key == "severity_number" {
        raw.get(key).or_else(|| raw.get("severity_id"))
    } else {
        [
            Some(raw), raw.get("attributes"), raw.get("resource_attributes"),
            unmapped.and_then(|m| m.get("log_attributes")),
            unmapped.and_then(|m| m.get("log_resource_attributes")),
            raw.get("tags"), raw.get("metadata"), raw.get("device"), unmapped,
        ].into_iter().flatten().find_map(|v| field(v, key))
    };
    if let Some(value) = value {
        if value.as_str().is_some_and(|s| s.len() > budget) { return; }
        if dst.len() > 1 { dst.push(','); }
        push_json_str(dst, key);
        write!(dst, ":{value}").unwrap();
    }
}

pub(super) fn bound_reference(
    c: &mut serviceradar_telemetry_proto::Candidate,
    limit: usize,
    borrowed: Option<(&Value, &[String])>,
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
        (&owned.0, owned.1.as_slice())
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
    let view = match c.signal_type.as_str() {
        "metric" => RecordView::from_metric(record),
        "event" => RecordView::from_event(record),
        _ => RecordView::from_log(record),
    };
    for key in fields {
        let dst = &mut c.rule_read_fields_json;
        dst.pop();
        let before = dst.len();
        project(dst, &view, key, limit);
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
