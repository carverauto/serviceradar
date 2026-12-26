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

//! Pure zero-copy transform for `metrics.>` and `telemetry.*` carrying
//! `serviceradar.metric.v1.MetricBatch` protobuf envelopes.

mod series_key;
mod state_and_rules;
#[cfg(test)]
mod tests;

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::ids::Md5;
use crate::transforms::logs::wire;
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use series_key::{
    MetricResource, TagSet, feed_md5_component, finalize_series_key, scan_resource,
    write_merged_tags_json,
};
use state_and_rules::{SnmpFactMeta, emit_non_numeric_state_inputs, evaluate_metric_rules};

const TEMPORALITY_DELTA: u64 = 1;

enum MetricFailure {
    Wire(wire::WireError),
    TagLimit,
}

impl From<wire::WireError> for MetricFailure {
    fn from(e: wire::WireError) -> Self {
        Self::Wire(e)
    }
}

impl MetricFailure {
    fn into_outcome(self) -> TransformOutcome {
        match self {
            Self::Wire(e) => e.into_dead_letter("invalid_metric_batch_protobuf"),
            Self::TagLimit => TransformOutcome::DeadLetter {
                reason: "metric_tag_limit_exceeded".to_owned(),
                detail: format!("more than {} distinct tag keys", series_key::MAX_STACK_TAGS),
            },
        }
    }
}

struct BatchHeader<'a> {
    resource: MetricResource<'a>,
    emitted_at_ns: u64,
    has_schema: bool,
}

fn scan_header(payload: &[u8]) -> Result<BatchHeader<'_>, wire::WireError> {
    let mut batch = wire::WireReader::new(payload);
    let mut header = BatchHeader {
        resource: MetricResource::default(),
        emitted_at_ns: 0,
        has_schema: false,
    };
    while let Some((tag, wt)) = batch.next_tag()? {
        match (tag, wt) {
            (1, wire::WIRE_LEN_DELIM) => {
                header.has_schema = batch.read_str()? == "serviceradar.metric.v1";
            }
            (2, wire::WIRE_LEN_DELIM) => {
                header.resource = scan_resource(batch.read_len_delimited()?)?;
            }
            (6, wire::WIRE_VARINT) => header.emitted_at_ns = batch.read_varint()?,
            _ => batch.skip(wt)?,
        }
    }
    Ok(header)
}

pub fn transform(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let header = match scan_header(msg.payload) {
        Ok(h) => h,
        Err(e) => return Ok(MetricFailure::Wire(e).into_outcome()),
    };
    if !header.has_schema && msg.payload.is_empty() {
        return Ok(TransformOutcome::AckUnstored);
    }
    let resource = header.resource;
    let env = MetricEnv {
        msg,
        ctx,
        resource,
        emitted_at_ns: header.emitted_at_ns,
        partition: or_default(resource.partition, msg.ingest_partition),
        agent_id: or_default(resource.agent_id, msg.ingest_agent_id),
        gateway_id: or_default(resource.gateway_id, "default"),
        target_ip: or_default(resource.target_device_ip, resource.host_ip),
    };
    match emit_metrics(&env, arena, sinks, outputs) {
        Ok(true) => Ok(TransformOutcome::Stored),
        Ok(false) => Ok(TransformOutcome::AckUnstored),
        Err(f) => Ok(f.into_outcome()),
    }
}

struct MetricEnv<'a> {
    msg: &'a MessageView<'a>,
    ctx: &'a TransformContext<'a>,
    resource: MetricResource<'a>,
    emitted_at_ns: u64,
    partition: &'a str,
    agent_id: &'a str,
    gateway_id: &'a str,
    target_ip: &'a str,
}

/// Streams every `Metric` (tag 20) and its `MetricPoint`s (tag 20) with zero
/// heap allocation. Returns whether anything was stored or emitted.
fn emit_metrics(
    env: &MetricEnv<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<bool, MetricFailure> {
    let msg = env.msg;
    let rule_snap = env.ctx.snapshots.rule_set.load();
    let mut batch = wire::WireReader::new(msg.payload);
    let mut produced = false;
    let mut metric_tags = TagSet::new();
    let mut merged = TagSet::new();
    let mut metric_idx: usize = 0;

    while let Some((tag, wt)) = batch.next_tag()? {
        if tag != 20 || wt != wire::WIRE_LEN_DELIM {
            batch.skip(wt)?;
            continue;
        }
        let m_bytes = batch.read_len_delimited()?;
        let mut mr = wire::WireReader::new(m_bytes);
        let mut metric_name = "";
        let mut metric_type = "";
        let mut temporality: u64 = 0;
        let mut unit: Option<&str> = None;
        let mut scale: Option<f64> = None;
        let mut counter_width: Option<i32> = None;
        let mut metric_non_numeric = false;
        let mut metric_snmp_meta = SnmpFactMeta::default();
        metric_tags.clear();

        while let Some((mtag, mwt)) = mr.next_tag()? {
            match (mtag, mwt) {
                (1, wire::WIRE_LEN_DELIM) => metric_name = mr.read_str()?,
                (2, wire::WIRE_LEN_DELIM) => metric_type = mr.read_str()?,
                (4, wire::WIRE_VARINT) => temporality = mr.read_varint()?,
                (6, wire::WIRE_LEN_DELIM) => {
                    let u = mr.read_str()?;
                    unit = (!u.is_empty()).then_some(u);
                }
                (7, wire::WIRE_FIXED64) => {
                    let s = mr.read_f64()?;
                    scale = (s.is_finite() && s != 0.0).then_some(s);
                }
                (8, wire::WIRE_VARINT) => {
                    let w = mr.read_varint()?;
                    counter_width = i32::try_from(w).ok().filter(|&w| w > 0);
                }
                (30, wire::WIRE_LEN_DELIM) => {
                    let (k, v) = wire::read_string_map_entry(mr.read_len_delimited()?)?;
                    if !metric_tags.insert(k, v) {
                        return Err(MetricFailure::TagLimit);
                    }
                }
                (31, wire::WIRE_LEN_DELIM) => {
                    let (k, v) = wire::read_string_map_entry(mr.read_len_delimited()?)?;
                    if k == "non_numeric" && v == "true" {
                        metric_non_numeric = true;
                    } else {
                        metric_snmp_meta.apply(k, v);
                    }
                }
                _ => mr.skip(mwt)?,
            }
        }
        let is_delta = (temporality != 0).then_some(temporality == TEMPORALITY_DELTA);

        // Pre-hash the metric-level MD5 prefix ONCE per Metric (copied on stack per point).
        let mut prefix_hasher = Md5::new();
        let mut prefix_first = true;
        for (name, value) in [
            ("metric_type", metric_type),
            ("metric_name", metric_name),
            ("partition", env.partition),
            ("agent_id", env.agent_id),
            ("device_id", env.resource.device_id),
            ("target_device_ip", env.target_ip),
        ] {
            feed_md5_component(&mut prefix_hasher, &mut prefix_first, name, value);
        }

        let mut mr2 = wire::WireReader::new(m_bytes);
        let mut point_idx: usize = 0;
        while let Some((mtag, mwt)) = mr2.next_tag()? {
            if mtag != 20 || mwt != wire::WIRE_LEN_DELIM {
                mr2.skip(mwt)?;
                continue;
            }
            let p_bytes = mr2.read_len_delimited()?;
            let mut pr = wire::WireReader::new(p_bytes);
            let mut value: f64 = 0.0;
            let mut raw_value: &str = "";
            let mut observed_ns: u64 = 0;
            let mut if_index: i32 = 0;
            let mut interface_uid: &str = "";
            let mut point_non_numeric = false;
            let mut snmp_meta = metric_snmp_meta;
            merged.reset_from(&metric_tags);

            while let Some((ptag, pwt)) = pr.next_tag()? {
                match (ptag, pwt) {
                    (1, wire::WIRE_FIXED64) => value = pr.read_f64()?,
                    (2, wire::WIRE_LEN_DELIM) => raw_value = pr.read_str()?,
                    (4, wire::WIRE_VARINT) => observed_ns = pr.read_varint()?,
                    (7, wire::WIRE_VARINT) => if_index = pr.read_varint()? as i32,
                    (8, wire::WIRE_LEN_DELIM) => interface_uid = pr.read_str()?,
                    (20, wire::WIRE_LEN_DELIM) => {
                        let (k, v) = wire::read_string_map_entry(pr.read_len_delimited()?)?;
                        if !merged.insert(k, v) {
                            return Err(MetricFailure::TagLimit);
                        }
                    }
                    (21, wire::WIRE_LEN_DELIM) => {
                        let (k, v) = wire::read_string_map_entry(pr.read_len_delimited()?)?;
                        if k == "non_numeric" && v == "true" {
                            point_non_numeric = true;
                        } else {
                            snmp_meta.apply(k, v);
                        }
                    }
                    _ => pr.skip(pwt)?,
                }
            }

            let cur_point_idx = point_idx;
            point_idx += 1;

            let timestamp_us = if observed_ns > 0 {
                (observed_ns / 1_000) as i64
            } else if env.emitted_at_ns > 0 {
                (env.emitted_at_ns / 1_000) as i64
            } else {
                msg.received_at_us
            };
            let opt_if_index = (if_index > 0).then_some(if_index);

            if metric_non_numeric || point_non_numeric {
                emit_non_numeric_state_inputs(
                    msg,
                    env.resource.device_id,
                    env.partition,
                    env.agent_id,
                    metric_name,
                    raw_value,
                    snmp_meta,
                    metric_idx,
                    cur_point_idx,
                    if_index,
                    interface_uid,
                    env.target_ip,
                    timestamp_us,
                    p_bytes,
                    outputs,
                )?;
                produced = true;
                continue;
            }

            let mut series_key_hex = [0u8; 32];
            finalize_series_key(
                prefix_hasher,
                prefix_first,
                opt_if_index,
                merged.as_slice(),
                &mut series_key_hex,
            );
            // SAFETY: hex digits are strictly ASCII.
            let series_key = unsafe { std::str::from_utf8_unchecked(&series_key_hex[..]) };

            write_merged_tags_json(merged.as_slice(), &mut arena.scratch_str);

            if let Some(sink) = wire::find_sink(sinks, TableId::TimeseriesMetrics) {
                sink.begin_row(env.ctx.msg_idx);
                sink.push_timestamp_micros(timestamp_us); // 0: timestamp
                sink.push_str(env.gateway_id); // 1: gateway_id
                sink.push_str(series_key); // 2: series_key
                sink.push_str(env.agent_id); // 3: agent_id
                sink.push_str(metric_name); // 4: metric_name
                sink.push_str(metric_type); // 5: metric_type
                sink.push_opt_str(non_empty(env.resource.device_id)); // 6: device_id
                sink.push_f64(value); // 7: value
                sink.push_opt_str(unit); // 8: unit
                sink.push_opt_i32(opt_if_index); // 9: if_index
                sink.push_opt_str(non_empty(env.partition)); // 10: partition
                sink.push_opt_f64(scale); // 11: scale
                sink.push_opt_bool(is_delta); // 12: is_delta
                sink.push_opt_i32(counter_width); // 13: counter_width
                sink.push_opt_str(non_empty(env.target_ip)); // 14: target_device_ip
                sink.push_json_raw(&arena.scratch_str); // 15: tags
                sink.end_row().map_err(wire::WireError::from)?;
                produced = true;
            }

            if let Some(snap) = rule_snap.as_ref()
                && snap.value.index.may_match_metric(metric_name, metric_type, merged.as_slice(), &[
                        ("unit", unit.unwrap_or_default()),
                        ("gateway_id", env.gateway_id),
                        ("device_id", env.resource.device_id),
                        ("agent_id", env.agent_id),
                        ("partition", env.partition),
                        ("series_key", series_key),
                    ])
            {
                evaluate_metric_rules(
                    env.ctx,
                    &snap.value,
                    metric_name,
                    metric_type,
                    unit,
                    env.gateway_id,
                    env.resource.device_id,
                    env.resource.service_name,
                    env.agent_id,
                    env.partition,
                    series_key,
                    value,
                    timestamp_us,
                    &arena.scratch_str,
                    outputs,
                );
            }
        }
        metric_idx += 1;
    }
    Ok(produced)
}

#[inline]
fn or_default<'a>(value: &'a str, default: &'a str) -> &'a str {
    if value.is_empty() { default } else { value }
}

#[inline]
fn non_empty(s: &str) -> Option<&str> {
    if s.is_empty() { None } else { Some(s) }
}
