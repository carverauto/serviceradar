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

//! Non-numeric SNMP/interface-host state inputs and stateful metric rule
//! evaluation.

use std::fmt::Write as _;

use serde_json::{Map, Value};
use serviceradar_rule_index::RecordView;
use serviceradar_telemetry_proto::{
    Candidate, DeviceSnmpFact, InterfaceHostObservation, StateFamily, StateInput, block_for_key,
    block_for_pair, candidate_id_v1, state_input, virtual_partition_for_pair,
};
use snapshot_client::RuleSetSnapshot as ClientRuleSetSnapshot;

use crate::transforms::logs::{candidate_kind, wire};
use crate::transforms::{
    MessageView, TransformContext, TransformOutputs, push_candidate_with_limit,
};

/// Borrowed SNMP fact metadata extracted from `Metric.metadata` (tag 31) and
/// overridden by `MetricPoint.metadata` (tag 21).
#[derive(Debug, Clone, Copy, Default)]
pub(super) struct SnmpFactMeta<'a> {
    pub(super) oid: &'a str,
    pub(super) oid_index: &'a str,
    pub(super) oid_name: &'a str,
    pub(super) data_type: &'a str,
    pub(super) snmp_profile_id: &'a str,
    pub(super) plugin_package_id: &'a str,
}

impl<'a> SnmpFactMeta<'a> {
    #[inline]
    pub(super) fn apply(&mut self, key: &'a str, value: &'a str) {
        match key {
            "oid" => self.oid = value,
            "oid_index" => self.oid_index = value,
            "oid_name" => self.oid_name = value,
            "data_type" => self.data_type = value,
            "snmp_profile_id" => self.snmp_profile_id = value,
            "plugin_package_id" => self.plugin_package_id = value,
            _ => {}
        }
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) fn emit_metric_state_inputs(
    msg: &MessageView<'_>,
    device_uid: &str,
    partition: &str,
    agent_id: &str,
    metric_name: &str,
    raw_value: &str,
    snmp_meta: SnmpFactMeta<'_>,
    metric_idx: usize,
    point_idx: usize,
    if_index: i32,
    interface_uid: &str,
    host_ip: &str,
    timestamp_us: i64,
    has_ifhost_identity: bool,
    metadata: &super::TagSet<'_>,
    interface: &str,
    gateway: &str,
    host_id: &str,
    outputs: &mut TransformOutputs,
) -> Result<(), wire::WireError> {
    let observed_at_ns = timestamp_us.saturating_mul(1_000);
    let mut msg_id_buf = wire::StackStr::<256>::new();
    let msg_ident = wire::format_msg_identity(msg, &mut msg_id_buf).unwrap_or("unknown");
    let device_block = u32::from(block_for_key(device_uid));

    let mut attrs = String::new();
    if has_ifhost_identity {
        super::write_merged_tags_json(metadata.as_slice(), &mut attrs);
        attrs.pop();
        for (key, value) in [("interface", interface), ("agent_id", agent_id), ("gateway_id", gateway)] {
            if !value.is_empty() && metadata.get(key).is_empty() {
                crate::transforms::candidates::string_field(&mut attrs, key, value);
            }
        }
        attrs.push('}');
    }

    if !device_uid.is_empty() && !snmp_meta.oid.is_empty() {
        let oid_name = if snmp_meta.oid_name.is_empty() {
            metric_name
        } else {
            snmp_meta.oid_name
        };
        let data_type = if snmp_meta.data_type.is_empty() {
            "unknown"
        } else {
            snmp_meta.data_type
        };
        let mut facts = String::with_capacity(160);
        facts.push_str("{\"oid\":");
        wire::push_json_str(&mut facts, snmp_meta.oid);
        facts.push_str(",\"oid_index\":");
        wire::push_json_str(&mut facts, snmp_meta.oid_index);
        facts.push_str(",\"oid_name\":");
        wire::push_json_str(&mut facts, oid_name);
        facts.push_str(",\"data_type\":");
        wire::push_json_str(&mut facts, data_type);
        facts.push_str(",\"value\":");
        wire::push_json_str(&mut facts, raw_value);
        if !snmp_meta.snmp_profile_id.is_empty() {
            facts.push_str(",\"snmp_profile_id\":");
            wire::push_json_str(&mut facts, snmp_meta.snmp_profile_id);
        }
        if !snmp_meta.plugin_package_id.is_empty() {
            facts.push_str(",\"plugin_package_id\":");
            wire::push_json_str(&mut facts, snmp_meta.plugin_package_id);
        }
        facts.push('}');

        let mut key_buf = wire::StackStr::<256>::new();
        let fits = key_buf.push_str("snmp_fact:")
            && key_buf.push_str(msg_ident)
            && key_buf.push_byte(b':')
            && key_buf.push_u64(metric_idx as u64)
            && key_buf.push_byte(b':')
            && key_buf.push_u64(point_idx as u64)
            && key_buf.push_byte(b':')
            && key_buf.push_str(device_uid)
            && key_buf.push_byte(b':')
            && key_buf.push_str(snmp_meta.oid)
            && key_buf.push_byte(b':')
            && key_buf.push_str(snmp_meta.oid_index);
        if !fits {
            wire::write_digest_key(
                &mut key_buf,
                "snmp_fact:",
                &[
                    msg_ident.as_bytes(),
                    &(metric_idx as u64).to_be_bytes(),
                    &(point_idx as u64).to_be_bytes(),
                    device_uid.as_bytes(),
                    snmp_meta.oid.as_bytes(),
                    snmp_meta.oid_index.as_bytes(),
                    &observed_at_ns.to_be_bytes(),
                ],
            );
        }
        let key_str = key_buf.as_str();
        outputs.state_inputs.push(StateInput {
            family: StateFamily::DeviceSnmpFact as i32,
            contract_version: 1,
            idempotency_key: key_str.to_owned(),
            block: device_block,
            source_stream: msg.stream.to_owned(),
            source_sequence: msg.stream_seq,
            source_subject: msg.subject.to_owned(),
            received_at_ns: msg.received_at_us.saturating_mul(1_000),
            payload: Some(state_input::Payload::DeviceSnmpFact(DeviceSnmpFact {
                device_uid: device_uid.to_owned(),
                partition: partition.to_owned(),
                agent_id: agent_id.to_owned(),
                observed_at_ns,
                facts_json: facts,
            })),
        });
    }

    if has_ifhost_identity {
        let mut key_buf = wire::StackStr::<256>::new();
        let fits = key_buf.push_str("ifhost:")
            && key_buf.push_str(msg_ident)
            && key_buf.push_byte(b':')
            && key_buf.push_u64(metric_idx as u64)
            && key_buf.push_byte(b':')
            && key_buf.push_u64(point_idx as u64)
            && key_buf.push_byte(b':')
            && key_buf.push_str(device_uid)
            && key_buf.push_byte(b':')
            && key_buf.push_i64(i64::from(if_index))
            && key_buf.push_byte(b':')
            && key_buf.push_str(host_ip);
        if !fits {
            wire::write_digest_key(
                &mut key_buf,
                "ifhost:",
                &[
                    msg_ident.as_bytes(),
                    &(metric_idx as u64).to_be_bytes(),
                    &(point_idx as u64).to_be_bytes(),
                    device_uid.as_bytes(),
                    &i64::from(if_index).to_be_bytes(),
                    host_ip.as_bytes(),
                    &observed_at_ns.to_be_bytes(),
                ],
            );
        }
        let key_str = key_buf.as_str();
        outputs.state_inputs.push(StateInput {
            family: StateFamily::InterfaceHostObservation as i32,
            contract_version: 1,
            idempotency_key: key_str.to_owned(),
            block: device_block,
            source_stream: msg.stream.to_owned(),
            source_sequence: msg.stream_seq,
            source_subject: msg.subject.to_owned(),
            received_at_ns: msg.received_at_us.saturating_mul(1_000),
            payload: Some(state_input::Payload::InterfaceHostObservation(
                InterfaceHostObservation {
                    device_uid: device_uid.to_owned(),
                    interface_uid: interface_uid.to_owned(),
                    if_index,
                    host_ip: host_ip.to_owned(),
                    host_id: host_id.to_owned(),
                    partition: partition.to_owned(),
                    observed_at_ns,
                    attributes_json: attrs,
                },
            )),
        });
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub(super) fn evaluate_metric_rules(
    ctx: &TransformContext<'_>,
    snap: &ClientRuleSetSnapshot,
    metric_name: &str,
    metric_type: &str,
    unit: Option<&str>,
    gateway_id: &str,
    device_id: &str,
    service_name: &str,
    agent_id: &str,
    partition: &str,
    series_key: &str,
    value: f64,
    timestamp_us: i64,
    tags_json: &str,
    metadata_json: &str,
    metadata: &[(&str, &str)],
    tags: &[(&str, &str)],
    outputs: &mut TransformOutputs,
) {
    let mut rec_id_buf = wire::StackStr::<96>::new();
    let _ = write!(&mut rec_id_buf, "{series_key}:{timestamp_us}");
    let rec_id = rec_id_buf.as_str();

    use crate::transforms::candidates::{emit, string_field};
    if !tags_json.contains(r#""metric_name""#)
        && snap.index.visit_borrowed_matches("metric", metric_name, None, None, value,
            metadata, tags, |rule, rev, fields, key, violated| {
            emit(outputs, ctx.candidate_inline_max_bytes(), rule, rev, fields, violated,
                "metric", key.map(|k| (k, metric_name)), rec_id, timestamp_us, |dst| {
                    dst.push('{');
                    string_field(dst, "gateway_id", gateway_id);
                    if let Some(unit) = unit {
                        string_field(dst, "unit", unit);
                    }
                    string_field(dst, "metric_name", metric_name);
                    string_field(dst, "metric_type", metric_type);
                    for (name, text) in [
                        ("device_id", device_id), ("service_name", service_name),
                        ("agent_id", agent_id), ("partition", partition),
                    ] {
                        if !text.is_empty() {
                            string_field(dst, name, text);
                        }
                    }
                    string_field(dst, "series_key", series_key);
                    if value.is_finite() {
                        write!(dst, ",\"value\":{value}").unwrap();
                    }
                    dst.push_str(",\"tags\":");
                    dst.push_str(tags_json);
                    dst.push_str(",\"metadata\":");
                    dst.push_str(metadata_json);
                    dst.push('}');
                });
        })
    {
        return;
    }
    let mut rec = Map::new();
    if let Ok(metadata) = serde_json::from_str(metadata_json) {
        rec.insert("metadata".into(), metadata);
    }
    rec.insert("gateway_id".to_owned(), Value::String(gateway_id.to_owned()));
    if let Some(unit) = unit {
        rec.insert("unit".to_owned(), Value::String(unit.to_owned()));
    }
    rec.insert(
        "metric_name".to_owned(),
        Value::String(metric_name.to_owned()),
    );
    rec.insert(
        "metric_type".to_owned(),
        Value::String(metric_type.to_owned()),
    );
    if !device_id.is_empty() {
        rec.insert("device_id".to_owned(), Value::String(device_id.to_owned()));
    }
    if !service_name.is_empty() {
        rec.insert(
            "service_name".to_owned(),
            Value::String(service_name.to_owned()),
        );
    }
    if !agent_id.is_empty() {
        rec.insert("agent_id".to_owned(), Value::String(agent_id.to_owned()));
    }
    if !partition.is_empty() {
        rec.insert("partition".to_owned(), Value::String(partition.to_owned()));
    }
    rec.insert(
        "series_key".to_owned(),
        Value::String(series_key.to_owned()),
    );
    if let Some(n) = serde_json::Number::from_f64(value) {
        rec.insert("value".to_owned(), Value::Number(n));
    }
    if let Ok(tags) = serde_json::from_str::<Value>(tags_json) {
        rec.insert("tags".to_owned(), tags);
    }
    let rec_val = Value::Object(rec);
    let view = RecordView::from_metric(&rec_val);

    let matches = snap.index.match_metric(&view);
    if matches.is_empty() {
        return;
    }

    let max_inline_bytes = ctx.candidate_inline_max_bytes();
    let inline_payload_json = serde_json::to_string(&rec_val).unwrap_or_else(|_| "{}".to_owned());
    for cand in matches {
        let vp = virtual_partition_for_pair(&cand.rule_id, &cand.group_key);
        let block = block_for_pair(&cand.rule_id, &cand.group_key);
        let kind = candidate_kind(cand.recovery_match);
        let cid = candidate_id_v1(&cand.rule_id, rec_id, kind);
        push_candidate_with_limit(
            outputs,
            Candidate {
                candidate_id: cid.to_vec(),
                rule_id: cand.rule_id,
                rule_revision: cand.rule_revision,
                kind: kind as i32,
                group_key: cand.group_key,
                group_values_json: serde_json::to_string(&cand.group_values)
                    .unwrap_or_else(|_| "{}".to_owned()),
                block: u32::from(block),
                virtual_partition: u32::from(vp),
                signal_type: "metric".to_owned(),
                metric_violation_increment: i64::from(cand.metric_violation_increment.unwrap_or(0)),
                recovery_match: cand.recovery_match,
                record_id: rec_id.to_owned(),
                record_timestamp_ns: timestamp_us.saturating_mul(1_000),
                inline_payload_json: inline_payload_json.clone(),
                truncated_to_reference: false,
                stored_table: "timeseries_metrics".to_owned(),
                stored_record_ref: rec_id.to_owned(),
                rule_read_fields_json: serde_json::to_string(&cand.rule_read_fields)
                    .unwrap_or_else(|_| "[]".to_owned()),
                seasonal_disposition: String::new(),
            },
            max_inline_bytes,
        );
    }
}
