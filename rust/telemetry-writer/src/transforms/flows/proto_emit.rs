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

//! Row encoding and BGP state emission for decoded protobuf flows.

use std::fmt::Write as _;

use serviceradar_telemetry_proto::{BgpRoutingObservation, StateFamily, state_input};

use crate::arena::TableRowSink;
use crate::tables::TableId;
use crate::transforms::logs::wire;
use crate::transforms::{MessageView, TransformContext, TransformOutcome, TransformOutputs};

use super::proto_scan::{DecodedAttribution, DecodedFlow, write_packed_u32_field_json};
use super::{bgp_origin, non_empty, write_str_slice_json};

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

pub(super) struct FlowRowView<'a> {
    pub(super) id: &'a str,
    pub(super) time_us: i64,
    pub(super) time_dt: Option<&'a [u8; 26]>,
    pub(super) start_us: Option<i64>,
    pub(super) start_dt: Option<&'a [u8; 26]>,
    pub(super) end_us: Option<i64>,
    pub(super) end_dt: Option<&'a [u8; 26]>,
    pub(super) flow_source: &'a str,
    pub(super) src_ip_str: Option<&'a str>,
    pub(super) dst_ip_str: Option<&'a str>,
    pub(super) sampler_str: Option<&'a str>,
    pub(super) proto_name: &'a str,
    pub(super) direction_label: Option<&'a str>,
    pub(super) dst_service_label: Option<&'a str>,
    pub(super) app: &'a str,
    pub(super) bytes_i64: i64,
    pub(super) packets_i64: i64,
    pub(super) partition: &'a str,
    pub(super) in_if: u32,
    pub(super) out_if: u32,
    pub(super) src_mac: Option<&'a str>,
    pub(super) dst_mac: Option<&'a str>,
    pub(super) src_mac_vendor: Option<&'a str>,
    pub(super) dst_mac_vendor: Option<&'a str>,
    pub(super) src_provider: Option<&'a str>,
    pub(super) dst_provider: Option<&'a str>,
    pub(super) src_tags: Option<&'a [String]>,
    pub(super) dst_tags: Option<&'a [String]>,
    pub(super) sampling_rate: i32,
}

#[inline]
pub(super) fn emit_flow_row(
    flow: &DecodedFlow<'_>,
    attr: Option<&DecodedAttribution<'_>>,
    row: &FlowRowView<'_>,
    ctx: &TransformContext<'_>,
    scratch_str: &mut String,
    sinks: &mut [TableRowSink],
) -> Option<TransformOutcome> {
    let sink = wire::find_sink(sinks, TableId::OcsfNetworkActivity)?;
    if let Some(dt) = row.time_dt
        && attr.is_none()
        && (row.start_us.is_none() || row.start_dt.is_some())
        && (row.end_us.is_none() || row.end_dt.is_some())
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
            buf.extend_from_slice(row.id.as_bytes()); // 0
            sep!();
            buf.extend_from_slice(dt); // 1
            buf.extend_from_slice(b"\x1funknown\x1f\\N\x1f\\N\x1f"); // 2, 3, 4
            buf.extend_from_slice(row.flow_source.as_bytes()); // 5
            buf.extend_from_slice(b"\x1f\\N\x1f\\N\x1f\\N"); // 6, 7, 8
            opt_safe!(row.src_ip_str); // 9
            opt_safe!(row.dst_ip_str); // 10
            opt_u32!(flow.src_port); // 11
            opt_u32!(flow.dst_port); // 12
            opt_u32!(flow.proto); // 13
            sep!();
            if flow.protocol_name.is_empty() {
                buf.extend_from_slice(row.proto_name.as_bytes());
            } else {
                write_csv_field(buf, Some(row.proto_name)).map_err(|f| (14, f))?;
            } // 14
            opt_safe!(row.direction_label); // 15
            opt_safe!(row.dst_service_label); // 16
            sep!();
            write_csv_field(buf, Some(row.app)).map_err(|f| (17, f))?; // 17
            sep!();
            write_i64(buf, row.bytes_i64); // 18
            sep!();
            write_i64(buf, row.packets_i64); // 19
            opt_dt!(row.start_dt); // 20
            opt_dt!(row.end_dt); // 21
            opt_u32!(flow.src_as); // 22
            opt_u32!(flow.dst_as); // 23
            opt_u32!(flow.tcp_flags); // 24
            sep!();
            write_csv_field(buf, Some(row.partition)).map_err(|f| (25, f))?; // 25
            opt_u32!(row.in_if); // 26
            opt_u32!(row.out_if); // 27
            opt_safe!(row.src_mac); // 28
            opt_safe!(row.dst_mac); // 29
            sep!();
            write_csv_field(buf, row.src_mac_vendor).map_err(|f| (30, f))?; // 30
            sep!();
            write_csv_field(buf, row.dst_mac_vendor).map_err(|f| (31, f))?; // 31
            sep!();
            write_csv_field(buf, row.src_provider).map_err(|f| (32, f))?; // 32
            sep!();
            write_csv_field(buf, row.dst_provider).map_err(|f| (33, f))?; // 33
            opt_safe!((flow.proto > 0).then_some("iana")); // 34
            opt_safe!(row.direction_label.map(|_| "counters")); // 35
            opt_safe!(row.dst_service_label.map(|_| "well_known_port")); // 36
            opt_tags!(row.src_tags); // 37
            opt_tags!(row.dst_tags); // 38
            opt_u64_nz!(flow.bytes_in); // 39
            opt_u64_nz!(flow.bytes_out); // 40
            opt_u64_nz!(flow.packets_in); // 41
            opt_u64_nz!(flow.packets_out); // 42
            sep!();
            write_i64(buf, i64::from(row.sampling_rate)); // 43
            buf.extend_from_slice(b"\x1f0"); // 44
            opt_safe!(row.sampler_str); // 45
            buf.extend_from_slice(b"\x1f\\N\x1f\\N\x1f\\N\x1f\\N"); // 46..=49
            Ok(())
        })
    {
        return res.err().map(|err| super::row_rejected(&err));
    }

    sink.begin_row(ctx.msg_idx);
    sink.push_safe_ascii(row.id); // 0: id
    if let Some(dt) = row.time_dt {
        sink.push_timestamp_micros_bytes(row.time_us, dt); // 1: time
    } else {
        sink.push_timestamp_micros(row.time_us); // 1: time
    }
    sink.push_safe_ascii("unknown"); // 2: device_uid
    if let Some(a) = attr {
        sink.push_opt_str(non_empty(a.agent_id)); // 3: agent_id
        sink.push_str(a.event_type); // 4: event_type
        sink.push_safe_ascii(row.flow_source); // 5: flow_source
        sink.push_opt_i64((a.uid > 0).then_some(i64::from(a.uid))); // 6: uid
        sink.push_opt_str(non_empty(a.container_id)); // 7: container_id
        sink.push_null(); // 8: public_endpoint
    } else {
        sink.push_nulls(2); // 3..=4: agent_id, event_type
        sink.push_safe_ascii(row.flow_source); // 5: flow_source
        sink.push_nulls(3); // 6..=8: uid, container_id, public_endpoint
    }
    sink.push_opt_safe_ascii(row.src_ip_str); // 9: src_endpoint_ip
    sink.push_opt_safe_ascii(row.dst_ip_str); // 10: dst_endpoint_ip
    sink.push_opt_i32((flow.src_port > 0).then_some(flow.src_port as i32)); // 11: src_endpoint_port
    sink.push_opt_i32((flow.dst_port > 0).then_some(flow.dst_port as i32)); // 12: dst_endpoint_port
    sink.push_opt_i32((flow.proto > 0).then_some(flow.proto as i32)); // 13: protocol_num
    if flow.protocol_name.is_empty() {
        sink.push_safe_ascii(row.proto_name);
    } else {
        sink.push_str(row.proto_name);
    } // 14: protocol_name
    sink.push_opt_safe_ascii(row.direction_label); // 15: direction_label
    sink.push_opt_safe_ascii(row.dst_service_label); // 16: dst_service_label
    sink.push_str(row.app); // 17: app
    sink.push_i64(row.bytes_i64); // 18: bytes_total
    sink.push_i64(row.packets_i64); // 19: packets_total
    if row.start_us.is_none() && row.end_us.is_none() {
        sink.push_nulls(2); // 20..=21: start_time, end_time
    } else {
        sink.push_opt_timestamp_micros(row.start_us); // 20: start_time
        sink.push_opt_timestamp_micros(row.end_us); // 21: end_time
    }
    sink.push_opt_i64((flow.src_as > 0).then_some(i64::from(flow.src_as))); // 22: src_as_number
    sink.push_opt_i64((flow.dst_as > 0).then_some(i64::from(flow.dst_as))); // 23: dst_as_number
    sink.push_opt_i32((flow.tcp_flags > 0).then_some(flow.tcp_flags as i32)); // 24: tcp_flags
    sink.push_str(row.partition); // 25: partition
    sink.push_opt_i32((row.in_if > 0).then_some(row.in_if as i32)); // 26: input_snmp
    sink.push_opt_i32((row.out_if > 0).then_some(row.out_if as i32)); // 27: output_snmp
    sink.push_opt_safe_ascii(row.src_mac); // 28: src_mac
    sink.push_opt_safe_ascii(row.dst_mac); // 29: dst_mac
    sink.push_opt_str(row.src_mac_vendor); // 30: src_mac_vendor
    sink.push_opt_str(row.dst_mac_vendor); // 31: dst_mac_vendor
    if row.src_provider.is_none() && row.dst_provider.is_none() {
        sink.push_nulls(2); // 32..=33: src_hosting_provider, dst_hosting_provider
    } else {
        sink.push_opt_str(row.src_provider); // 32: src_hosting_provider
        sink.push_opt_str(row.dst_provider); // 33: dst_hosting_provider
    }
    sink.push_opt_safe_ascii((flow.proto > 0).then_some("iana")); // 34: protocol_source
    sink.push_opt_safe_ascii(row.direction_label.map(|_| "counters")); // 35: direction_source
    sink.push_opt_safe_ascii(row.dst_service_label.map(|_| "well_known_port")); // 36: dst_service_source
    if row.src_tags.is_none_or(|t| t.is_empty())
        && row.dst_tags.is_none_or(|t| t.is_empty())
        && (flow.bytes_in | flow.bytes_out | flow.packets_in | flow.packets_out) == 0
    {
        sink.push_nulls(6); // 37..=42
    } else {
        if let Some(tags) = row.src_tags
            && !tags.is_empty()
        {
            write_str_slice_json(tags, scratch_str);
            sink.push_json_raw(scratch_str);
        } else {
            sink.push_null();
        } // 37: src_prefix_tags
        if let Some(tags) = row.dst_tags
            && !tags.is_empty()
        {
            write_str_slice_json(tags, scratch_str);
            sink.push_json_raw(scratch_str);
        } else {
            sink.push_null();
        } // 38: dst_prefix_tags
        sink.push_opt_i64((flow.bytes_in > 0).then_some(flow.bytes_in as i64)); // 39: bytes_in
        sink.push_opt_i64((flow.bytes_out > 0).then_some(flow.bytes_out as i64)); // 40: bytes_out
        sink.push_opt_i64((flow.packets_in > 0).then_some(flow.packets_in as i64)); // 41: packets_in
        sink.push_opt_i64((flow.packets_out > 0).then_some(flow.packets_out as i64)); // 42: packets_out
    }
    sink.push_i32(row.sampling_rate); // 43: sampling_rate
    sink.push_i32(0); // 44: attribution_version
    sink.push_opt_safe_ascii(row.sampler_str); // 45: sampler_address
    if let Some(a) = attr {
        sink.push_opt_i32((a.pid > 0).then(|| i32::try_from(a.pid).ok()).flatten()); // 46: pid
        sink.push_opt_str(non_empty(a.comm)); // 47: comm
        sink.push_opt_str(non_empty(a.cmdline)); // 48: cmdline
        sink.push_null(); // 49: workload_identity
    } else {
        sink.push_nulls(4); // 46..=49: pid, comm, cmdline, workload_identity
    }
    sink.end_row().err().map(|err| super::row_rejected(&err))
}

#[allow(clippy::too_many_arguments)]
pub(super) fn emit_bgp_observation(
    flow: &DecodedFlow<'_>,
    msg: &MessageView<'_>,
    batch_idx: Option<usize>,
    flow_source: &str,
    sampler_str: Option<&str>,
    src_ip_str: Option<&str>,
    dst_ip_str: Option<&str>,
    time_us: i64,
    outputs: &mut TransformOutputs,
) {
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
    sampler_str.unwrap_or("").clone_into(&mut row.router_ip);
    src_ip_str.unwrap_or("").clone_into(&mut row.peer_ip);
    dst_ip_str.unwrap_or("").clone_into(&mut row.prefix);
    next_hop.clone_into(&mut row.next_hop);
    bgp_origin(flow.flow_type, msg.subject).clone_into(&mut row.origin);
    row.peer_as = flow.src_as;
    row.local_as = flow.dst_as;
    row.observed_at_ns = time_us.saturating_mul(1_000);
    row.event_count = flow.packets;
    let meta = &mut row.metadata_json;
    meta.clear();
    meta.push_str("{\"as_path\":");
    write_packed_u32_field_json(flow.as_path_source, 102, meta);
    meta.push_str(",\"flow_source\":");
    wire::push_json_str(meta, flow_source);
    meta.push_str(",\"bytes\":");
    let _ = write!(meta, "{}", flow.bytes);
    meta.push_str(",\"packets\":");
    let _ = write!(meta, "{}", flow.packets);
    meta.push_str(",\"bgp_communities\":");
    write_packed_u32_field_json(flow.as_path_source, 101, meta);
    meta.push('}');
    outputs.state_inputs.push(input);
}
