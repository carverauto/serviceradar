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

//! Pure zero-copy transform for `metrics.>` carrying
//! `serviceradar.metric.v1.MetricBatch` protobuf envelopes.

mod gnmi;
mod series_key;
pub(crate) use series_key::Series;
mod projection;
mod state_and_rules;
#[cfg(test)]
pub(crate) mod tests;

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
use state_and_rules::{SnmpFactMeta, emit_metric_state_inputs, evaluate_metric_rules};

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
    identity: [&'a str; 5],
    ingress_id: &'a str,
    ingress_ns: u64,
    has_schema: bool,
}

fn scan_header(payload: &[u8]) -> Result<BatchHeader<'_>, wire::WireError> {
    let mut batch = wire::WireReader::new(payload);
    let mut header = BatchHeader {
        resource: MetricResource::default(),
        emitted_at_ns: 0,
        identity: [""; 5],
        ingress_id: "",
        ingress_ns: 0,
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
            (3, wire::WIRE_LEN_DELIM) => {
                let mut identity = wire::WireReader::new(batch.read_len_delimited()?);
                while let Some((field, typ)) = identity.next_tag()? {
                    if (1..=5).contains(&field) && typ == wire::WIRE_LEN_DELIM {
                        header.identity[field as usize - 1] = identity.read_str()?;
                    } else {
                        identity.skip(typ)?;
                    }
                }
            }
            (4, wire::WIRE_LEN_DELIM) => header.ingress_id = batch.read_str()?,
            (5, wire::WIRE_VARINT) => header.ingress_ns = batch.read_varint()?,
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
    transform_projected(msg, ctx, arena, sinks, outputs, None)
}

pub(super) fn transform_projected(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
    edge: Option<(&str, &str)>,
) -> Result<TransformOutcome, TransformError> {
    let mut header = match scan_header(msg.payload) {
        Ok(h) => h,
        Err(e) => return Ok(MetricFailure::Wire(e).into_outcome()),
    };
    if !header.has_schema {
        return Ok(TransformOutcome::DeadLetter {
            reason: "unsupported_metric_schema".into(),
            detail: "expected serviceradar.metric.v1".into(),
        });
    }
    let mut gnmi_route_buf;
    let is_gnmi = gnmi::is_gnmi(msg.subject, header.identity[0]);
    // The DOM subscription carries a projection of the partitioned gNMI
    // batch. Only the identity-validated native route owns persistence.
    if edge.is_none() && msg.subject == "metrics.optical.dom" && is_gnmi {
        return Ok(TransformOutcome::AckUnstored);
    }
    if is_gnmi {
        if edge.is_some() {
            return Ok(gnmi::reject_edge_route());
        }
        gnmi_route_buf = gnmi::RouteBuf::new();
        let gnmi_route = match gnmi::validate(msg.subject, msg.payload, &mut gnmi_route_buf) {
            Ok(r) => r,
            Err(err) => return Ok(err.into_outcome()),
        };
        header.resource.partition = gnmi_route.partition;
        header.resource.device_id = gnmi_route.device;
        header.resource.agent_id = "";
        header.resource.gateway_id = "";
        header.resource.host_id = "";
        header.resource.host_ip = "";
        header.resource.target_device_ip = "";
        header.identity = [
            "gnmi",
            "serviceradar.metric.v1",
            gnmi_route.collector,
            "collector",
            "",
        ];
    } else if let Some((producer, id)) = edge {
        let agent = msg.ingest_agent_id;
        header.resource.agent_id = agent;
        header.resource.partition = msg.ingest_partition;
        let (source, assignment, kind) = match producer {
            "plugin" => {
                header.resource.gateway_id = "";
                header.resource.service_name = "plugin-telemetry";
                ("wasm-plugin", id, "plugin")
            }
            "addon" => {
                header.resource.gateway_id = "";
                header.resource.service_name = "addon-telemetry";
                ("native-addon", "addon-telemetry", "native-addon")
            }
            "agent" => {
                let source = header.identity[0];
                let kind = match source {
                    "mtr-metrics" => "mtr-checker",
                    "sweep-metrics" => "sweep",
                    "snmp-metrics" | "sysmon-metrics" | "icmp-metrics" | "rperf-metrics" => "agent",
                    _ => return Ok(TransformOutcome::AckUnstored),
                };
                (source, agent, kind)
            }
            _ => return Ok(TransformOutcome::AckUnstored),
        };
        header.identity = [source, "serviceradar.metric.v1", assignment, kind, agent];
        header.ingress_ns = (msg.received_at_us.max(0) as u64).saturating_mul(1000);
        header.ingress_id = msg.nats_msg_id.unwrap_or_default();
    }
    let resource = header.resource;
    let (partition, agent_id) = if is_gnmi {
        (resource.partition, "")
    } else {
        (
            or_default(resource.partition.trim(), msg.ingest_partition.trim()),
            or_default(resource.agent_id, msg.ingest_agent_id),
        )
    };
    let env = MetricEnv {
        msg,
        ctx,
        resource,
        projected: edge.is_some(),
        is_gnmi,
        header,
        partition,
        agent_id,
        gateway_id: or_default(resource.gateway_id.trim(), "unknown"),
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
    projected: bool,
    is_gnmi: bool,
    header: BatchHeader<'a>,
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
    let mut point_meta = TagSet::new();
    let mut sorted_tags = [("", ""); series_key::MAX_STACK_TAGS];
    let attribution = env.ctx.snapshots.device_attribution.load();
    let [source, _, assignment, _, attestor] = env.header.identity;
    let host = source == "sysmon-metrics";
    let linked = attribution
        .as_ref()
        .filter(|_| host)
        .and_then(|a| a.value.device_by_agent_id(env.agent_id));
    let fixed_device = linked.or_else(|| {
        non_empty(env.resource.device_id).map(|reference| {
            if source == "wasm-plugin"
                && !attestor.trim().is_empty()
                && !assignment.trim().is_empty()
            {
                attribution
                    .as_ref()
                    .and_then(|index| {
                        index.value.plugin_device(
                            assignment.trim(),
                            env.agent_id,
                            env.partition,
                            reference.trim(),
                        )
                    })
                    .unwrap_or(reference)
            } else {
                reference
            }
        })
    });
    let mut metric_sink = wire::find_sink(sinks, TableId::TimeseriesMetrics);
    let mut metric_idx: usize = 0;
    let mut series_slot = 0;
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
        let mut metadata = TagSet::new();
        let mut kind = 0;
        let mut monotonic = false;
        let mut metric_snmp_meta = SnmpFactMeta::default();
        metric_tags.clear();

        while let Some((mtag, mwt)) = mr.next_tag()? {
            match (mtag, mwt) {
                (1, wire::WIRE_LEN_DELIM) => metric_name = mr.read_str()?,
                (2, wire::WIRE_LEN_DELIM) => metric_type = mr.read_str()?,
                (3, wire::WIRE_VARINT) => kind = mr.read_varint()?,
                (5, wire::WIRE_VARINT) => monotonic = mr.read_varint()? != 0,
                (4, wire::WIRE_VARINT) => temporality = mr.read_varint()?,
                (6, wire::WIRE_LEN_DELIM) => unit = non_empty(mr.read_str()?),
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
                    if env.projected && k == "ingress_timestamp_unix_nano" {
                        continue;
                    }
                    if !metadata.insert(k, v) {
                        return Err(MetricFailure::TagLimit);
                    }
                    metric_snmp_meta.apply(k, v);
                }
                _ => mr.skip(mwt)?,
            }
        }
        for (name, value) in ["source", "payload_kind", "producer_id", "producer_kind"]
            .into_iter()
            .zip(env.header.identity)
        {
            if !env.projected && !metric_tags.add_default(name, value) {
                return Err(MetricFailure::TagLimit);
            }
        }
        let metric_name = or_default(metric_name.trim(), "unknown");
        let metric_type = or_default(
            metric_type.trim(),
            match kind {
                2 => "sum",
                3 => "histogram",
                _ => "gauge",
            },
        );
        let is_delta = temporality == TEMPORALITY_DELTA;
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
        let matching = rule_snap
            .as_ref()
            .filter(|snap| snap.value.index.may_match_metric(metric_name));
        let mut tag_prefix = 0;
        let mut shared_metadata = false;
        let (mut identity, mut dimensions, mut metadata_span) = (None, None, None);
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
            point_meta.reset_from(&metadata);
            let mut point_fields = false;
            let mut raw_type = 0;
            let mut start_ns = 0;
            let mut reset = "";
            let mut snmp_meta = metric_snmp_meta;
            merged.reset_from(&metric_tags);

            while let Some((ptag, pwt)) = pr.next_tag()? {
                match (ptag, pwt) {
                    (1, wire::WIRE_FIXED64) => value = pr.read_f64()?,
                    (2, wire::WIRE_LEN_DELIM) => raw_value = pr.read_str()?,
                    (3, wire::WIRE_VARINT) => raw_type = pr.read_varint()?,
                    (5, wire::WIRE_VARINT) => start_ns = pr.read_varint()?,
                    (6, wire::WIRE_LEN_DELIM) => reset = pr.read_str()?,
                    (4, wire::WIRE_VARINT) => observed_ns = pr.read_varint()?,
                    (7, wire::WIRE_VARINT) => if_index = pr.read_varint()? as i32,
                    (8, wire::WIRE_LEN_DELIM) => interface_uid = pr.read_str()?,
                    (9, wire::WIRE_LEN_DELIM) => {
                        point_fields = true;
                        let hint = pr.read_str()?;
                        if !point_meta.add_default("series_identity_hint", hint) {
                            return Err(MetricFailure::TagLimit);
                        }
                    }
                    (20, wire::WIRE_LEN_DELIM) => {
                        let (k, v) = wire::read_string_map_entry(pr.read_len_delimited()?)?;
                        if !merged.insert(k, v) {
                            return Err(MetricFailure::TagLimit);
                        }
                    }
                    (21, wire::WIRE_LEN_DELIM) => {
                        point_fields = true;
                        let (k, v) = wire::read_string_map_entry(pr.read_len_delimited()?)?;
                        if env.projected && k == "ingress_timestamp_unix_nano" {
                            continue;
                        }
                        if !point_meta.insert(k, v) {
                            return Err(MetricFailure::TagLimit);
                        }
                        snmp_meta.apply(k, v);
                    }
                    _ => pr.skip(pwt)?,
                }
            }

            let cur_point_idx = point_idx;
            point_idx += 1;

            if env.projected {
                for (name, value) in ["source", "payload_kind", "producer_id", "producer_kind"]
                    .into_iter()
                    .zip(env.header.identity)
                {
                    if !merged.insert(name, value) {
                        return Err(MetricFailure::TagLimit);
                    }
                }
                if !point_meta.insert("ingress_id", env.header.ingress_id) {
                    return Err(MetricFailure::TagLimit);
                }
            }
            let timestamp_us = if observed_ns > 0 {
                (observed_ns / 1_000) as i64
            } else if env.header.emitted_at_ns > 0 {
                (env.header.emitted_at_ns / 1_000) as i64
            } else {
                msg.received_at_us
            };

            if !merged.add_default("interface_uid", interface_uid)
                || (!env.resource.host_id.is_empty()
                    && !merged.insert("host_id", env.resource.host_id))
            {
                return Err(MetricFailure::TagLimit);
            }
            let target = if env.is_gnmi {
                ""
            } else if env.target_ip.is_empty() {
                [
                    merged.get("host"),
                    point_meta.get("target_device_ip"),
                    merged.get("target"),
                ]
                .into_iter()
                .find(|v| !v.is_empty())
                .unwrap_or_default()
            } else {
                env.target_ip
            };
            let state_partition = or_default(env.partition, "default");
            let ip_device = if fixed_device.is_none()
                && !host
                && merged.get("web_property_id").trim().is_empty()
            {
                attribution
                    .as_ref()
                    .and_then(|a| a.value.device_by_confirmed_ip_str(state_partition, target))
            } else {
                None
            };
            let device = fixed_device.or(ip_device).unwrap_or_default();
            let producer_index = (if_index > 0).then_some(if_index);
            if linked.is_some()
                && if_index == 0
                && matches!(
                    metric_name,
                    "network.bytes_recv"
                        | "network.bytes_sent"
                        | "network.packets_recv"
                        | "network.packets_sent"
                )
            {
                if_index = attribution
                    .as_ref()
                    .and_then(|a| a.value.recent_interface(device, merged.get("interface")))
                    .unwrap_or(0);
            }
            let opt_if_index = (if_index > 0).then_some(if_index);
            let text = (!point_meta.as_slice().is_empty()
                && point_meta.get("non_numeric") == "true")
                || (env.is_gnmi && raw_type == 5);
            let interface = !text
                && host
                && metric_name == "network.bytes_recv"
                && if_index > 0
                && !device.is_empty()
                && !point_meta.get("interface_kind").is_empty()
                && matches!(
                    point_meta.get("oper_state"),
                    "up" | "down"
                        | "testing"
                        | "unknown"
                        | "dormant"
                        | "notpresent"
                        | "lowerlayerdown"
                )
                && ![
                    point_meta.get("if_name"),
                    point_meta.get("interface"),
                    merged.get("interface"),
                ]
                .iter()
                .all(|s| s.is_empty());
            let gnmi_transceiver =
                env.is_gnmi && !device.is_empty() && metric_name.starts_with("gnmi.transceiver.");
            let gnmi_platform =
                env.is_gnmi && !device.is_empty() && metric_name.starts_with("gnmi.platform.");
            let gnmi_state = gnmi_transceiver || gnmi_platform;
            if (!env.is_gnmi && (interface || !snmp_meta.oid.is_empty())) || gnmi_state {
                let before = outputs.state_inputs.len();
                let mut number = wire::StackStr::<384>::new();
                let raw = if raw_value.is_empty() && !text {
                    use std::fmt::Write as _;
                    write!(&mut number, "{value}").unwrap();
                    number.as_str()
                } else {
                    raw_value
                };
                let effective_snmp_meta = if gnmi_state {
                    let comp = merged.get("component");
                    let iface_attr = merged.get("interface");
                    let idx = if !iface_attr.is_empty() {
                        iface_attr
                    } else {
                        comp
                    };
                    SnmpFactMeta {
                        oid: metric_name,
                        oid_index: idx,
                        oid_name: metric_name,
                        data_type: if gnmi_transceiver {
                            "gnmi_transceiver"
                        } else {
                            "gnmi_platform"
                        },
                        snmp_profile_id: "",
                        plugin_package_id: "",
                    }
                } else {
                    snmp_meta
                };
                emit_metric_state_inputs(
                    msg,
                    device,
                    state_partition,
                    env.agent_id,
                    metric_name,
                    raw,
                    effective_snmp_meta,
                    metric_idx,
                    cur_point_idx,
                    if_index,
                    interface_uid,
                    target,
                    timestamp_us,
                    interface,
                    &point_meta,
                    &merged,
                    merged.get("interface"),
                    env.gateway_id,
                    env.resource.host_id,
                    ip_device.is_some(),
                    outputs,
                )?;
                produced |= outputs.state_inputs.len() > before;
            }
            if text {
                continue;
            }
            let shared = !point_fields
                && raw_value.is_empty()
                && raw_type == 0
                && start_ns == 0
                && reset.is_empty();
            if !shared || !shared_metadata {
                projection::metadata(
                    &mut point_meta,
                    &mut arena.metric_metadata,
                    &env.header,
                    kind,
                    temporality,
                    monotonic,
                    counter_width,
                    raw_value,
                    raw_type,
                    start_ns,
                    reset,
                )?;
            }
            shared_metadata = shared;
            let mut hasher = prefix_hasher;
            let mut first = prefix_first;
            if env.target_ip.is_empty() {
                feed_md5_component(&mut hasher, &mut first, "target_device_ip", target);
            }
            let mut series_key_hex = [0u8; 32];
            series_key::point_json(
                &metric_tags,
                &merged,
                &mut tag_prefix,
                &mut arena.scratch_str,
            );
            finalize_series_key(
                hasher,
                first,
                producer_index,
                merged.as_slice(),
                &mut sorted_tags,
                &mut series_key_hex,
                &arena.scratch_str,
                &mut arena.metric_series[series_slot],
            );
            series_slot = (series_slot + 1) % arena.metric_series.len();
            // SAFETY: hex digits are strictly ASCII.
            let series_key = unsafe { std::str::from_utf8_unchecked(&series_key_hex[..]) };

            if let Some(sink) = metric_sink.as_deref_mut() {
                sink.begin_row(env.ctx.msg_idx);
                sink.push_timestamp_micros(timestamp_us); // 0: timestamp
                sink.push_str(env.gateway_id); // 1: gateway_id
                sink.push_str(series_key); // 2: series_key
                sink.repeat_fields(&mut identity, fixed_device.is_some(), |sink| {
                    sink.push_str(env.agent_id); // 3: agent_id
                    sink.push_str(metric_name); // 4: metric_name
                    sink.push_str(metric_type); // 5: metric_type
                    sink.push_opt_str(non_empty(device)); // 6: device_id
                });
                sink.push_f64(value); // 7: value
                sink.repeat_fields(
                    &mut dimensions,
                    opt_if_index.is_none() && !env.target_ip.is_empty(),
                    |sink| {
                        sink.push_opt_str(unit); // 8: unit
                        sink.push_opt_i32(opt_if_index); // 9: if_index
                        sink.push_opt_str(non_empty(env.partition)); // 10: partition
                        sink.push_opt_f64(scale); // 11: scale
                        sink.push_bool(is_delta); // 12: is_delta
                        sink.push_opt_i32(counter_width); // 13: counter_width
                        sink.push_opt_str(non_empty(target)); // 14: target_device_ip
                    },
                );
                sink.push_json_raw(&arena.scratch_str);
                sink.repeat_fields(&mut metadata_span, shared, |sink| {
                    sink.push_json_raw(&arena.metric_metadata);
                });
                sink.end_row().map_err(wire::WireError::from)?;
                produced = true;
            }

            if let Some(snap) = matching {
                evaluate_metric_rules(
                    env.ctx,
                    &snap.value,
                    metric_name,
                    metric_type,
                    unit,
                    env.gateway_id,
                    device,
                    env.resource.service_name,
                    env.agent_id,
                    env.partition,
                    series_key,
                    value,
                    timestamp_us,
                    &arena.scratch_str,
                    &arena.metric_metadata,
                    outputs,
                )?;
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
