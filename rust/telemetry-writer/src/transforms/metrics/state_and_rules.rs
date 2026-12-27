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
        let mut input = outputs.fact_pool.pop().unwrap_or_else(|| StateInput {
            family: StateFamily::DeviceSnmpFact as i32,
            contract_version: 1,
            payload: Some(state_input::Payload::DeviceSnmpFact(DeviceSnmpFact::default())),
            ..Default::default()
        });
        input.block = device_block;
        msg.stream.clone_into(&mut input.source_stream);
        msg.subject.clone_into(&mut input.source_subject);
        input.source_sequence = msg.stream_seq;
        input.received_at_ns = msg.received_at_us.saturating_mul(1_000);
        let Some(state_input::Payload::DeviceSnmpFact(row)) = input.payload.as_mut() else {
            unreachable!()
        };
        row.observed_at_ns = observed_at_ns;
        device_uid.clone_into(&mut row.device_uid);
        partition.clone_into(&mut row.partition);
        agent_id.clone_into(&mut row.agent_id);
        let facts = &mut row.facts_json;
        facts.clear();
        facts.push_str("{\"oid\":");
        wire::push_json_str(facts, snmp_meta.oid);
        facts.push_str(",\"oid_index\":");
        wire::push_json_str(facts, snmp_meta.oid_index);
        facts.push_str(",\"oid_name\":");
        wire::push_json_str(facts, oid_name);
        facts.push_str(",\"data_type\":");
        wire::push_json_str(facts, data_type);
        facts.push_str(",\"value\":");
        wire::push_json_str(facts, raw_value);
        if !snmp_meta.snmp_profile_id.is_empty() {
            facts.push_str(",\"snmp_profile_id\":");
            wire::push_json_str(facts, snmp_meta.snmp_profile_id);
        }
        if !snmp_meta.plugin_package_id.is_empty() {
            facts.push_str(",\"plugin_package_id\":");
            wire::push_json_str(facts, snmp_meta.plugin_package_id);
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
        key_buf.as_str().clone_into(&mut input.idempotency_key);
        outputs.state_inputs.push(input);
    }

    if has_ifhost_identity {
        let mut input = outputs.host_pool.pop().unwrap_or_else(|| StateInput {
            family: StateFamily::InterfaceHostObservation as i32,
            contract_version: 1,
            payload: Some(state_input::Payload::InterfaceHostObservation(InterfaceHostObservation::default())),
            ..Default::default()
        });
        input.block = device_block;
        msg.stream.clone_into(&mut input.source_stream);
        msg.subject.clone_into(&mut input.source_subject);
        input.source_sequence = msg.stream_seq;
        input.received_at_ns = msg.received_at_us.saturating_mul(1_000);
        let Some(state_input::Payload::InterfaceHostObservation(row)) = input.payload.as_mut() else {
            unreachable!()
        };
        row.observed_at_ns = observed_at_ns;
        device_uid.clone_into(&mut row.device_uid);
        interface_uid.clone_into(&mut row.interface_uid);
        host_ip.clone_into(&mut row.host_ip);
        host_id.clone_into(&mut row.host_id);
        partition.clone_into(&mut row.partition);
        row.if_index = if_index;
        let attrs = &mut row.attributes_json;
        attrs.clear();
        super::write_merged_tags_json(metadata.as_slice(), attrs);
        attrs.pop();
        for (key, value) in [("interface", interface), ("agent_id", agent_id), ("gateway_id", gateway)] {
            if !value.is_empty() && metadata.get(key).is_empty() {
                crate::transforms::candidates::string_field(attrs, key, value);
            }
        }
        attrs.push('}');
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
        key_buf.as_str().clone_into(&mut input.idempotency_key);
        outputs.state_inputs.push(input);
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
    outputs: &mut TransformOutputs,
) {
    let mut rec_id_buf = [0; 64];
    crate::transforms::ids::length_prefixed_key_id(
        &[Some(gateway_id.as_bytes()), Some(series_key.as_bytes()), Some(&timestamp_us.to_be_bytes())],
        &mut rec_id_buf,
    );
    let rec_id = std::str::from_utf8(&rec_id_buf).expect("hex record key");

    use crate::transforms::candidates::{emit, string_field};
    let slot = if unit.is_some() { 0 } else { 4 };
    let mut scratch = std::mem::take(&mut outputs.rule_records[slot]);
    let loaded = scratch.load(|dst| {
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
    let view = RecordView::from_metric(scratch.value.root());
    let matched = loaded
        && snap.index.visit_matches(serviceradar_rule_index::Signal::Metric, &view,
            &mut scratch.indexes, |rule, rev, fields, group, violated, recovery| {
                emit(outputs, ctx.candidate_inline_max_bytes(), rule, rev, fields, violated, recovery,
                    "metric", group, rec_id, timestamp_us,
                    scratch.value.root(), &scratch.json);
            });
    outputs.rule_records[slot] = scratch;
    if matched {
        return;
    }
    let Ok(rec_val) = serde_json::from_str::<serde_json::Value>(&outputs.rule_records[slot].json) else { return };
    let view = RecordView::from_metric(&rec_val);
    let matches = snap.index.match_metric(&view);
    if matches.is_empty() {
        return;
    }

    let max_inline_bytes = ctx.candidate_inline_max_bytes();
    let mut reference = String::new();
    crate::transforms::candidates::metric_reference(&mut reference, (&rec_val).into(), timestamp_us);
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
                stored_record_ref: reference.clone(),
                rule_read_fields_json: serde_json::to_string(&cand.rule_read_fields)
                    .unwrap_or_else(|_| "[]".to_owned()),
                seasonal_disposition: String::new(),
            },
            max_inline_bytes,
            Some(((&rec_val).into(), &cand.rule_read_fields)),
        );
    }
}
