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
pub(super) fn emit(
    outputs: &mut TransformOutputs,
    limit: usize,
    rule: &str,
    revision: u64,
    fields: &[String],
    violated: bool,
    signal: &str,
    group: Option<(&str, &str)>,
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
    let kind = CandidateKind::Match;
    c.candidate_id.extend_from_slice(&candidate_id_v1(rule, id, kind));
    c.rule_id.push_str(rule);
    c.rule_revision = revision;
    c.kind = kind as i32;
    c.group_values_json.push('{');
    if let Some((key, value)) = group {
        write!(c.group_key, "{key}={value}").unwrap();
        string_field(&mut c.group_values_json, key, value);
    } else {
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
