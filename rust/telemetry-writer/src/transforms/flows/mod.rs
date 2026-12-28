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

//! Pure zero-copy StarRocks-only transforms for `flows.raw.*`,
//! `flows.attribution.observations`, and
//! `events.flow.attribution`.
//!
//! When `!ctx.starrocks_enabled`, every transform returns
//! [`TransformOutcome::AckUnstored`] immediately with zero CNPG writes.

mod attribution;
mod identity;
mod json_decode;
mod proto_decode;
mod proto_scan;

pub use attribution::{transform_attribution_observations, transform_attribution_updates};

use crate::arena::{ScratchArena, TableRowSink};
use crate::transforms::logs::wire;
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

pub(super) const ATTRIBUTED_EVENT_TYPE: &str = "attributed_flow";
/// Content-Type header value for batched `FlowMessage` protobuf envelopes
/// (`message FlowBatch { repeated bytes flows = 1; }`).
pub const FLOW_BATCH_CONTENT_TYPE: &str = "application/x-serviceradar-flow-batch-v1";

// ---------------------------------------------------------------------------
// flows.raw.*
// ---------------------------------------------------------------------------

pub fn transform_flows(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let is_batch = msg
        .content_type
        .is_some_and(|v| v.eq_ignore_ascii_case(FLOW_BATCH_CONTENT_TYPE));
    if !ctx.starrocks_enabled {
        outputs.unstored_records += if is_batch {
            proto_decode::count_batch_frames(msg.payload)
        } else {
            u64::from(!msg.payload.is_empty())
        };
        return Ok(TransformOutcome::AckUnstored);
    }
    if msg.payload.is_empty() {
        return Ok(TransformOutcome::AckUnstored);
    }
    if is_batch {
        return proto_decode::transform_flow_batch_protobuf(msg, ctx, arena, sinks, outputs);
    }
    if wire::looks_like_json(msg.payload) {
        return json_decode::transform_flow_json(msg, ctx, arena, sinks, outputs);
    }
    proto_decode::transform_flow_protobuf(msg, ctx, arena, sinks, outputs)
}

pub(super) fn write_str_slice_json(items: &[String], dst: &mut String) {
    dst.clear();
    dst.push('[');
    for (i, s) in items.iter().enumerate() {
        if i > 0 {
            dst.push(',');
        }
        wire::push_json_str(dst, s);
    }
    dst.push(']');
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn counter_total(base: u64, inbound: u64, outbound: u64) -> u64 {
    match (inbound, outbound) {
        (0, 0) => base,
        _ => inbound.saturating_add(outbound),
    }
}

/// Converts an unsigned wire counter to a signed BIGINT column value.
pub(super) fn row_rejected(err: &crate::arena::RowError) -> TransformOutcome {
    TransformOutcome::DeadLetter {
        reason: "row_rejected".to_owned(),
        detail: err.to_string(),
    }
}

#[inline]
pub(super) fn counter_i64(v: u64) -> Option<i64> {
    i64::try_from(v).ok()
}

/// DeadLetter outcome for a numeric field the warehouse column cannot hold.
pub(super) fn out_of_range(field: &str, value: impl std::fmt::Display) -> TransformOutcome {
    TransformOutcome::DeadLetter {
        reason: "flow_field_out_of_range".to_owned(),
        detail: format!("{field}={value} does not fit its column"),
    }
}

#[inline]
pub(super) fn flow_source_label(flow_type: u64, subject: &str) -> &'static str {
    match flow_type {
        1 => "sFlow v5",
        2 => "NetFlow v5",
        3 => "NetFlow v9",
        4 => "IPFIX",
        _ if subject.contains("sflow") => "sFlow",
        _ if subject.contains("netflow") => "NetFlow",
        _ if subject.contains("ipfix") => "IPFIX",
        _ => "Unknown",
    }
}

#[inline]
pub(super) fn bgp_origin(flow_type: u64, subject: &str) -> &'static str {
    match flow_type {
        1 => "sflow",
        2..=4 => "netflow",
        _ if subject.contains("sflow") => "sflow",
        _ => "netflow",
    }
}

#[inline]
pub(super) fn ocsf_protocol_name(proto: u32) -> &'static str {
    match proto {
        1 => "ICMP",
        6 => "TCP",
        17 => "UDP",
        47 => "GRE",
        50 => "ESP",
        51 => "AH",
        58 => "ICMPv6",
        89 => "OSPF",
        132 => "SCTP",
        _ => "Unknown",
    }
}

#[inline]
pub(super) fn infer_direction_label(bytes_in: u64, bytes_out: u64) -> Option<&'static str> {
    if bytes_in > 0 && bytes_out == 0 {
        Some("ingress")
    } else if bytes_out > 0 && bytes_in == 0 {
        Some("egress")
    } else if bytes_in > 0 && bytes_out > 0 {
        Some("bidirectional")
    } else {
        None
    }
}

#[inline]
pub(super) fn well_known_service(proto: u32, dst_port: u32) -> Option<&'static str> {
    if proto != 6 && proto != 17 {
        return None;
    }
    match dst_port {
        22 => Some("ssh"),
        53 => Some("dns"),
        80 => Some("http"),
        123 => Some("ntp"),
        161 => Some("snmp"),
        179 => Some("bgp"),
        443 => Some("https"),
        514 => Some("syslog"),
        3306 => Some("mysql"),
        5432 => Some("postgres"),
        _ => None,
    }
}

#[inline]
pub(super) fn non_empty(s: &str) -> Option<&str> {
    if s.is_empty() { None } else { Some(s) }
}

pub(super) fn emit_interfaces(
    msg: &MessageView<'_>,
    partition: &str,
    exporter_ip: &str,
    indexes: [i32; 2],
    time_us: i64,
    outputs: &mut TransformOutputs,
) {
    use crate::transforms::logs::rules_promo::{fnv_finish, fnv_update, seen_hashes_committed};
    use serviceradar_telemetry_proto::{NetflowInterfaceCacheEntry, StateFamily, state_input};

    if indexes[0] <= 0 && indexes[1] <= 0 {
        return;
    }
    let epoch = time_us.div_euclid(60_000_000);
    let mut suffix = wire::StackStr::<21>::new();
    suffix.push_byte(b':');
    suffix.push_i64(epoch);
    let suffix_bytes = suffix.as_bytes();

    // Streaming FNV-1a over "nfif:{partition}:{exporter_ip}:{if_idx}:{epoch}"
    // matches `seen_key_for(key_str)` byte-for-byte; check both in one TLS borrow.
    let prefix_h = fnv_update(
        fnv_update(
            fnv_update(
                fnv_update(
                    fnv_update(0xcbf2_9ce4_8422_2325u64, b"nfif:"),
                    partition.as_bytes(),
                ),
                b":",
            ),
            exporter_ip.as_bytes(),
        ),
        b":",
    );
    let hash_for = |if_idx: i32| -> Option<u64> {
        if if_idx <= 0 {
            return None;
        }
        let mut tmp = [0u8; 20];
        let digits = crate::arena::decimal_bytes(if_idx as u64, &mut tmp);
        Some(fnv_finish(fnv_update(
            fnv_update(prefix_h, digits),
            suffix_bytes,
        )))
    };
    let h0 = hash_for(indexes[0]);
    let h1 = if indexes[1] == indexes[0] {
        None
    } else {
        hash_for(indexes[1])
    };
    let (seen0, seen1) = seen_hashes_committed(h0, h1);
    if (h0.is_none() || seen0) && (h1.is_none() || seen1) {
        return;
    }
    let mut key_buf = wire::StackStr::<128>::new();
    let prefix_fits = key_buf.push_str("nfif:")
        && key_buf.push_str(partition)
        && key_buf.push_byte(b':')
        && key_buf.push_str(exporter_ip)
        && key_buf.push_byte(b':');
    let prefix_len = key_buf.as_bytes().len();
    for (if_idx, hash, already) in [(indexes[0], h0, seen0), (indexes[1], h1, seen1)] {
        if let Some(h) = hash
            && !already
            && outputs.pending_seen_keys.insert(h)
        {
            key_buf.truncate(prefix_len);
            let fits =
                prefix_fits && key_buf.push_u64(if_idx as u64) && key_buf.push_str(suffix.as_str());
            let full;
            let key_str = if fits {
                key_buf.as_str()
            } else {
                full = format!("nfif:{partition}:{exporter_ip}:{if_idx}:{epoch}");
                &full
            };
            let mut input = TransformOutputs::observation(
                &mut outputs.interface_pool,
                msg,
                key_str,
                StateFamily::NetflowInterfaceCache,
                || {
                    state_input::Payload::NetflowInterfaceCacheEntry(NetflowInterfaceCacheEntry {
                        metadata_json: "{}".to_owned(),
                        ..Default::default()
                    })
                },
            );
            let Some(state_input::Payload::NetflowInterfaceCacheEntry(obs)) = &mut input.payload
            else {
                unreachable!()
            };
            exporter_ip.clone_into(&mut obs.exporter_ip);
            partition.clone_into(&mut obs.partition);
            obs.if_index = if_idx;
            obs.observed_at_ns = time_us.saturating_mul(1_000);
            outputs.state_inputs.push(input);
        }
    }
}

#[cfg(test)]
mod tests;
