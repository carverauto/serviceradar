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

//! Protobuf flow transform (`flows.raw.*` and `flow.attributed.*`).

use std::fmt::Write as _;

use serviceradar_telemetry_proto::{
    BgpRoutingObservation, NetflowInterfaceCacheEntry, StateFamily,
    state_input,
};

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::logs::wire;
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::identity::{ExDateTime, Part, hash_observation, parse_epoch};
use super::proto_scan::{scan_flow_message, try_scan_attributed, write_packed_u32_field_json};
use super::{
    ATTRIBUTED_SUBJECT_PREFIX, bgp_origin, counter_i64, flow_source_label, infer_direction_label,
    non_empty, ocsf_protocol_name, out_of_range, well_known_service, write_str_slice_json,
};

pub(super) fn transform_flow_protobuf(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let is_attr_subject = msg.subject.starts_with(ATTRIBUTED_SUBJECT_PREFIX);
    let (flow, attr) = if is_attr_subject {
        match try_scan_attributed(msg.payload) {
            Ok(Some(pair)) => (pair.0, Some(pair.1)),
            Ok(None) => {
                return Ok(TransformOutcome::DeadLetter {
                    reason: "attributed_flow_event_type_mismatch".to_owned(),
                    detail: format!("subject {} expected attributed_flow", msg.subject),
                });
            }
            Err(e) => {
                return Ok(TransformOutcome::DeadLetter {
                    reason: "invalid_attributed_flow_protobuf".to_owned(),
                    detail: e.msg().to_owned(),
                });
            }
        }
    } else if msg.payload.first() == Some(&0x0a)
        && let Ok(Some(pair)) = try_scan_attributed(msg.payload)
    {
        (pair.0, Some(pair.1))
    } else {
        match scan_flow_message(msg.payload) {
            Ok(f) => (f, None),
            Err(e) => {
                return Ok(TransformOutcome::DeadLetter {
                    reason: "invalid_flow_protobuf".to_owned(),
                    detail: e.msg().to_owned(),
                });
            }
        }
    };

    let subject_partition = msg
        .subject
        .strip_prefix(ATTRIBUTED_SUBJECT_PREFIX)
        .and_then(|rest| rest.split('.').next())
        .filter(|s| !s.is_empty());
    let partition = subject_partition
        .or_else(|| attr.as_ref().map(|a| a.partition).filter(|s| !s.is_empty()))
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
        ctx.snapshots.oui_table.load()
    };
    let vendor = |mac: u64| {
        if mac == 0 {
            return None;
        }
        oui_snap.as_deref()?.value.vendor_for_oui(((mac >> 24) & 0x00ff_ffff) as u32)
    };
    let src_mac_vendor = vendor(flow.src_mac);
    let dst_mac_vendor = if flow.src_mac != 0 && flow.dst_mac != 0
        && flow.src_mac >> 24 == flow.dst_mac >> 24
    {
        src_mac_vendor
    } else {
        vendor(flow.dst_mac)
    };

    let app_snap = ctx.snapshots.flow_app_rules.load();
    let fallback = snapshot_client::FlowAppRulesSnapshot::default();
    let rules = app_snap.as_deref().map_or(&fallback, |r| &r.value);
    let app = rules.classify(partition, flow.proto.try_into().ok().filter(|p| *p != 0),
        src_ip.map(|v| v.0), dst_ip.map(|v| v.0), flow.src_port.try_into().ok().filter(|p| *p != 0),
        flow.dst_port.try_into().ok().filter(|p| *p != 0));
    let trie_snap = if src_ip.is_some() || dst_ip.is_some() {
        ctx.snapshots.network_tries.load()
    } else {
        None
    };
    let src_provider = trie_snap
        .as_deref()
        .and_then(|t| src_ip.and_then(|(ip, _)| t.value.provider_for(ip)));
    let dst_provider = trie_snap
        .as_deref()
        .and_then(|t| dst_ip.and_then(|(ip, _)| t.value.provider_for(ip)));
    let src_tags = trie_snap
        .as_deref()
        .and_then(|t| src_ip.and_then(|(ip, _)| t.value.prefix_tags_for(ip)));
    let dst_tags = trie_snap
        .as_deref()
        .and_then(|t| dst_ip.and_then(|(ip, _)| t.value.prefix_tags_for(ip)));

    let chosen_ns = [
        flow.time_flow_end_ns,
        flow.time_received_ns,
        flow.time_flow_start_ns,
    ]
    .into_iter()
    .find(|&ns| ns > 0);
    let chosen_time = chosen_ns.and_then(|ns| parse_epoch(i128::from(ns)));
    let time = chosen_time.unwrap_or(ExDateTime::new(msg.received_at_us, 6));
    let time_us = time.unix_us;
    let endpoint_time = |ns: u64| {
        if ns == 0 {
            None
        } else if Some(ns) == chosen_ns {
            chosen_time
        } else {
            parse_epoch(i128::from(ns))
        }
    };
    let start = endpoint_time(flow.time_flow_start_ns);
    let end = endpoint_time(flow.time_flow_end_ns);
    let start_us = start.map(|t| t.unix_us);
    let end_us = end.map(|t| t.unix_us);

    if flow.src_port | flow.dst_port | flow.proto | flow.tcp_flags | flow.in_if | flow.out_if > i32::MAX as u32 {
        for (name, v) in [
            ("src_port", flow.src_port),
            ("dst_port", flow.dst_port),
            ("proto", flow.proto),
            ("tcp_flags", flow.tcp_flags),
            ("in_if", flow.in_if),
            ("out_if", flow.out_if),
        ] {
            if i32::try_from(v).is_err() {
                return Ok(out_of_range(name, v));
            }
        }
    }
    if flow.bytes | flow.packets | flow.bytes_in | flow.bytes_out | flow.packets_in | flow.packets_out > i64::MAX as u64 {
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

    let bytes_total = if flow.bytes > 0 {
        flow.bytes
    } else {
        flow.bytes_in.saturating_add(flow.bytes_out)
    };
    let packets_total = if flow.packets > 0 {
        flow.packets
    } else {
        flow.packets_in.saturating_add(flow.packets_out)
    };
    let (Some(bytes_total), Some(packets_total)) =
        (counter_i64(bytes_total), counter_i64(packets_total))
    else {
        return Ok(out_of_range("bytes_total/packets_total", bytes_total));
    };

    let src_ip_str = src_ip.map(|(_, s)| s);
    let dst_ip_str = dst_ip.map(|(_, s)| s);
    let sampler_str = sampler_ip.map(|(_, s)| s);
    let parts = [
        Part::Time(time),
        chosen_ns.map_or(Part::Nil, Part::Unsigned),
        Part::opt_str(src_ip_str),
        Part::nonzero(u64::from(flow.src_port)),
        Part::opt_str(dst_ip_str),
        Part::nonzero(u64::from(flow.dst_port)),
        Part::nonzero(u64::from(flow.proto)),
        Part::opt_str(sampler_str),
        Part::Unsigned(flow.bytes),
        Part::Unsigned(flow.packets),
        Part::nonzero(flow.bytes_out),
        Part::nonzero(flow.packets_out),
        Part::opt_time(start),
        Part::opt_time(end),
        Part::Nil,
        Part::Str(partition),
        Part::nonzero(u64::from(flow.tcp_flags)),
        Part::nonzero(u64::from(flow.in_if)),
        Part::nonzero(u64::from(flow.out_if)),
        Part::nonzero(u64::from(flow.src_as)),
        Part::nonzero(u64::from(flow.dst_as)),
        Part::Nil,
        Part::Nil,
        Part::Nil,
    ];
    let mut obs_id_buf = [0u8; 36];
    hash_observation(&parts, &mut arena.scratch_bytes, &mut obs_id_buf);
    let id = std::str::from_utf8(&obs_id_buf).unwrap_or("");

    if let Some(sink) = wire::find_sink(sinks, TableId::OcsfNetworkActivity) {
        sink.begin_row(ctx.msg_idx);
        sink.push_str(id); // 0: id
        sink.push_timestamp_micros(time_us); // 1: time
        sink.push_str("unknown"); // 2: device_uid
        sink.push_opt_str(attr.as_ref().and_then(|a| non_empty(a.agent_id))); // 3: agent_id
        sink.push_opt_str(attr.as_ref().map(|a| a.event_type)); // 4: event_type
        sink.push_str(flow_source); // 5: flow_source
        sink.push_opt_i64(
            attr.as_ref()
                .and_then(|a| (a.uid > 0).then_some(i64::from(a.uid))),
        ); // 6: uid
        sink.push_opt_str(attr.as_ref().and_then(|a| non_empty(a.container_id))); // 7: container_id
        sink.push_null(); // 8: public_endpoint
        sink.push_opt_str(src_ip.map(|(_, s)| s)); // 9: src_endpoint_ip
        sink.push_opt_str(dst_ip.map(|(_, s)| s)); // 10: dst_endpoint_ip
        sink.push_opt_i32((flow.src_port > 0).then_some(flow.src_port as i32)); // 11: src_endpoint_port
        sink.push_opt_i32((flow.dst_port > 0).then_some(flow.dst_port as i32)); // 12: dst_endpoint_port
        sink.push_opt_i32((flow.proto > 0).then_some(flow.proto as i32)); // 13: protocol_num
        sink.push_str(proto_name); // 14: protocol_name
        sink.push_opt_str(direction_label); // 15: direction_label
        sink.push_opt_str(dst_service_label); // 16: dst_service_label
        sink.push_str(app); // 17: app
        sink.push_i64(bytes_total); // 18: bytes_total
        sink.push_i64(packets_total); // 19: packets_total
        sink.push_opt_timestamp_micros(start_us); // 20: start_time
        sink.push_opt_timestamp_micros(end_us); // 21: end_time
        sink.push_opt_i64((flow.src_as > 0).then_some(i64::from(flow.src_as))); // 22: src_as_number
        sink.push_opt_i64((flow.dst_as > 0).then_some(i64::from(flow.dst_as))); // 23: dst_as_number
        sink.push_opt_i32((flow.tcp_flags > 0).then_some(flow.tcp_flags as i32)); // 24: tcp_flags
        sink.push_str(partition); // 25: partition
        sink.push_opt_i32((flow.in_if > 0).then_some(flow.in_if as i32)); // 26: input_snmp
        sink.push_opt_i32((flow.out_if > 0).then_some(flow.out_if as i32)); // 27: output_snmp
        sink.push_opt_str(src_mac); // 28: src_mac
        sink.push_opt_str(dst_mac); // 29: dst_mac
        sink.push_opt_str(src_mac_vendor); // 30: src_mac_vendor
        sink.push_opt_str(dst_mac_vendor); // 31: dst_mac_vendor
        sink.push_opt_str(src_provider); // 32: src_hosting_provider
        sink.push_opt_str(dst_provider); // 33: dst_hosting_provider
        sink.push_opt_str((flow.proto > 0).then_some("iana")); // 34: protocol_source
        sink.push_opt_str(direction_label.map(|_| "counters")); // 35: direction_source
        sink.push_opt_str(dst_service_label.map(|_| "well_known_port")); // 36: dst_service_source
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
        sink.push_opt_i64(
            (flow.bytes_in > 0).then_some(flow.bytes_in as i64),
        ); // 39: bytes_in
        sink.push_opt_i64(
            (flow.bytes_out > 0).then_some(flow.bytes_out as i64),
        ); // 40: bytes_out
        sink.push_opt_i64(
            (flow.packets_in > 0).then_some(flow.packets_in as i64),
        ); // 41: packets_in
        sink.push_opt_i64(
            (flow.packets_out > 0).then_some(flow.packets_out as i64),
        ); // 42: packets_out
        sink.push_i32(sampling_rate); // 43: sampling_rate
        sink.push_i32(0); // 44: attribution_version
        sink.push_opt_str(sampler_ip.map(|(_, s)| s)); // 45: sampler_address
        sink.push_opt_i32(
            attr.as_ref()
                .and_then(|a| (a.pid > 0).then(|| i32::try_from(a.pid).ok()).flatten()),
        ); // 46: pid
        sink.push_opt_str(attr.as_ref().and_then(|a| non_empty(a.comm))); // 47: comm
        sink.push_opt_str(attr.as_ref().and_then(|a| non_empty(a.cmdline))); // 48: cmdline
        sink.push_null(); // 49: workload_identity
        if let Err(err) = sink.end_row() {
            return Ok(super::row_rejected(&err));
        }
    }

    if let Some((_, exporter)) = sampler_ip {
        emit_interfaces(msg, partition, exporter, [flow.in_if as i32, flow.out_if as i32], time_us, outputs);
    }

    // Emit idempotent BGP routing observation when AS path is present.
    if flow.has_as_path {
        let mut msg_id_buf = wire::StackStr::<256>::new();
        let msg_ident = wire::format_msg_identity(msg, &mut msg_id_buf).unwrap_or("unknown");
        let mut obs_key_buf = wire::StackStr::<300>::new();
        let _ = write!(&mut obs_key_buf, "bgp:{msg_ident}");
        let obs_key = obs_key_buf.as_str();
        let mut next_hop_buf = wire::StackStr::<64>::new();
        let next_hop = wire::format_ip_bytes(flow.bgp_next_hop, &mut next_hop_buf)
            .map(|(_, s)| s)
            .unwrap_or("");
        let mut input = TransformOutputs::observation(
            &mut outputs.bgp_pool, msg, obs_key, StateFamily::BgpRoutingObservation,
            || state_input::Payload::BgpRoutingObservation(BgpRoutingObservation {
                observation_key: String::with_capacity(300),
                router_ip: String::with_capacity(45),
                peer_ip: String::with_capacity(45),
                prefix: String::with_capacity(45),
                next_hop: String::with_capacity(45),
                metadata_json: String::with_capacity(192),
                ..Default::default()
            }),
        );
        let Some(state_input::Payload::BgpRoutingObservation(row)) = input.payload.as_mut() else {
            unreachable!()
        };
        obs_key.clone_into(&mut row.observation_key);
        sampler_ip.map(|(_, s)| s).unwrap_or("").clone_into(&mut row.router_ip);
        src_ip.map(|(_, s)| s).unwrap_or("").clone_into(&mut row.peer_ip);
        dst_ip.map(|(_, s)| s).unwrap_or("").clone_into(&mut row.prefix);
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

pub(super) fn emit_interfaces(
    msg: &MessageView<'_>, partition: &str, exporter_ip: &str,
    indexes: [i32; 2], time_us: i64, outputs: &mut TransformOutputs,
) {
    if indexes.iter().all(|&index| index <= 0) {
        return;
    }
    let epoch = time_us.div_euclid(60_000_000);
    let mut suffix = wire::StackStr::<21>::new();
    suffix.push_byte(b':');
    suffix.push_i64(epoch);
    let mut key_buf = wire::StackStr::<128>::new();
    let prefix_fits = key_buf.push_str("nfif:") && key_buf.push_str(partition)
        && key_buf.push_byte(b':') && key_buf.push_str(exporter_ip) && key_buf.push_byte(b':');
    let prefix_len = key_buf.as_bytes().len();
    for if_idx in indexes {
        if if_idx > 0 {
            key_buf.truncate(prefix_len);
            let fits = prefix_fits && key_buf.push_u64(if_idx as u64) && key_buf.push_str(suffix.as_str());
            let full;
            let key_str = if fits {
                key_buf.as_str()
            } else {
                full = format!("nfif:{partition}:{exporter_ip}:{if_idx}:{epoch}");
                &full
            };
            if !wire::mark_state_input_seen(key_str, outputs) {
                continue;
            }
            let mut input = TransformOutputs::observation(
                &mut outputs.interface_pool, msg, key_str, StateFamily::NetflowInterfaceCache,
                || state_input::Payload::NetflowInterfaceCacheEntry(NetflowInterfaceCacheEntry {
                    metadata_json: "{}".to_owned(),
                    ..Default::default()
                }),
            );
            let Some(state_input::Payload::NetflowInterfaceCacheEntry(obs)) = &mut input.payload else { unreachable!() };
            exporter_ip.clone_into(&mut obs.exporter_ip);
            partition.clone_into(&mut obs.partition);
            obs.if_index = if_idx;
            obs.observed_at_ns = time_us.saturating_mul(1_000);
            outputs.state_inputs.push(input);
        }
    }
}
