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

use std::fmt::Write as _;

use serviceradar_telemetry_proto::{BgpRoutingObservation, StateFamily, state_input};

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::logs::wire;
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::identity::{ExDateTime, hash_proto_observation};
use super::proto_scan::{scan_flow_message, try_scan_attributed, write_packed_u32_field_json};
use super::{
    bgp_origin, counter_i64, flow_source_label, infer_direction_label, non_empty,
    ocsf_protocol_name, out_of_range, well_known_service, write_str_slice_json,
};

#[inline]
fn write_json_str_array_csv(buf: &mut bytes::BytesMut, tags: &[String]) {
    use bytes::BufMut as _;
    buf.put_u8(b'[');
    for (i, tag) in tags.iter().enumerate() {
        if i > 0 {
            buf.put_u8(b',');
        }
        crate::arena::write_json_escaped_str(buf, tag);
    }
    buf.put_u8(b']');
}

/// Counts non-empty `FlowMessage` frames in a `FlowBatch` envelope without
/// decoding individual flows. Falls back to `1` for non-empty malformed payloads.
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
    let mut r = wire::WireReader::new(msg.payload);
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
        } else if let Err(e) = r.skip(wt) {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_flow_batch_protobuf".to_owned(),
                detail: e.msg().to_owned(),
            });
        }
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
    let (flow, attr) = if allow_attributed
        && payload.first() == Some(&0x0a)
        && let Ok(Some(pair)) = try_scan_attributed(payload)
    {
        (pair.0, Some(pair.1))
    } else {
        match scan_flow_message(payload) {
            Ok(f) => (f, None),
            Err(e) => {
                return Ok(TransformOutcome::DeadLetter {
                    reason: "invalid_flow_protobuf".to_owned(),
                    detail: e.msg().to_owned(),
                });
            }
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

    if let Some(sink) = wire::find_sink(sinks, TableId::OcsfNetworkActivity) {
        if let Some(dt) = &time_dt
            && attr.is_none()
            && (start_us.is_none() || start_dt.is_some())
            && (end_us.is_none() || end_dt.is_some())
            && let Some(res) = sink.try_write_csv_row(ctx.msg_idx, 512, |buf| {
                use crate::arena::{CSV_COLUMN_SEP, write_csv_field, write_i64, write_u64};
                use bytes::BufMut as _;
                macro_rules! sep {
                    () => {
                        buf.put_u8(CSV_COLUMN_SEP);
                    };
                }
                macro_rules! opt_safe {
                    ($v:expr) => {
                        sep!();
                        match $v {
                            Some(s) => buf.extend_from_slice(s.as_bytes()),
                            None => buf.extend_from_slice(b"\\N"),
                        }
                    };
                }
                macro_rules! opt_u32 {
                    ($v:expr) => {
                        sep!();
                        if $v > 0 {
                            write_u64(buf, u64::from($v));
                        } else {
                            buf.extend_from_slice(b"\\N");
                        }
                    };
                }
                macro_rules! opt_u64_nz {
                    ($v:expr) => {
                        sep!();
                        if $v > 0 {
                            write_u64(buf, $v);
                        } else {
                            buf.extend_from_slice(b"\\N");
                        }
                    };
                }
                macro_rules! opt_dt {
                    ($v:expr) => {
                        sep!();
                        match $v {
                            Some(bytes) => buf.extend_from_slice(bytes),
                            None => buf.extend_from_slice(b"\\N"),
                        }
                    };
                }
                macro_rules! opt_tags {
                    ($v:expr) => {
                        sep!();
                        if let Some(tags) = $v
                            && !tags.is_empty()
                        {
                            write_json_str_array_csv(buf, tags);
                        } else {
                            buf.extend_from_slice(b"\\N");
                        }
                    };
                }
                buf.extend_from_slice(id.as_bytes()); // 0
                sep!();
                buf.extend_from_slice(dt); // 1
                buf.extend_from_slice(b"\x1funknown\x1f\\N\x1f\\N\x1f"); // 2, 3, 4
                buf.extend_from_slice(flow_source.as_bytes()); // 5
                buf.extend_from_slice(b"\x1f\\N\x1f\\N\x1f\\N"); // 6, 7, 8
                opt_safe!(src_ip_str); // 9
                opt_safe!(dst_ip_str); // 10
                opt_u32!(flow.src_port); // 11
                opt_u32!(flow.dst_port); // 12
                opt_u32!(flow.proto); // 13
                sep!();
                if flow.protocol_name.is_empty() {
                    buf.extend_from_slice(proto_name.as_bytes());
                } else {
                    write_csv_field(buf, Some(proto_name)).map_err(|f| (14, f))?;
                } // 14
                opt_safe!(direction_label); // 15
                opt_safe!(dst_service_label); // 16
                sep!();
                write_csv_field(buf, Some(app)).map_err(|f| (17, f))?; // 17
                sep!();
                write_i64(buf, bytes_i64); // 18
                sep!();
                write_i64(buf, packets_i64); // 19
                opt_dt!(start_dt.as_ref()); // 20
                opt_dt!(end_dt.as_ref()); // 21
                opt_u32!(flow.src_as); // 22
                opt_u32!(flow.dst_as); // 23
                opt_u32!(flow.tcp_flags); // 24
                sep!();
                write_csv_field(buf, Some(partition)).map_err(|f| (25, f))?; // 25
                opt_u32!(in_if); // 26
                opt_u32!(out_if); // 27
                opt_safe!(src_mac); // 28
                opt_safe!(dst_mac); // 29
                sep!();
                write_csv_field(buf, src_mac_vendor).map_err(|f| (30, f))?; // 30
                sep!();
                write_csv_field(buf, dst_mac_vendor).map_err(|f| (31, f))?; // 31
                sep!();
                write_csv_field(buf, src_provider).map_err(|f| (32, f))?; // 32
                sep!();
                write_csv_field(buf, dst_provider).map_err(|f| (33, f))?; // 33
                opt_safe!((flow.proto > 0).then_some("iana")); // 34
                opt_safe!(direction_label.map(|_| "counters")); // 35
                opt_safe!(dst_service_label.map(|_| "well_known_port")); // 36
                opt_tags!(src_tags); // 37
                opt_tags!(dst_tags); // 38
                opt_u64_nz!(flow.bytes_in); // 39
                opt_u64_nz!(flow.bytes_out); // 40
                opt_u64_nz!(flow.packets_in); // 41
                opt_u64_nz!(flow.packets_out); // 42
                sep!();
                write_i64(buf, i64::from(sampling_rate)); // 43
                buf.extend_from_slice(b"\x1f0"); // 44
                opt_safe!(sampler_str); // 45
                buf.extend_from_slice(b"\x1f\\N\x1f\\N\x1f\\N\x1f\\N"); // 46..=49
                Ok(())
            })
        {
            if let Err(err) = res {
                return Ok(super::row_rejected(&err));
            }
        } else {
            sink.begin_row(ctx.msg_idx);
            sink.push_safe_ascii(id); // 0: id
            if let Some(dt) = &time_dt {
                sink.push_timestamp_micros_bytes(time_us, dt); // 1: time
            } else {
                sink.push_timestamp_micros(time_us); // 1: time
            }
            sink.push_safe_ascii("unknown"); // 2: device_uid
            if let Some(a) = attr.as_ref() {
                sink.push_opt_str(non_empty(a.agent_id)); // 3: agent_id
                sink.push_str(a.event_type); // 4: event_type
                sink.push_safe_ascii(flow_source); // 5: flow_source
                sink.push_opt_i64((a.uid > 0).then_some(i64::from(a.uid))); // 6: uid
                sink.push_opt_str(non_empty(a.container_id)); // 7: container_id
                sink.push_null(); // 8: public_endpoint
            } else {
                sink.push_nulls(2); // 3..=4: agent_id, event_type
                sink.push_safe_ascii(flow_source); // 5: flow_source
                sink.push_nulls(3); // 6..=8: uid, container_id, public_endpoint
            }
            sink.push_opt_safe_ascii(src_ip_str); // 9: src_endpoint_ip
            sink.push_opt_safe_ascii(dst_ip_str); // 10: dst_endpoint_ip
            sink.push_opt_i32((flow.src_port > 0).then_some(flow.src_port as i32)); // 11: src_endpoint_port
            sink.push_opt_i32((flow.dst_port > 0).then_some(flow.dst_port as i32)); // 12: dst_endpoint_port
            sink.push_opt_i32((flow.proto > 0).then_some(flow.proto as i32)); // 13: protocol_num
            if flow.protocol_name.is_empty() {
                sink.push_safe_ascii(proto_name);
            } else {
                sink.push_str(proto_name);
            } // 14: protocol_name
            sink.push_opt_safe_ascii(direction_label); // 15: direction_label
            sink.push_opt_safe_ascii(dst_service_label); // 16: dst_service_label
            sink.push_str(app); // 17: app
            sink.push_i64(bytes_i64); // 18: bytes_total
            sink.push_i64(packets_i64); // 19: packets_total
            if start_us.is_none() && end_us.is_none() {
                sink.push_nulls(2); // 20..=21: start_time, end_time
            } else {
                sink.push_opt_timestamp_micros(start_us); // 20: start_time
                sink.push_opt_timestamp_micros(end_us); // 21: end_time
            }
            sink.push_opt_i64((flow.src_as > 0).then_some(i64::from(flow.src_as))); // 22: src_as_number
            sink.push_opt_i64((flow.dst_as > 0).then_some(i64::from(flow.dst_as))); // 23: dst_as_number
            sink.push_opt_i32((flow.tcp_flags > 0).then_some(flow.tcp_flags as i32)); // 24: tcp_flags
            sink.push_str(partition); // 25: partition
            sink.push_opt_i32((in_if > 0).then_some(in_if as i32)); // 26: input_snmp
            sink.push_opt_i32((out_if > 0).then_some(out_if as i32)); // 27: output_snmp
            sink.push_opt_safe_ascii(src_mac); // 28: src_mac
            sink.push_opt_safe_ascii(dst_mac); // 29: dst_mac
            sink.push_opt_str(src_mac_vendor); // 30: src_mac_vendor
            sink.push_opt_str(dst_mac_vendor); // 31: dst_mac_vendor
            if src_provider.is_none() && dst_provider.is_none() {
                sink.push_nulls(2); // 32..=33: src_hosting_provider, dst_hosting_provider
            } else {
                sink.push_opt_str(src_provider); // 32: src_hosting_provider
                sink.push_opt_str(dst_provider); // 33: dst_hosting_provider
            }
            sink.push_opt_safe_ascii((flow.proto > 0).then_some("iana")); // 34: protocol_source
            sink.push_opt_safe_ascii(direction_label.map(|_| "counters")); // 35: direction_source
            sink.push_opt_safe_ascii(dst_service_label.map(|_| "well_known_port")); // 36: dst_service_source
            if src_tags.is_none_or(|t| t.is_empty())
                && dst_tags.is_none_or(|t| t.is_empty())
                && (flow.bytes_in | flow.bytes_out | flow.packets_in | flow.packets_out) == 0
            {
                sink.push_nulls(6); // 37..=42
            } else {
                if let Some(tags) = src_tags
                    && !tags.is_empty()
                {
                    write_str_slice_json(tags, &mut arena.scratch_str);
                    sink.push_json_raw(&arena.scratch_str);
                } else {
                    sink.push_null();
                } // 37: src_prefix_tags
                if let Some(tags) = dst_tags
                    && !tags.is_empty()
                {
                    write_str_slice_json(tags, &mut arena.scratch_str);
                    sink.push_json_raw(&arena.scratch_str);
                } else {
                    sink.push_null();
                } // 38: dst_prefix_tags
                sink.push_opt_i64((flow.bytes_in > 0).then_some(flow.bytes_in as i64)); // 39: bytes_in
                sink.push_opt_i64((flow.bytes_out > 0).then_some(flow.bytes_out as i64)); // 40: bytes_out
                sink.push_opt_i64((flow.packets_in > 0).then_some(flow.packets_in as i64)); // 41: packets_in
                sink.push_opt_i64((flow.packets_out > 0).then_some(flow.packets_out as i64)); // 42: packets_out
            }
            sink.push_i32(sampling_rate); // 43: sampling_rate
            sink.push_i32(0); // 44: attribution_version
            sink.push_opt_safe_ascii(sampler_str); // 45: sampler_address
            if let Some(a) = attr.as_ref() {
                sink.push_opt_i32((a.pid > 0).then(|| i32::try_from(a.pid).ok()).flatten()); // 46: pid
                sink.push_opt_str(non_empty(a.comm)); // 47: comm
                sink.push_opt_str(non_empty(a.cmdline)); // 48: cmdline
                sink.push_null(); // 49: workload_identity
            } else {
                sink.push_nulls(4); // 46..=49: pid, comm, cmdline, workload_identity
            }
            if let Err(err) = sink.end_row() {
                return Ok(super::row_rejected(&err));
            }
        }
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

    // Emit idempotent BGP routing observation when AS path is present.
    if flow.has_as_path {
        let mut msg_id_buf = wire::StackStr::<256>::new();
        let msg_ident = wire::format_msg_identity(msg, &mut msg_id_buf).unwrap_or("unknown");
        let mut obs_key_buf = wire::StackStr::<300>::new();
        let _ = match batch_idx {
            Some(i) => write!(&mut obs_key_buf, "bgp:{msg_ident}:{i}"),
            None => write!(&mut obs_key_buf, "bgp:{msg_ident}"),
        };
        let obs_key = obs_key_buf.as_str();
        let mut next_hop_buf = wire::StackStr::<64>::new();
        let next_hop = wire::format_ip_bytes(flow.bgp_next_hop, &mut next_hop_buf)
            .map(|(_, s)| s)
            .unwrap_or("");
        let mut input = TransformOutputs::observation(
            &mut outputs.bgp_pool,
            msg,
            obs_key,
            StateFamily::BgpRoutingObservation,
            || {
                state_input::Payload::BgpRoutingObservation(BgpRoutingObservation {
                    observation_key: String::with_capacity(300),
                    router_ip: String::with_capacity(45),
                    peer_ip: String::with_capacity(45),
                    prefix: String::with_capacity(45),
                    next_hop: String::with_capacity(45),
                    metadata_json: String::with_capacity(192),
                    ..Default::default()
                })
            },
        );
        let Some(state_input::Payload::BgpRoutingObservation(row)) = input.payload.as_mut() else {
            unreachable!()
        };
        obs_key.clone_into(&mut row.observation_key);
        sampler_ip
            .map(|(_, s)| s)
            .unwrap_or("")
            .clone_into(&mut row.router_ip);
        src_ip
            .map(|(_, s)| s)
            .unwrap_or("")
            .clone_into(&mut row.peer_ip);
        dst_ip
            .map(|(_, s)| s)
            .unwrap_or("")
            .clone_into(&mut row.prefix);
        next_hop.clone_into(&mut row.next_hop);
        bgp_origin(flow.flow_type, msg.subject).clone_into(&mut row.origin);
        row.peer_as = flow.src_as;
        row.local_as = flow.dst_as;
        row.observed_at_ns = time_us.saturating_mul(1_000);
        row.event_count = flow.packets;
        let meta = &mut row.metadata_json;
        meta.clear();
        meta.push_str("{\"as_path\":");
        write_packed_u32_field_json(flow.as_path_bytes, 102, meta);
        meta.push_str(",\"flow_source\":");
        wire::push_json_str(meta, flow_source);
        meta.push_str(",\"bytes\":");
        let _ = write!(meta, "{}", flow.bytes);
        meta.push_str(",\"packets\":");
        let _ = write!(meta, "{}", flow.packets);
        meta.push_str(",\"bgp_communities\":");
        write_packed_u32_field_json(flow.as_path_bytes, 101, meta);
        meta.push('}');
        outputs.state_inputs.push(input);
    }

    Ok(TransformOutcome::Stored)
}
