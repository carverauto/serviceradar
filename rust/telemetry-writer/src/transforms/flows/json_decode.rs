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

//! JSON flow transform (`flows.raw.*`).

use std::net::IpAddr;

use serde_json::Value;

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::logs::wire;
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::identity::{ExDateTime, Part, hash_observation, parse_json_timestamp};
use super::{
    counter_i64, flow_source_label, infer_direction_label, ocsf_protocol_name, out_of_range,
    well_known_service, write_str_slice_json,
};

fn opt_json(v: Option<&Value>) -> Part<'_> {
    v.map_or(Part::Nil, Part::Json)
}

fn truthy(v: &Value) -> bool {
    !matches!(v, Value::Null | Value::Bool(false))
}

pub(super) fn transform_flow_json(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let val: Value = match serde_json::from_slice(msg.payload) {
        Ok(v) => v,
        Err(err) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json_flow".to_owned(),
                detail: err.to_string(),
            });
        }
    };
    let Some(obj) = val.as_object() else {
        return Ok(TransformOutcome::AckUnstored);
    };
    let src_ip_str = obj
        .get("src_addr")
        .or_else(|| obj.get("srcAddr"))
        .or_else(|| obj.get("sourceAddress"))
        .and_then(Value::as_str);
    let dst_ip_str = obj
        .get("dst_addr")
        .or_else(|| obj.get("dstAddr"))
        .or_else(|| obj.get("destinationAddress"))
        .and_then(Value::as_str);
    let src_ip_parsed = src_ip_str.and_then(|s| s.parse::<IpAddr>().ok());
    let dst_ip_parsed = dst_ip_str.and_then(|s| s.parse::<IpAddr>().ok());
    let number = |v: &Value| v.as_i64().or_else(|| v.as_str()?.trim().parse().ok());
    let protocol = obj.get("protocol").and_then(number);
    let proto = protocol
        .and_then(|v| u32::try_from(v).ok())
        .unwrap_or_default();
    let src_mac = obj
        .get("src_mac")
        .or_else(|| obj.get("srcMac"))
        .and_then(Value::as_str);
    let dst_mac = obj
        .get("dst_mac")
        .or_else(|| obj.get("dstMac"))
        .and_then(Value::as_str);
    let oui_snap = ctx.snapshots.oui_table.load();
    let src_vendor = oui_snap
        .as_deref()
        .and_then(|t| src_mac.and_then(|m| t.value.vendor_for_mac(m)));
    let dst_vendor = oui_snap
        .as_deref()
        .and_then(|t| dst_mac.and_then(|m| t.value.vendor_for_mac(m)));
    let app_snap = ctx.snapshots.flow_app_rules.load();
    let trie_snap = if src_ip_parsed.is_some() || dst_ip_parsed.is_some() {
        arena.network_tries_cache.get(&ctx.snapshots.network_tries)
    } else {
        None
    };
    let src_prov = trie_snap.and_then(|t| src_ip_parsed.and_then(|ip| t.value.provider_for(ip)));
    let dst_prov = trie_snap.and_then(|t| dst_ip_parsed.and_then(|ip| t.value.provider_for(ip)));
    let src_tags = trie_snap.and_then(|t| src_ip_parsed.and_then(|ip| t.value.prefix_tags_for(ip)));
    let dst_tags = trie_snap.and_then(|t| dst_ip_parsed.and_then(|ip| t.value.prefix_tags_for(ip)));

    let first = |keys: &[&str]| keys.iter().find_map(|k| obj.get(*k).filter(|v| truthy(v)));
    let timestamp = obj.get("timestamp").filter(|v| !v.is_null());
    let time = timestamp
        .and_then(parse_json_timestamp)
        .unwrap_or(ExDateTime::new(msg.received_at_us, 6));
    let time_us = time.unix_us;
    let start = first(&["start_time", "startTime"])
        .map(|v| parse_json_timestamp(v).unwrap_or(ExDateTime::new(msg.received_at_us, 6)));
    let end = first(&["end_time", "endTime"])
        .map(|v| parse_json_timestamp(v).unwrap_or(ExDateTime::new(msg.received_at_us, 6)));
    let mut counters = [None; 6];
    for (slot, value) in counters.iter_mut().zip([
        first(&["octets", "bytes"]),
        first(&["packets"]),
        first(&["bytes_in", "bytesIn"]),
        first(&["bytes_out", "bytesOut"]),
        first(&["packets_in", "packetsIn"]),
        first(&["packets_out", "packetsOut"]),
    ]) {
        if let Some(value) = value {
            let Some(n) = value.as_u64().filter(|&n| counter_i64(n).is_some()) else {
                return Ok(out_of_range("bytes/packets", value));
            };
            *slot = Some(n);
        }
    }
    let [bytes, packets, bytes_in, bytes_out, packets_in, packets_out] = counters;
    let bytes = super::counter_total(
        bytes.unwrap_or(0),
        bytes_in.unwrap_or(0),
        bytes_out.unwrap_or(0),
    );
    let packets = super::counter_total(
        packets.unwrap_or(0),
        packets_in.unwrap_or(0),
        packets_out.unwrap_or(0),
    );
    let (Some(bytes_i64), Some(packets_i64)) = (counter_i64(bytes), counter_i64(packets)) else {
        return Ok(out_of_range("bytes/packets", bytes.max(packets)));
    };
    let sampling_rate = first(&["sampling_rate", "samplingRate"])
        .and_then(|v| match v {
            Value::String(s) => s.parse::<i64>().ok(),
            other => other.as_i64(),
        })
        .filter(|&v| v > 0)
        .and_then(|v| i32::try_from(v).ok())
        .unwrap_or(1);
    let partition = obj
        .get("partition")
        .and_then(Value::as_str)
        .filter(|v| !v.is_empty())
        .unwrap_or("default");
    let sampler = first(&["sampler_address", "samplerAddress"]);
    let tcp_flags = obj.get("tcp_flags");
    let input_snmp = first(&["input_snmp", "inputSnmp"]);
    let output_snmp = first(&["output_snmp", "outputSnmp"]);
    let src_port_v = first(&["src_port", "srcPort", "sourcePort"]).and_then(number);
    let dst_port_v = first(&["dst_port", "dstPort", "destinationPort"]).and_then(number);
    let fallback = snapshot_client::FlowAppRulesSnapshot::default();
    let rules = app_snap.as_deref().map_or(&fallback, |r| &r.value);
    let dst_port = dst_port_v
        .and_then(|p| u32::try_from(p).ok())
        .unwrap_or_default();
    let app = rules.classify(
        partition,
        protocol.and_then(|n| n.try_into().ok()),
        src_ip_parsed,
        dst_ip_parsed,
        src_port_v.and_then(|n| n.try_into().ok()),
        dst_port_v.and_then(|n| n.try_into().ok()),
    );
    let parts = [
        Part::Time(time),
        opt_json(timestamp),
        Part::opt_str(src_ip_str),
        src_port_v.map_or(Part::Nil, Part::Int),
        Part::opt_str(dst_ip_str),
        dst_port_v.map_or(Part::Nil, Part::Int),
        opt_json(obj.get("protocol")),
        opt_json(sampler),
        Part::Unsigned(bytes),
        Part::Unsigned(packets),
        bytes_out.map_or(Part::Nil, Part::Unsigned),
        packets_out.map_or(Part::Nil, Part::Unsigned),
        Part::opt_time(start),
        Part::opt_time(end),
        Part::Nil,
        Part::Str(partition),
        opt_json(tcp_flags),
        opt_json(input_snmp),
        opt_json(output_snmp),
        obj.get("src_as")
            .and_then(Value::as_i64)
            .map_or(Part::Nil, Part::Int),
        obj.get("dst_as")
            .and_then(Value::as_i64)
            .map_or(Part::Nil, Part::Int),
        Part::Nil,
        Part::Nil,
        Part::Nil,
    ];
    let mut obs_id_buf = [0u8; 36];
    hash_observation(time_us, &parts, &mut arena.scratch_bytes, &mut obs_id_buf);
    let id = std::str::from_utf8(&obs_id_buf).unwrap_or("");
    let direction_label = infer_direction_label(bytes_in.unwrap_or(0), bytes_out.unwrap_or(0));
    let fit_i32 = |v: Option<&Value>| {
        v.and_then(Value::as_i64)
            .and_then(|v| i32::try_from(v).ok())
    };
    let uid = obj.get("uid").and_then(Value::as_i64).filter(|&v| v >= 0);

    if let Some(sink) = wire::find_sink(sinks, TableId::OcsfNetworkActivity) {
        sink.begin_row(ctx.msg_idx);
        sink.push_str(id); // 0
        sink.push_timestamp_micros(time_us); // 1
        sink.push_str(
            obj.get("device_uid")
                .or_else(|| obj.get("device_id"))
                .and_then(Value::as_str)
                .unwrap_or("unknown"),
        ); // 2
        sink.push_opt_str(obj.get("agent_id").and_then(Value::as_str)); // 3
        sink.push_opt_str(obj.get("event_type").and_then(Value::as_str)); // 4
        sink.push_str(
            obj.get("flow_source")
                .and_then(Value::as_str)
                .unwrap_or_else(|| flow_source_label(0, msg.subject)),
        ); // 5
        sink.push_opt_i64(uid); // 6
        sink.push_opt_str(obj.get("container_id").and_then(Value::as_str)); // 7
        sink.push_null(); // 8
        sink.push_opt_str(src_ip_str); // 9
        sink.push_opt_str(dst_ip_str); // 10
        sink.push_opt_i32(src_port_v.and_then(|v| i32::try_from(v).ok())); // 11
        sink.push_opt_i32(dst_port_v.and_then(|v| i32::try_from(v).ok())); // 12
        sink.push_opt_i32(protocol.and_then(|v| v.try_into().ok())); // 13
        sink.push_str(ocsf_protocol_name(proto)); // 14
        sink.push_opt_str(direction_label); // 15
        sink.push_opt_str(well_known_service(proto, dst_port)); // 16
        sink.push_str(app); // 17
        sink.push_i64(bytes_i64); // 18
        sink.push_i64(packets_i64); // 19
        sink.push_opt_timestamp_micros(start.map(|t| t.unix_us)); // 20
        sink.push_opt_timestamp_micros(end.map(|t| t.unix_us)); // 21
        sink.push_opt_i64(obj.get("src_as").and_then(Value::as_i64)); // 22
        sink.push_opt_i64(obj.get("dst_as").and_then(Value::as_i64)); // 23
        sink.push_opt_i32(fit_i32(tcp_flags)); // 24
        sink.push_str(partition); // 25
        sink.push_opt_i32(fit_i32(input_snmp)); // 26
        sink.push_opt_i32(fit_i32(output_snmp)); // 27
        sink.push_opt_str(src_mac); // 28
        sink.push_opt_str(dst_mac); // 29
        sink.push_opt_str(src_vendor); // 30
        sink.push_opt_str(dst_vendor); // 31
        sink.push_opt_str(src_prov); // 32
        sink.push_opt_str(dst_prov); // 33
        sink.push_opt_str((proto > 0).then_some("iana")); // 34
        sink.push_opt_str(direction_label.map(|_| "counters")); // 35
        sink.push_opt_str(well_known_service(proto, dst_port).map(|_| "well_known_port")); // 36
        if let Some(tags) = src_tags
            && !tags.is_empty()
        {
            write_str_slice_json(tags, &mut arena.scratch_str);
            sink.push_json_raw(&arena.scratch_str);
        } else {
            sink.push_null();
        } // 37
        if let Some(tags) = dst_tags
            && !tags.is_empty()
        {
            write_str_slice_json(tags, &mut arena.scratch_str);
            sink.push_json_raw(&arena.scratch_str);
        } else {
            sink.push_null();
        } // 38
        sink.push_opt_i64(bytes_in.and_then(counter_i64)); // 39
        sink.push_opt_i64(bytes_out.and_then(counter_i64)); // 40
        sink.push_opt_i64(packets_in.and_then(counter_i64)); // 41
        sink.push_opt_i64(packets_out.and_then(counter_i64)); // 42
        sink.push_i32(sampling_rate); // 43
        sink.push_i32(0); // 44
        sink.push_opt_str(sampler.and_then(Value::as_str)); // 45
        sink.push_null(); // 46
        sink.push_null(); // 47
        sink.push_null(); // 48
        sink.push_null(); // 49
        if let Err(err) = sink.end_row() {
            return Ok(super::row_rejected(&err));
        }
    }

    if let Some(exporter) = sampler.and_then(Value::as_str).filter(|s| !s.is_empty()) {
        super::emit_interfaces(
            msg,
            partition,
            exporter,
            [
                fit_i32(input_snmp).unwrap_or_default(),
                fit_i32(output_snmp).unwrap_or_default(),
            ],
            time_us,
            outputs,
        );
    }
    Ok(TransformOutcome::Stored)
}
