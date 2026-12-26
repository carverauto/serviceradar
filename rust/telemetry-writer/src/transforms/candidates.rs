use std::fmt::Write;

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
    payload: impl FnOnce(&mut String),
) {
    let mut c = outputs.candidate_pool.pop().unwrap_or_default();
    prost::Message::clear(&mut c);
    for field in [
        &mut c.group_key, &mut c.group_values_json, &mut c.record_id,
        &mut c.stored_record_ref, &mut c.rule_read_fields_json, &mut c.signal_type,
    ] {
        field.reserve(96);
    }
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
    c.stored_record_ref.push_str(id);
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
    payload(&mut c.inline_payload_json);
    push_candidate_with_limit(outputs, c, limit);
}

pub(super) fn bound_reference(c: &mut serviceradar_telemetry_proto::Candidate, limit: usize) {
    use prost::Message;
    use sha2::{Digest, Sha256};
    if c.encoded_len() > 524_288 {
        c.group_values_json = "{}".into();
        if c.group_key.len() > 131_072 {
            c.group_key = format!("sha256:{}", hex::encode(Sha256::digest(c.group_key.as_bytes())));
            c.virtual_partition = u32::from(virtual_partition_for_pair(&c.rule_id, &c.group_key));
            c.block = u32::from(block_for_pair(&c.rule_id, &c.group_key));
        }
    }
    if c.encoded_len() > limit && c.rule_read_fields_json.len() > 2 {
        let fields = serde_json::from_str::<Vec<String>>(&c.rule_read_fields_json).unwrap_or_default();
        c.rule_read_fields_json.clear();
        c.rule_read_fields_json.push_str("[]");
        for field in fields {
            let len = c.rule_read_fields_json.len();
            c.rule_read_fields_json.pop();
            if len > 2 { c.rule_read_fields_json.push(','); }
            push_json_str(&mut c.rule_read_fields_json, &field);
            c.rule_read_fields_json.push(']');
            if c.encoded_len() > limit {
                c.rule_read_fields_json.truncate(len - 1);
                c.rule_read_fields_json.push(']');
            }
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
        push_candidate_with_limit(&mut out, c, 100);
        let r = out.deferred_candidates.last().unwrap();
        assert!(r.truncated_to_reference && r.encoded_len() <= 524_288);
        assert_eq!(r.stored_record_ref, "row");
    }
}
