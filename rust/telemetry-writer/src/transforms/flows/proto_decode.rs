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

//! Protobuf flow transform (`flows.raw.*`).

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::logs::wire;
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::identity::{ExDateTime, hash_proto_observation};
use super::proto_emit::{FlowRowView, emit_bgp_observation, emit_flow_row};
use super::proto_scan::{scan_attributed_flow, scan_flow_message};
use super::{
    counter_i64, flow_source_label, infer_direction_label, non_empty, ocsf_protocol_name,
    out_of_range, well_known_service,
};

/// Estimates the number of non-empty frames without decoding individual flows.
/// A malformed envelope can yield a partial count even if the entire batch is rejected.
pub(super) fn count_batch_frames(payload: &[u8]) -> u64 {
    if payload.is_empty() {
        return 0;
    }
    let mut r = wire::WireReader::new(payload);
    let mut count = 0u64;
    while let Ok(Some((tag, wt))) = r.next_tag() {
        if tag == 1 && wt == wire::WIRE_LEN_DELIM {
            match r.read_len_delimited() {
                Ok(frame) if !frame.is_empty() => count += 1,
                Ok(_) => {}
                Err(_) => return count.max(1),
            }
        } else if r.skip(wt).is_err() {
            return count.max(1);
        }
    }
    count
}

pub(super) fn transform_flow_batch_protobuf(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let sink_cp = wire::find_sink(sinks, TableId::OcsfNetworkActivity).map(|s| s.checkpoint());
    let state_len = outputs.state_inputs.len();
    let seen_len = outputs.pending_seen_keys.len();
    let result = transform_flow_batch_frames(msg, ctx, arena, sinks, outputs);
    if !matches!(
        result,
        Ok(TransformOutcome::Stored | TransformOutcome::AckUnstored)
    ) {
        if let Some(cp) = sink_cp
            && let Some(sink) = wire::find_sink(sinks, TableId::OcsfNetworkActivity)
        {
            sink.restore(cp);
        }
        outputs.truncate_state_and_seen(state_len, seen_len);
    }
    result
}

fn transform_flow_batch_frames(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let mut r = wire::WireReader::new(msg.payload);
    let mut saw_frame_field = false;
    let mut stored = 0usize;
    let mut frame_idx = 0usize;
    while let Some((tag, wt)) = match r.next_tag() {
        Ok(next) => next,
        Err(e) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_flow_batch_protobuf".to_owned(),
                detail: e.msg().to_owned(),
            });
        }
    } {
        if tag == 1 {
            if wt != wire::WIRE_LEN_DELIM {
                return Ok(TransformOutcome::DeadLetter {
                    reason: "invalid_flow_batch_protobuf".to_owned(),
                    detail: "flow batch field 1 must be length-delimited".to_owned(),
                });
            }
            let frame = match r.read_len_delimited() {
                Ok(bytes) => bytes,
                Err(e) => {
                    return Ok(TransformOutcome::DeadLetter {
                        reason: "invalid_flow_batch_protobuf".to_owned(),
                        detail: e.msg().to_owned(),
                    });
                }
            };
            saw_frame_field = true;
            if frame.is_empty() {
                continue;
            }
            let outcome = transform_flow_protobuf_bytes(
                frame,
                false,
                Some(frame_idx),
                msg,
                ctx,
                arena,
                sinks,
                outputs,
            )?;
            if outcome != TransformOutcome::Stored {
                return Ok(outcome);
            }
            frame_idx += 1;
            stored += 1;
        } else if matches!(wt, wire::WIRE_START_GROUP | wire::WIRE_END_GROUP) {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_flow_batch_protobuf".to_owned(),
                detail: "groups are not valid in proto3".to_owned(),
            });
        } else if let Err(e) = r.skip(wt) {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_flow_batch_protobuf".to_owned(),
                detail: e.msg().to_owned(),
            });
        }
    }
    if !saw_frame_field {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_flow_batch_protobuf".to_owned(),
            detail: "no FlowBatch frames field".to_owned(),
        });
    }
    if stored == 0 {
        Ok(TransformOutcome::AckUnstored)
    } else {
        Ok(TransformOutcome::Stored)
    }
}

pub(super) fn transform_flow_protobuf(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    transform_flow_protobuf_bytes(msg.payload, true, None, msg, ctx, arena, sinks, outputs)
}

#[allow(clippy::too_many_arguments)]
fn transform_flow_protobuf_bytes(
    payload: &[u8],
    allow_attributed: bool,
    batch_idx: Option<usize>,
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let decoded = if allow_attributed && payload.first() == Some(&0x0a) {
        scan_attributed_flow(payload).map(|(f, a)| (f, Some(a)))
    } else {
        scan_flow_message(payload).map(|f| (f, None))
    };
    let (flow, attr) = match decoded {
        Ok(pair) => pair,
        Err(e) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_flow_protobuf".to_owned(),
                detail: e.msg().to_owned(),
            });
        }
    };

    let partition = attr
        .as_ref()
        .and_then(|a| non_empty(a.partition))
        .unwrap_or("default");

    let mut src_ip_buf = wire::StackStr::<64>::new();
    let src_ip = wire::format_ip_bytes(flow.src_addr, &mut src_ip_buf);
    let mut dst_ip_buf = wire::StackStr::<64>::new();
    let dst_ip = wire::format_ip_bytes(flow.dst_addr, &mut dst_ip_buf);
    let mut sampler_buf = wire::StackStr::<64>::new();
    let sampler_ip = wire::format_ip_bytes(flow.sampler_addr, &mut sampler_buf);

    let mut src_mac_buf = [0u8; 17];
    let src_mac = wire::format_mac_u64(flow.src_mac, &mut src_mac_buf);
    let mut dst_mac_buf = [0u8; 17];
    let dst_mac = wire::format_mac_u64(flow.dst_mac, &mut dst_mac_buf);

    // Zero-allocation snapshot lookups (OUI, app classifier, provider/prefix tries).
    let oui_snap = if flow.src_mac | flow.dst_mac == 0 {
        None
    } else {
        arena.oui_cache.get(&ctx.snapshots.oui_table)
    };
    let vendor = |mac: u64| {
        if mac == 0 {
            return None;
        }
        oui_snap?
            .value
            .vendor_for_oui(((mac >> 24) & 0x00ff_ffff) as u32)
    };
    let src_mac_vendor = vendor(flow.src_mac);
    let dst_mac_vendor =
        if flow.src_mac != 0 && flow.dst_mac != 0 && flow.src_mac >> 24 == flow.dst_mac >> 24 {
            src_mac_vendor
        } else {
            vendor(flow.dst_mac)
        };

    let fallback = snapshot_client::FlowAppRulesSnapshot::default();
    let rules = arena
        .app_rules_cache
        .get(&ctx.snapshots.flow_app_rules)
        .map_or(&fallback, |r| &r.value);
    let app = rules.classify(
        partition,
        flow.proto.try_into().ok().filter(|p| *p != 0),
        src_ip.map(|v| v.0),
        dst_ip.map(|v| v.0),
        flow.src_port.try_into().ok().filter(|p| *p != 0),
        flow.dst_port.try_into().ok().filter(|p| *p != 0),
    );
    let trie_snap = if src_ip.is_some() || dst_ip.is_some() {
        arena.network_tries_cache.get(&ctx.snapshots.network_tries)
    } else {
        None
    };
    let src_provider = trie_snap.and_then(|t| src_ip.and_then(|(ip, _)| t.value.provider_for(ip)));
    let dst_provider = trie_snap.and_then(|t| dst_ip.and_then(|(ip, _)| t.value.provider_for(ip)));
    let src_tags = trie_snap.and_then(|t| src_ip.and_then(|(ip, _)| t.value.prefix_tags_for(ip)));
    let dst_tags = trie_snap.and_then(|t| dst_ip.and_then(|(ip, _)| t.value.prefix_tags_for(ip)));

    let chosen_ns = [
        flow.time_flow_end_ns,
        flow.time_received_ns,
        flow.time_flow_start_ns,
    ]
    .into_iter()
    .find(|&ns| ns > 0);
    let from_ns = |ns: u64| ExDateTime::new((ns / 1_000) as i64, 6);
    let time = chosen_ns
        .map(from_ns)
        .unwrap_or(ExDateTime::new(msg.received_at_us, 6));
    let time_us = time.unix_us;
    let endpoint_time = |ns: u64| (ns != 0).then(|| from_ns(ns));
    let start = endpoint_time(flow.time_flow_start_ns);
    let end = endpoint_time(flow.time_flow_end_ns);
    let start_us = start.map(|t| t.unix_us);
    let end_us = end.map(|t| t.unix_us);

    // RFC 3176 sFlow v5 encodes special interface values (multiple destinations,
    // discard reason, etc.) with format bits in 31..30; values with bit 31 set
    // exceed signed INT(11) and carry no SNMP ifIndex, so normalize them to 0 (NULL).
    let is_sflow = flow.flow_type == 1 || msg.subject.contains("sflow");
    let normalize_if = |v: u32| {
        if is_sflow && (v & 0x8000_0000 != 0) {
            0
        } else {
            v
        }
    };
    let in_if = normalize_if(flow.in_if);
    let out_if = normalize_if(flow.out_if);

    if flow.src_port | flow.dst_port | flow.proto | flow.tcp_flags | in_if | out_if
        > i32::MAX as u32
    {
        for (name, v) in [
            ("src_port", flow.src_port),
            ("dst_port", flow.dst_port),
            ("proto", flow.proto),
            ("tcp_flags", flow.tcp_flags),
            ("in_if", in_if),
            ("out_if", out_if),
        ] {
            if i32::try_from(v).is_err() {
                return Ok(out_of_range(name, v));
            }
        }
    }
    if flow.bytes
        | flow.packets
        | flow.bytes_in
        | flow.bytes_out
        | flow.packets_in
        | flow.packets_out
        > i64::MAX as u64
    {
        for (name, v) in [
            ("bytes", flow.bytes),
            ("packets", flow.packets),
            ("bytes_in", flow.bytes_in),
            ("bytes_out", flow.bytes_out),
            ("packets_in", flow.packets_in),
            ("packets_out", flow.packets_out),
        ] {
            if counter_i64(v).is_none() {
                return Ok(out_of_range(name, v));
            }
        }
    }
    let Ok(sampling_rate) = i32::try_from(flow.sampling_rate.max(1)) else {
        return Ok(out_of_range("sampling_rate", flow.sampling_rate));
    };

    let flow_source = flow_source_label(flow.flow_type, msg.subject);
    let proto_name = if !flow.protocol_name.is_empty() {
        flow.protocol_name
    } else {
        ocsf_protocol_name(flow.proto)
    };
    let direction_label = infer_direction_label(flow.bytes_in, flow.bytes_out);
    let dst_service_label = well_known_service(flow.proto, flow.dst_port);

    let bytes_total = super::counter_total(flow.bytes, flow.bytes_in, flow.bytes_out);
    let packets_total = super::counter_total(flow.packets, flow.packets_in, flow.packets_out);
    let (Some(bytes_i64), Some(packets_i64)) =
        (counter_i64(bytes_total), counter_i64(packets_total))
    else {
        return Ok(out_of_range(
            "bytes_total/packets_total",
            bytes_total.max(packets_total),
        ));
    };

    let src_ip_str = src_ip.map(|(_, s)| s);
    let dst_ip_str = dst_ip.map(|(_, s)| s);
    let sampler_str = sampler_ip.map(|(_, s)| s);
    let in_dt_range = |us: i64| (-62_167_219_200_000_000..253_402_300_800_000_000).contains(&us);
    let time_dt = in_dt_range(time_us).then(|| crate::arena::datetime_bytes(time_us));
    let start_dt = start_us
        .filter(|&us| in_dt_range(us))
        .map(crate::arena::datetime_bytes);
    let end_dt = end_us
        .filter(|&us| in_dt_range(us))
        .map(crate::arena::datetime_bytes);
    let mut obs_id_buf = [0u8; 36];
    hash_proto_observation(
        time,
        time_dt.as_ref(),
        chosen_ns,
        src_ip_str,
        flow.src_port,
        dst_ip_str,
        flow.dst_port,
        flow.proto,
        sampler_str,
        bytes_total,
        packets_total,
        flow.bytes_out,
        flow.packets_out,
        start,
        end,
        partition,
        flow.tcp_flags,
        in_if,
        out_if,
        flow.src_as,
        flow.dst_as,
        &mut arena.scratch_bytes,
        &mut obs_id_buf,
    );
    let id = unsafe { std::str::from_utf8_unchecked(&obs_id_buf) };

    let row = FlowRowView {
        id,
        time_us,
        time_dt: time_dt.as_ref(),
        start_us,
        start_dt: start_dt.as_ref(),
        end_us,
        end_dt: end_dt.as_ref(),
        flow_source,
        src_ip_str,
        dst_ip_str,
        sampler_str,
        proto_name,
        direction_label,
        dst_service_label,
        app,
        bytes_i64,
        packets_i64,
        partition,
        in_if,
        out_if,
        src_mac,
        dst_mac,
        src_mac_vendor,
        dst_mac_vendor,
        src_provider,
        dst_provider,
        src_tags,
        dst_tags,
        sampling_rate,
    };
    if let Some(rejected) = emit_flow_row(
        &flow,
        attr.as_ref(),
        &row,
        ctx,
        &mut arena.scratch_str,
        sinks,
    ) {
        return Ok(rejected);
    }

    if let Some((_, exporter)) = sampler_ip {
        super::emit_interfaces(
            msg,
            partition,
            exporter,
            [in_if as i32, out_if as i32],
            time_us,
            outputs,
        );
    }

    if flow.has_as_path {
        emit_bgp_observation(
            &flow,
            msg,
            batch_idx,
            flow_source,
            sampler_str,
            src_ip_str,
            dst_ip_str,
            time_us,
            outputs,
        );
    }

    Ok(TransformOutcome::Stored)
}
