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

//! MTR traces (`mtr.results.>`) and ad-hoc scans (`scans.results.>`) transforms.

use std::borrow::Cow;

use serde::Deserialize;
use serde_json::{Map, Value};
use serviceradar_telemetry_proto::partition::block_for_key;
use serviceradar_telemetry_proto::{AdhocScanResult, MtrPathObservation, StateFamily, state_input};

use crate::arena::{RowError, ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::events::{
    epoch_i64_to_micros, make_state_input, non_empty_trimmed, parse_uuid_v7_bytes,
    parse_value_timestamp_micros, sink_for,
};
use crate::transforms::ids::{
    deterministic_uuid_v7_bytes, format_uuid_bytes_lower, timestamp_ms_from_micros,
};
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::mtr_fields::{ecmp_json, hop_asn, mpls_json};

/// Identity and attribution context for one MTR result written by
/// [`write_mtr_result_json`].
pub(crate) struct MtrResultContext<'a> {
    pub(crate) agent_id: &'a str,
    pub(crate) gateway_id: Option<&'a str>,
    pub(crate) partition: Option<&'a str>,
    pub(crate) override_trace_uuid: Option<[u8; 16]>,
    pub(crate) result_index: usize,
    pub(crate) state_key_prefix: &'a str,
}

/// Derives the trace id of a result that carries no `trace_uuid`: deterministic
/// UUIDv7 from `timestamp_ms`, message bytes, `:`, and result index in the batch.
pub(crate) fn derived_trace_uuid(
    timestamp_ms: u64,
    payload: &[u8],
    result_index: usize,
) -> [u8; 16] {
    let mut seed = Vec::with_capacity(payload.len() + 21);
    seed.extend_from_slice(payload);
    seed.push(b':');
    seed.extend_from_slice(result_index.to_string().as_bytes());
    deterministic_uuid_v7_bytes(timestamp_ms, &seed)
}

/// Writes one MTR result into `TableId::MtrTraces` and `TableId::MtrHops`
/// (every hop row carries its trace's `time`) and emits an
/// `MtrPathObservation` state input. Returns `Ok(false)` when the result has
/// no target, and `Err` when a sink refused a row.
pub(crate) fn write_mtr_result_json(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    payload: &Value,
    rc: &MtrResultContext<'_>,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<Result<bool, RowError>, TransformError> {
    let Some(obj) = payload.as_object() else {
        return Ok(Ok(false));
    };
    let opt_i32 = |m: Option<&Map<String, Value>>, k: &str| {
        m.and_then(|m| m.get(k))
            .and_then(Value::as_i64)
            .and_then(|v| i32::try_from(v).ok())
    };
    let opt_i64 =
        |m: Option<&Map<String, Value>>, k: &str| m.and_then(|m| m.get(k)).and_then(Value::as_i64);
    fn opt_str<'a>(m: Option<&'a Map<String, Value>>, k: &str) -> Option<&'a str> {
        m.and_then(|m| m.get(k)).and_then(Value::as_str)
    }

    let trace_obj = obj.get("trace").and_then(Value::as_object);
    let target_ip = obj
        .get("target_ip")
        .or_else(|| trace_obj.and_then(|t| t.get("target_ip")))
        .or_else(|| obj.get("target"))
        .or_else(|| trace_obj.and_then(|t| t.get("target")))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let Some(target_ip) = target_ip else {
        return Ok(Ok(false));
    };

    let target = opt_str(Some(obj), "target")
        .or_else(|| opt_str(trace_obj, "target"))
        .unwrap_or(target_ip);

    let trace_time_us = trace_obj
        .and_then(|t| t.get("timestamp"))
        .and_then(parse_value_timestamp_micros)
        .or_else(|| obj.get("timestamp").and_then(parse_value_timestamp_micros))
        .unwrap_or(msg.received_at_us);
    let trace_ts_ms = timestamp_ms_from_micros(trace_time_us);

    let trace_id = rc
        .override_trace_uuid
        .or_else(|| opt_str(Some(obj), "trace_uuid").and_then(parse_uuid_v7_bytes))
        .unwrap_or_else(|| derived_trace_uuid(trace_ts_ms, msg.payload, rc.result_index));
    let mut trace_id_buf = [0u8; 36];
    format_uuid_bytes_lower(&trace_id, &mut trace_id_buf);
    let trace_id_str = std::str::from_utf8(&trace_id_buf).unwrap_or("");

    let handshake = trace_obj
        .and_then(|t| t.get("tcp_handshake"))
        .and_then(Value::as_object);
    let hops: Vec<&Map<String, Value>> = trace_obj
        .and_then(|t| t.get("hops"))
        .and_then(Value::as_array)
        .map(|h| h.iter().filter_map(Value::as_object).collect())
        .unwrap_or_default();
    let total_hops = opt_i32(trace_obj, "total_hops")
        .unwrap_or_else(|| hops.len().min(i32::MAX as usize) as i32);
    let device_id = opt_str(Some(obj), "device_id");
    let target_reached = obj
        .get("available")
        .filter(|v| !v.is_null())
        .or_else(|| trace_obj.and_then(|t| t.get("target_reached")))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let protocol = opt_str(trace_obj, "protocol")
        .filter(|p| !p.is_empty())
        .unwrap_or("icmp");
    let ip_version = opt_i32(trace_obj, "ip_version").unwrap_or(4);

    if let Some(sink) = sink_for(sinks, TableId::MtrTraces) {
        sink.begin_row(ctx.msg_idx);
        sink.push_uuid(&trace_id);
        sink.push_timestamp_micros(trace_time_us);
        sink.push_str(rc.agent_id);
        sink.push_opt_str(rc.gateway_id);
        sink.push_opt_str(opt_str(Some(obj), "check_id"));
        sink.push_opt_str(opt_str(Some(obj), "check_name"));
        sink.push_opt_str(device_id);
        sink.push_str(target);
        sink.push_str(target_ip);
        sink.push_bool(target_reached);
        sink.push_i32(total_hops);
        sink.push_opt_i32(opt_i32(trace_obj, "probed_hops"));
        sink.push_opt_i32(opt_i32(trace_obj, "last_responding_hop"));
        sink.push_str(protocol);
        sink.push_opt_i32(opt_i32(trace_obj, "tcp_port"));
        sink.push_i32(ip_version);
        sink.push_opt_i32(opt_i32(trace_obj, "packet_size"));
        sink.push_opt_str(rc.partition);
        sink.push_opt_str(opt_str(Some(obj), "error"));
        sink.push_opt_i32(opt_i32(handshake, "ttl"));
        sink.push_opt_i32(opt_i32(handshake, "attempts"));
        sink.push_opt_i32(opt_i32(handshake, "syn_sent"));
        sink.push_opt_i32(opt_i32(handshake, "synack_received"));
        sink.push_opt_i32(opt_i32(handshake, "rst_received"));
        sink.push_opt_i32(opt_i32(handshake, "unanswered"));
        sink.push_opt_f64(
            handshake
                .and_then(|h| h.get("syn_drop_pct"))
                .and_then(Value::as_f64),
        );
        sink.push_opt_i32(opt_i32(handshake, "syn_retransmits"));
        sink.push_opt_i32(opt_i32(handshake, "answered_after_retx"));
        sink.push_opt_i32(opt_i32(handshake, "ack_mismatch"));
        sink.push_opt_i32(opt_i32(handshake, "synack_duplicates"));
        sink.push_opt_i64(opt_i64(handshake, "rtt_min_us"));
        sink.push_opt_i64(opt_i64(handshake, "rtt_avg_us"));
        sink.push_opt_i64(opt_i64(handshake, "rtt_max_us"));
        sink.push_opt_i64(opt_i64(handshake, "server_response_us"));
        sink.push_timestamp_micros(msg.received_at_us);
        if let Err(err) = sink.end_row() {
            return Ok(Err(err));
        }
    }

    if let Some(hop_sink) = sink_for(sinks, TableId::MtrHops) {
        for (idx, &h) in hops.iter().enumerate() {
            let hop_id = deterministic_uuid_v7_bytes(
                trace_ts_ms,
                format!("{trace_id_str}:{idx}").as_bytes(),
            );
            let hop_num = h
                .get("hop_number")
                .or_else(|| h.get("hop"))
                .and_then(Value::as_i64)
                .and_then(|v| i32::try_from(v).ok())
                .unwrap_or(0);
            let (asn, asn_org) = hop_asn(h);
            let ecmp = ecmp_json(h);
            let mpls = mpls_json(h);

            hop_sink.begin_row(ctx.msg_idx);
            hop_sink.push_uuid(&hop_id);
            hop_sink.push_timestamp_micros(trace_time_us);
            hop_sink.push_uuid(&trace_id);
            hop_sink.push_str(target_ip);
            hop_sink.push_opt_str(device_id);
            hop_sink.push_i32(hop_num);
            hop_sink.push_opt_str(opt_str(Some(h), "addr"));
            hop_sink.push_opt_str(opt_str(Some(h), "hostname"));
            hop_sink.push_json_raw(&ecmp);
            hop_sink.push_opt_i32(asn);
            hop_sink.push_opt_str(asn_org);
            hop_sink.push_opt_json_raw(mpls.as_deref());
            hop_sink.push_i32(opt_i32(Some(h), "sent").unwrap_or(0));
            hop_sink.push_i32(opt_i32(Some(h), "received").unwrap_or(0));
            hop_sink.push_f64(h.get("loss_pct").and_then(Value::as_f64).unwrap_or(0.0));
            hop_sink.push_opt_i64(opt_i64(Some(h), "last_us"));
            hop_sink.push_opt_i64(opt_i64(Some(h), "avg_us"));
            hop_sink.push_opt_i64(opt_i64(Some(h), "min_us"));
            hop_sink.push_opt_i64(opt_i64(Some(h), "max_us"));
            hop_sink.push_opt_i64(opt_i64(Some(h), "stddev_us"));
            hop_sink.push_opt_i64(opt_i64(Some(h), "jitter_us"));
            hop_sink.push_opt_i64(opt_i64(Some(h), "jitter_worst_us"));
            hop_sink.push_opt_i64(opt_i64(Some(h), "jitter_interarrival_us"));
            hop_sink.push_opt_i32(opt_i32(Some(h), "unreachable_code"));
            hop_sink.push_opt_i32(opt_i32(Some(h), "reply_time_exceeded"));
            hop_sink.push_opt_i32(opt_i32(Some(h), "reply_unreachable"));
            hop_sink.push_opt_i32(opt_i32(Some(h), "reply_synack"));
            hop_sink.push_opt_i32(opt_i32(Some(h), "reply_rst"));
            hop_sink.push_timestamp_micros(msg.received_at_us);
            if let Err(err) = hop_sink.end_row() {
                return Ok(Err(err));
            }
        }
    }

    let hops_json = serde_json::to_string(&hops).unwrap_or_else(|_| "[]".to_owned());
    let block = u32::from(block_for_key(trace_id_str));
    outputs.state_inputs.push(make_state_input(
        msg,
        StateFamily::MtrPathObservation,
        format!("{}{trace_id_str}", rc.state_key_prefix),
        block,
        state_input::Payload::MtrPathObservation(MtrPathObservation {
            trace_id: trace_id_str.to_owned(),
            agent_id: rc.agent_id.to_owned(),
            partition: rc.partition.unwrap_or("default").to_owned(),
            source_ip: String::new(),
            target_ip: target_ip.to_owned(),
            device_uid: device_id.unwrap_or("").to_owned(),
            observed_at_ns: trace_time_us.saturating_mul(1_000),
            hops_json,
        }),
    ));

    Ok(Ok(true))
}

pub(crate) fn row_rejected(err: &RowError) -> TransformOutcome {
    TransformOutcome::DeadLetter {
        reason: "row_rejected".to_owned(),
        detail: err.to_string(),
    }
}

#[derive(Deserialize)]
pub(crate) struct MtrBroadcast {
    pub command_id: Option<String>,
    pub target: Option<String>,
    pub agent_id: Option<String>,
}

#[derive(Deserialize)]
struct MtrEnvelope {
    broadcast: Option<MtrBroadcast>,
    #[serde(default)]
    payload: Option<Value>,
    #[serde(default)]
    status: Option<MtrStatus>,
}

#[derive(Deserialize, Default)]
struct MtrStatus {
    #[serde(default)]
    agent_id: Option<String>,
    #[serde(default)]
    gateway_id: Option<String>,
    #[serde(default)]
    partition: Option<String>,
}

/// Transforms `mtr.results.>` envelopes into `TableId::MtrTraces`, `TableId::MtrHops`,
/// and `MtrPathObservation` state inputs.
pub fn transform_mtr(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    _arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let env: MtrEnvelope = match serde_json::from_slice(msg.payload) {
        Ok(e) => e,
        Err(err) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: err.to_string(),
            });
        }
    };
    let Some(payload) = env.payload else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "missing_payload".to_owned(),
            detail: "MTR envelope missing payload object".to_owned(),
        });
    };
    let status = env.status.unwrap_or_default();
    let agent_id = status.agent_id.as_deref().unwrap_or("unknown");

    let single = [payload];
    let results: &[Value] = match single[0].get("results").and_then(Value::as_array) {
        Some(results) => results,
        None => &single,
    };
    let mut wrote = false;
    for (result_index, item) in results.iter().enumerate() {
        let rc = MtrResultContext {
            agent_id,
            gateway_id: status.gateway_id.as_deref(),
            partition: status.partition.as_deref(),
            override_trace_uuid: None,
            result_index,
            state_key_prefix: "mtr:",
        };
        match write_mtr_result_json(msg, ctx, item, &rc, sinks, outputs)? {
            Ok(stored) => wrote |= stored,
            Err(err) => return Ok(row_rejected(&err)),
        }
    }

    if !wrote {
        return Ok(TransformOutcome::DeadLetter {
            reason: "missing_target_ip".to_owned(),
            detail: "MTR payload had no valid target_ip".to_owned(),
        });
    }
    outputs.mtr = env.broadcast;
    Ok(TransformOutcome::Stored)
}

#[derive(Deserialize)]
struct AdhocScanJson<'a> {
    #[serde(borrow, default)]
    scan_run_id: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    agent_id: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    gateway_id: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    partition: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    target: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    target_ip: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    mode: Option<Cow<'a, str>>,
    #[serde(default)]
    port: Option<i32>,
    #[serde(default)]
    available: Option<bool>,
    #[serde(default)]
    response_ms: Option<f64>,
    #[serde(borrow, default)]
    service: Option<Cow<'a, str>>,
    #[serde(default)]
    timestamp_ms: Option<i64>,
    #[serde(default)]
    trace: Option<Value>,
}

/// Transforms `scans.results.>` JSON rows: writes `MtrTraces`/`MtrHops` when
/// `mode == "mtr"` with a `trace` object, and always emits `AdhocScanResult`
/// state input for CNPG.
pub fn transform_adhoc_scan(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    _arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let scan: AdhocScanJson<'_> = match serde_json::from_slice(msg.payload) {
        Ok(s) => s,
        Err(err) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: err.to_string(),
            });
        }
    };

    let (Some(scan_run_id), Some(agent_id), Some(target_ip), Some(mode)) = (
        non_empty_trimmed(scan.scan_run_id.as_deref()),
        non_empty_trimmed(scan.agent_id.as_deref()),
        non_empty_trimmed(scan.target_ip.as_deref())
            .or_else(|| non_empty_trimmed(scan.target.as_deref())),
        scan.mode
            .as_deref()
            .map(str::trim)
            .filter(|m| matches!(*m, "icmp" | "tcp" | "mtr")),
    ) else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_adhoc_scan".to_owned(),
            detail: "scan_run_id, agent_id, target_ip, and mode (icmp|tcp|mtr) required".to_owned(),
        });
    };

    let timestamp_us = scan
        .timestamp_ms
        .and_then(epoch_i64_to_micros)
        .unwrap_or(msg.received_at_us);
    let ts_ms = timestamp_ms_from_micros(timestamp_us);

    let msg_uuid = deterministic_uuid_v7_bytes(ts_ms, msg.payload);
    let mut msg_uuid_buf = [0u8; 36];
    format_uuid_bytes_lower(&msg_uuid, &mut msg_uuid_buf);
    let msg_uuid_str = std::str::from_utf8(&msg_uuid_buf).unwrap_or("");

    let mut trace_json = String::new();
    if mode == "mtr"
        && let Some(trace_val) = scan.trace.as_ref().filter(|v| v.is_object())
    {
        trace_json = serde_json::to_string(trace_val).unwrap_or_default();
        let mtr_seed = format!("mtr:{msg_uuid_str}");
        let mtr_trace_uuid = deterministic_uuid_v7_bytes(ts_ms, mtr_seed.as_bytes());
        let Some(timestamp_ns) = timestamp_us.checked_mul(1_000) else {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_timestamp".to_owned(),
                detail: "timestamp_ms out of range".to_owned(),
            });
        };
        let wrapped = serde_json::json!({
            "target": target_ip,
            "target_ip": target_ip,
            "timestamp": timestamp_ns,
            "trace": trace_val,
        });
        let rc = MtrResultContext {
            agent_id,
            gateway_id: non_empty_trimmed(scan.gateway_id.as_deref()),
            partition: non_empty_trimmed(scan.partition.as_deref()),
            override_trace_uuid: Some(mtr_trace_uuid),
            result_index: 0,
            state_key_prefix: "mtr:",
        };
        if let Err(err) = write_mtr_result_json(msg, ctx, &wrapped, &rc, sinks, outputs)? {
            return Ok(row_rejected(&err));
        }
    }

    let block = u32::from(block_for_key(scan_run_id));
    outputs.state_inputs.push(make_state_input(
        msg,
        StateFamily::AdhocScanResult,
        format!("adhoc:{msg_uuid_str}"),
        block,
        state_input::Payload::AdhocScanResult(AdhocScanResult {
            id: msg_uuid_str.to_owned(),
            scan_run_id: scan_run_id.to_owned(),
            agent_id: agent_id.to_owned(),
            gateway_id: non_empty_trimmed(scan.gateway_id.as_deref())
                .unwrap_or("")
                .to_owned(),
            partition: non_empty_trimmed(scan.partition.as_deref())
                .unwrap_or("")
                .to_owned(),
            target_ip: target_ip.to_owned(),
            mode: mode.to_owned(),
            port: scan.port.filter(|&p| p > 0),
            available: scan.available.unwrap_or(false),
            response_ms: scan.response_ms,
            service: non_empty_trimmed(scan.service.as_deref())
                .unwrap_or("")
                .to_owned(),
            timestamp_ns: timestamp_us.saturating_mul(1_000),
            trace_json,
        }),
    ));

    Ok(TransformOutcome::Stored)
}
