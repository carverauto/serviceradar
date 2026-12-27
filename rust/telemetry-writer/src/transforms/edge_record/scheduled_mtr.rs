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

//! Contract `serviceradar.mtr.scheduled_trace` (`AgentScheduledMtrTraceBatchV1`).
//!
//! Each entry is validated and converted to the same result document the
//! `mtr.results.>` path stores, so both paths write identical trace, hop and
//! graph-observation rows.

use std::collections::HashMap;
use std::net::{Ipv4Addr, Ipv6Addr};

use serde_json::{Map, Value, json};

use crate::arena::{RowError, TableRowSink};
use crate::transforms::ids::format_uuid_bytes_lower;
use crate::transforms::logs::wire::{WIRE_FIXED64, WIRE_LEN_DELIM, WIRE_VARINT, WireReader};
use crate::transforms::misc::{MtrResultContext, write_mtr_result_json};
use crate::transforms::{MessageView, TransformContext, TransformError, TransformOutputs};

use super::envelope::{DecodeResult, read_i64, read_u32, wire_err};

fn ip_string(bytes: &[u8]) -> DecodeResult<Option<String>> {
    match bytes.len() {
        0 => Ok(None),
        4 => Ok(Some(
            Ipv4Addr::new(bytes[0], bytes[1], bytes[2], bytes[3]).to_string(),
        )),
        16 => {
            let mut arr = [0u8; 16];
            arr.copy_from_slice(bytes);
            Ok(Some(Ipv6Addr::from(arr).to_string()))
        }
        _ => Err("address must be 4 or 16 bytes"),
    }
}

fn non_empty(s: &str) -> Value {
    if s.is_empty() {
        Value::Null
    } else {
        Value::String(s.to_owned())
    }
}

fn put_positive(map: &mut Map<String, Value>, key: &str, v: u64) {
    if v > 0 {
        map.insert(key.to_owned(), json!(v));
    }
}

fn decode_mpls(bytes: &[u8]) -> DecodeResult<Value> {
    let (mut label, mut exp, mut s, mut ttl) = (0u32, 0u32, false, 0u32);
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f, wt) {
            (1, WIRE_VARINT) => label = read_u32(&mut r)?,
            (2, WIRE_VARINT) => exp = read_u32(&mut r)?,
            (3, WIRE_VARINT) => s = r.read_varint().map_err(wire_err)? != 0,
            (4, WIRE_VARINT) => ttl = read_u32(&mut r)?,
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    Ok(json!({ "label": label, "exp": exp, "s": s, "ttl": ttl }))
}

fn decode_hop(bytes: &[u8]) -> DecodeResult<(u32, u32, u32, Map<String, Value>)> {
    let mut m = Map::new();
    let (mut hop_number, mut sent, mut received) = (0u32, 0u32, 0u32);
    let (mut asn, mut asn_org, mut loss) = (0u32, "", 0.0f64);
    let mut addr = None;
    let mut ecmp = Vec::new();
    let mut mpls = Vec::new();
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f, wt) {
            (1, WIRE_VARINT) => hop_number = read_u32(&mut r)?,
            (2, WIRE_LEN_DELIM) => addr = ip_string(r.read_len_delimited().map_err(wire_err)?)?,
            (3, WIRE_LEN_DELIM) => {
                m.insert(
                    "hostname".into(),
                    non_empty(r.read_str().map_err(wire_err)?),
                );
            }
            (4, WIRE_LEN_DELIM) => {
                let b = r.read_len_delimited().map_err(wire_err)?;
                ecmp.push(ip_string(b)?.ok_or("ecmp address must be 4 or 16 bytes")?);
            }
            (5, WIRE_LEN_DELIM) => {
                mpls.push(decode_mpls(r.read_len_delimited().map_err(wire_err)?)?)
            }
            (6, WIRE_VARINT) => asn = read_u32(&mut r)?,
            (7, WIRE_LEN_DELIM) => asn_org = r.read_str().map_err(wire_err)?,
            (8, WIRE_VARINT) => sent = read_u32(&mut r)?,
            (9, WIRE_VARINT) => received = read_u32(&mut r)?,
            (10, WIRE_FIXED64) => loss = r.read_f64().map_err(wire_err)?,
            (11..=18, WIRE_VARINT) => {
                let v = r.read_varint().map_err(wire_err)?;
                let v = i64::try_from(v).map_err(|_| "hop timing out of range")?;
                let key = match f {
                    11 => "last_us",
                    12 => "avg_us",
                    13 => "min_us",
                    14 => "max_us",
                    15 => "stddev_us",
                    16 => "jitter_us",
                    17 => "jitter_worst_us",
                    _ => "jitter_interarrival_us",
                };
                m.insert(key.into(), json!(v));
            }
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    if received > sent {
        return Err("hop received exceeds sent");
    }
    if !(0.0..=100.0).contains(&loss) {
        return Err("hop loss_pct outside [0, 100]");
    }
    m.insert("hop_number".into(), json!(hop_number));
    m.insert("addr".into(), addr.map_or(Value::Null, Value::String));
    m.insert("ecmp_addrs".into(), json!(ecmp));
    if asn > 0 || !asn_org.is_empty() {
        let mut info = Map::new();
        if asn > 0 {
            info.insert("asn".into(), json!(asn));
        }
        if !asn_org.is_empty() {
            info.insert("org".into(), json!(asn_org));
        }
        m.insert("asn".into(), Value::Object(info));
    }
    if !mpls.is_empty() {
        m.insert("mpls_labels".into(), Value::Array(mpls));
    }
    m.insert("sent".into(), json!(sent));
    m.insert("received".into(), json!(received));
    m.insert("loss_pct".into(), json!(loss));
    Ok((hop_number, sent, received, m))
}

fn decode_handshake(bytes: &[u8]) -> DecodeResult<Value> {
    let mut m = Map::new();
    let mut server_response = None;
    let mut has_server_response = false;
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f, wt) {
            (1..=6 | 8..=11, WIRE_VARINT) => {
                let key = match f {
                    1 => "ttl",
                    2 => "attempts",
                    3 => "syn_sent",
                    4 => "synack_received",
                    5 => "rst_received",
                    6 => "unanswered",
                    8 => "syn_retransmits",
                    9 => "answered_after_retx",
                    10 => "ack_mismatch",
                    _ => "synack_duplicates",
                };
                m.insert(key.into(), json!(read_u32(&mut r)?));
            }
            (7, WIRE_FIXED64) => {
                m.insert(
                    "syn_drop_pct".into(),
                    json!(r.read_f64().map_err(wire_err)?),
                );
            }
            (12..=14, WIRE_VARINT) => {
                let v = read_i64(&mut r)?;
                if v > 0 {
                    let key = ["rtt_min_us", "rtt_avg_us", "rtt_max_us"][(f - 12) as usize];
                    m.insert(key.into(), json!(v));
                }
            }
            (15, WIRE_VARINT) => server_response = Some(read_i64(&mut r)?),
            (16, WIRE_VARINT) => has_server_response = r.read_varint().map_err(wire_err)? != 0,
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    for key in [
        "ttl",
        "attempts",
        "syn_sent",
        "synack_received",
        "rst_received",
        "unanswered",
        "syn_retransmits",
        "answered_after_retx",
        "ack_mismatch",
        "synack_duplicates",
    ] {
        m.entry(key).or_insert(json!(0));
    }
    m.entry("syn_drop_pct").or_insert(json!(0.0));
    if has_server_response {
        m.insert(
            "server_response_us".into(),
            json!(server_response.unwrap_or(0)),
        );
    }
    Ok(Value::Object(m))
}

fn decode_hop_diagnostics(bytes: &[u8]) -> DecodeResult<(u32, Map<String, Value>)> {
    let mut m = Map::new();
    let (mut hop, mut has_code, mut code) = (0u32, false, 0u32);
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f, wt) {
            (1, WIRE_VARINT) => hop = read_u32(&mut r)?,
            (2, WIRE_VARINT) => has_code = r.read_varint().map_err(wire_err)? != 0,
            (3, WIRE_VARINT) => code = read_u32(&mut r)?,
            (4..=7, WIRE_VARINT) => {
                let key = [
                    "reply_time_exceeded",
                    "reply_unreachable",
                    "reply_synack",
                    "reply_rst",
                ][(f - 4) as usize];
                put_positive(&mut m, key, u64::from(read_u32(&mut r)?));
            }
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    if has_code {
        m.insert("unreachable_code".into(), json!(code));
    }
    Ok((hop, m))
}

fn check(cond: bool, reason: &'static str) -> DecodeResult<()> {
    if cond { Ok(()) } else { Err(reason) }
}

fn decode_trace(bytes: &[u8], diag: &HashMap<u32, Map<String, Value>>) -> DecodeResult<Value> {
    let (mut trace_id, mut event_id): (&[u8], &[u8]) = (&[], &[]);
    let (mut sweep_host, mut resolved): (&[u8], &[u8]) = (&[], &[]);
    let (mut observed_ns, mut attempted, mut error_code, mut target) = (0i64, false, "", "");
    let (mut protocol, mut ip_version, mut packet_size) = (0u64, 0u32, 0u32);
    let (mut target_reached, mut total_hops) = (false, 0u32);
    let mut hops = Vec::new();
    let mut prev_hop = 0u32;
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f, wt) {
            (1, WIRE_LEN_DELIM) => trace_id = r.read_len_delimited().map_err(wire_err)?,
            (2, WIRE_LEN_DELIM) => event_id = r.read_len_delimited().map_err(wire_err)?,
            (3, WIRE_LEN_DELIM) => sweep_host = r.read_len_delimited().map_err(wire_err)?,
            (5, WIRE_VARINT) => observed_ns = read_i64(&mut r)?,
            (6, WIRE_VARINT) => attempted = r.read_varint().map_err(wire_err)? != 0,
            (8, WIRE_LEN_DELIM) => error_code = r.read_str().map_err(wire_err)?,
            (9, WIRE_LEN_DELIM) => target = r.read_str().map_err(wire_err)?,
            (10, WIRE_LEN_DELIM) => resolved = r.read_len_delimited().map_err(wire_err)?,
            (11, WIRE_VARINT) => protocol = r.read_varint().map_err(wire_err)?,
            (12, WIRE_VARINT) => ip_version = read_u32(&mut r)?,
            (13, WIRE_VARINT) => packet_size = read_u32(&mut r)?,
            (14, WIRE_VARINT) => target_reached = r.read_varint().map_err(wire_err)? != 0,
            (15, WIRE_VARINT) => total_hops = read_u32(&mut r)?,
            (16, WIRE_LEN_DELIM) => {
                let (hop_number, _, _, mut hop) =
                    decode_hop(r.read_len_delimited().map_err(wire_err)?)?;
                check(hop_number > prev_hop, "scheduled_mtr_hop_order")?;
                prev_hop = hop_number;
                if let Some(d) = diag.get(&hop_number) {
                    hop.extend(d.iter().map(|(k, v)| (k.clone(), v.clone())));
                }
                hops.push(Value::Object(hop));
            }
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    let trace_id = <[u8; 16]>::try_from(trace_id).map_err(|_| "scheduled_mtr_trace_identity")?;
    check(event_id.len() == 16, "scheduled_mtr_trace_identity")?;
    check(!target.trim().is_empty(), "scheduled_mtr_target")?;
    check(observed_ns > 0, "scheduled_mtr_timestamp")?;
    check(matches!(ip_version, 4 | 6), "scheduled_mtr_ip_version")?;
    check(
        matches!(sweep_host.len(), 0 | 4 | 16),
        "scheduled_mtr_sweep_host_address",
    )?;
    check(
        !target_reached || (attempted && total_hops > 0),
        "scheduled_mtr_target_reached",
    )?;
    check(prev_hop <= total_hops, "scheduled_mtr_total_hops")?;
    let resolved = ip_string(resolved).map_err(|_| "scheduled_mtr_resolved_address")?;
    let protocol = match protocol {
        2 => "tcp",
        3 => "udp",
        _ => "icmp",
    };
    let mut uuid = [0u8; 36];
    format_uuid_bytes_lower(&trace_id, &mut uuid);
    let mut trace = Map::new();
    trace.insert("target".into(), json!(target));
    trace.insert(
        "target_ip".into(),
        json!(resolved.as_deref().unwrap_or(target)),
    );
    trace.insert("target_reached".into(), json!(target_reached));
    trace.insert("total_hops".into(), json!(total_hops));
    trace.insert("protocol".into(), json!(protocol));
    trace.insert("ip_version".into(), json!(ip_version));
    trace.insert("timestamp".into(), json!(observed_ns));
    trace.insert("hops".into(), Value::Array(hops));
    if packet_size > 0 {
        trace.insert("packet_size".into(), json!(packet_size));
    }
    Ok(json!({
        "trace_uuid": std::str::from_utf8(&uuid).unwrap_or(""),
        "target": target,
        "available": target_reached,
        "timestamp": observed_ns,
        "error": non_empty(error_code),
        "trace": trace,
    }))
}

fn decode_entry(bytes: &[u8]) -> DecodeResult<Value> {
    let mut trace_bytes = None;
    let (mut check_id, mut check_name, mut device_id, mut err_msg) = ("", "", "", "");
    let (mut sweep_group, mut execution): (&[u8], &[u8]) = (&[], &[]);
    let (mut probed, mut last_resp, mut tcp_port, mut probe_mode) = (0u32, 0u32, 0u32, 0u64);
    let mut handshake = None;
    let mut diag = HashMap::new();
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        match (f, wt) {
            (1, WIRE_LEN_DELIM) => trace_bytes = Some(r.read_len_delimited().map_err(wire_err)?),
            (2, WIRE_LEN_DELIM) => check_id = r.read_str().map_err(wire_err)?,
            (3, WIRE_LEN_DELIM) => check_name = r.read_str().map_err(wire_err)?,
            (4, WIRE_LEN_DELIM) => device_id = r.read_str().map_err(wire_err)?,
            (5, WIRE_LEN_DELIM) => sweep_group = r.read_len_delimited().map_err(wire_err)?,
            (6, WIRE_LEN_DELIM) => execution = r.read_len_delimited().map_err(wire_err)?,
            (9, WIRE_VARINT) => probed = read_u32(&mut r)?,
            (10, WIRE_VARINT) => last_resp = read_u32(&mut r)?,
            (11, WIRE_VARINT) => tcp_port = read_u32(&mut r)?,
            (12, WIRE_VARINT) => probe_mode = r.read_varint().map_err(wire_err)?,
            (13, WIRE_LEN_DELIM) => err_msg = r.read_str().map_err(wire_err)?,
            (14, WIRE_LEN_DELIM) => {
                handshake = Some(decode_handshake(r.read_len_delimited().map_err(wire_err)?)?)
            }
            (15, WIRE_LEN_DELIM) => {
                let (hop, m) = decode_hop_diagnostics(r.read_len_delimited().map_err(wire_err)?)?;
                diag.insert(hop, m);
            }
            _ => r.skip(wt).map_err(wire_err)?,
        }
    }
    check(
        matches!(sweep_group.len(), 0 | 16),
        "scheduled_mtr_sweep_group_id",
    )?;
    check(
        matches!(execution.len(), 0 | 16),
        "scheduled_mtr_execution_id",
    )?;
    check(tcp_port <= 65_535, "scheduled_mtr_tcp_port")?;
    check(probe_mode <= 2, "scheduled_mtr_tcp_probe_mode")?;
    let mut result = decode_trace(trace_bytes.ok_or("scheduled_mtr_trace_missing")?, &diag)?;
    let obj = result
        .as_object_mut()
        .ok_or("scheduled_mtr_trace_missing")?;
    obj.insert("check_id".into(), json!(check_id));
    obj.insert("check_name".into(), json!(check_name));
    obj.insert("device_id".into(), non_empty(device_id));
    if !err_msg.is_empty() {
        obj.insert("error".into(), json!(err_msg));
    }
    let trace = obj
        .get_mut("trace")
        .and_then(Value::as_object_mut)
        .ok_or("scheduled_mtr_trace_missing")?;
    trace.insert("probed_hops".into(), json!(probed));
    trace.insert("last_responding_hop".into(), json!(last_resp));
    if tcp_port > 0 {
        trace.insert("tcp_port".into(), json!(tcp_port));
    }
    match probe_mode {
        1 => trace.insert("tcp_probe_mode".into(), json!("syn")),
        2 => trace.insert("tcp_probe_mode".into(), json!("connect")),
        _ => None,
    };
    if let Some(hs) = handshake {
        trace.insert("tcp_handshake".into(), hs);
    }
    Ok(result)
}

/// Decodes and validates every entry of the batch before anything is written.
pub(super) fn decode_scheduled_mtr_batch(bytes: &[u8]) -> DecodeResult<Vec<Value>> {
    let mut results = Vec::new();
    let mut r = WireReader::new(bytes);
    while let Some((f, wt)) = r.next_tag().map_err(wire_err)? {
        if (f, wt) == (1, WIRE_LEN_DELIM) {
            results.push(decode_entry(r.read_len_delimited().map_err(wire_err)?)?);
        } else {
            r.skip(wt).map_err(wire_err)?;
        }
    }
    check(!results.is_empty(), "scheduled_mtr_batch_empty")?;
    Ok(results)
}

pub(super) fn store_scheduled_mtr(
    results: &[Value],
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    agent_id: &str,
    partition: &str,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<Result<(), RowError>, TransformError> {
    for (result_index, result) in results.iter().enumerate() {
        let rc = MtrResultContext {
            agent_id,
            gateway_id: None,
            partition: Some(partition),
            override_trace_uuid: None,
            result_index,
            state_key_prefix: "edge:mtr:",
        };
        if let Err(err) = write_mtr_result_json(msg, ctx, result, &rc, sinks, outputs)? {
            return Ok(Err(err));
        }
    }
    Ok(Ok(()))
}
