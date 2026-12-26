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

//! StarRocks-only transforms for `flows.attribution.observations` and
//! `events.flow.attribution`.

use serde_json::{Map, Value};

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::{OCSF_NETWORK_ACTIVITY_COLUMNS, TableId};
use crate::transforms::events::parse_value_timestamp_micros;
use crate::transforms::logs::wire;
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::ATTRIBUTED_EVENT_TYPE;

fn dead_letter(reason: &str, detail: impl Into<String>) -> TransformOutcome {
    TransformOutcome::DeadLetter {
        reason: reason.to_owned(),
        detail: detail.into(),
    }
}

/// Validates a nested JSON document column: an object, a string holding a
/// JSON object, or null. Anything else is not a document.
fn json_object_text(v: Option<&Value>) -> Result<Option<String>, ()> {
    match v {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Object(_)) => serde_json::to_string(v.unwrap_or(&Value::Null))
            .map(Some)
            .map_err(|_| ()),
        Some(Value::String(s)) => match serde_json::from_str::<Value>(s) {
            Ok(Value::Object(_)) => Ok(Some(s.clone())),
            _ => Err(()),
        },
        Some(_) => Err(()),
    }
}

fn opt_i32(v: Option<&Value>) -> Result<Option<i32>, ()> {
    match v {
        None | Some(Value::Null) => Ok(None),
        Some(v) => v
            .as_i64()
            .and_then(|i| i32::try_from(i).ok())
            .map(Some)
            .ok_or(()),
    }
}

fn opt_i64(v: Option<&Value>) -> Result<Option<i64>, ()> {
    match v {
        None | Some(Value::Null) => Ok(None),
        Some(v) => v.as_i64().map(Some).ok_or(()),
    }
}

fn opt_str(v: Option<&Value>) -> Result<Option<&str>, ()> {
    match v {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s.as_str())),
        Some(_) => Err(()),
    }
}

struct ObservationRow<'a> {
    observed_at: i64,
    partition: &'a str,
    proto: i32,
    local_ip: &'a str,
    local_port: i32,
    remote_ip: &'a str,
    remote_port: i32,
    agent_id: Option<&'a str>,
    attribution_key: &'a str,
    pid: Option<i32>,
    comm: Option<&'a str>,
    cmdline: Option<&'a str>,
    uid: Option<i64>,
    container_id: Option<&'a str>,
    workload_identity: Option<String>,
    executable_ownership: Option<String>,
}

fn parse_observation(obj: &Map<String, Value>) -> Result<ObservationRow<'_>, &'static str> {
    let req_str = |k: &'static str| obj.get(k).and_then(Value::as_str).ok_or(k);
    let req_i32 = |k: &'static str| {
        obj.get(k)
            .and_then(Value::as_i64)
            .and_then(|v| i32::try_from(v).ok())
            .ok_or(k)
    };
    Ok(ObservationRow {
        observed_at: obj
            .get("observed_at")
            .and_then(parse_value_timestamp_micros)
            .ok_or("observed_at")?,
        partition: req_str("partition")?,
        proto: req_i32("proto")?,
        local_ip: req_str("local_ip")?,
        local_port: req_i32("local_port")?,
        remote_ip: req_str("remote_ip")?,
        remote_port: req_i32("remote_port")?,
        agent_id: opt_str(obj.get("agent_id")).map_err(|()| "agent_id")?,
        attribution_key: req_str("attribution_key")?,
        pid: opt_i32(obj.get("pid")).map_err(|()| "pid")?,
        comm: opt_str(obj.get("comm")).map_err(|()| "comm")?,
        cmdline: opt_str(obj.get("cmdline")).map_err(|()| "cmdline")?,
        uid: opt_i64(obj.get("uid")).map_err(|()| "uid")?,
        container_id: opt_str(obj.get("container_id")).map_err(|()| "container_id")?,
        workload_identity: json_object_text(obj.get("workload_identity"))
            .map_err(|()| "workload_identity")?,
        executable_ownership: json_object_text(obj.get("executable_ownership"))
            .map_err(|()| "executable_ownership")?,
    })
}

// ---------------------------------------------------------------------------
// flows.attribution.observations
// ---------------------------------------------------------------------------

pub fn transform_attribution_observations(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    _arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    _outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    if !ctx.starrocks_enabled {
        return Ok(TransformOutcome::AckUnstored);
    }
    let val: Value = match serde_json::from_slice(msg.payload) {
        Ok(v) => v,
        Err(err) => {
            return Ok(dead_letter(
                "invalid_flow_attribution_observations",
                err.to_string(),
            ));
        }
    };
    let Some(rows) = val.get("rows").and_then(Value::as_array) else {
        return Ok(dead_letter(
            "invalid_flow_attribution_observations",
            "payload must be an object with a rows array",
        ));
    };
    let mut parsed = Vec::with_capacity(rows.len());
    for (idx, row) in rows.iter().enumerate() {
        let Some(obj) = row.as_object() else {
            return Ok(dead_letter(
                "invalid_flow_attribution_observation",
                format!("rows[{idx}] is not an object"),
            ));
        };
        match parse_observation(obj) {
            Ok(r) => parsed.push(r),
            Err(field) => {
                return Ok(dead_letter(
                    "invalid_flow_attribution_observation",
                    format!("rows[{idx}].{field} missing or invalid"),
                ));
            }
        }
    }
    if parsed.is_empty() {
        return Ok(TransformOutcome::AckUnstored);
    }
    let Some(sink) = wire::find_sink(sinks, TableId::FlowProcessAttributionObservations) else {
        return Ok(TransformOutcome::AckUnstored);
    };
    for r in &parsed {
        sink.begin_row(ctx.msg_idx);
        sink.push_timestamp_micros(r.observed_at);
        sink.push_str(r.partition);
        sink.push_i32(r.proto);
        sink.push_str(r.local_ip);
        sink.push_i32(r.local_port);
        sink.push_str(r.remote_ip);
        sink.push_i32(r.remote_port);
        sink.push_opt_str(r.agent_id);
        sink.push_str(r.attribution_key);
        sink.push_opt_i32(r.pid);
        sink.push_opt_str(r.comm);
        sink.push_opt_str(r.cmdline);
        sink.push_opt_i64(r.uid);
        sink.push_opt_str(r.container_id);
        sink.push_opt_json_raw(r.workload_identity.as_deref());
        sink.push_opt_json_raw(r.executable_ownership.as_deref());
        if let Err(err) = sink.end_row() {
            return Ok(super::row_rejected(&err));
        }
    }
    Ok(TransformOutcome::Stored)
}

// ---------------------------------------------------------------------------
// events.flow.attribution
// ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
enum ColumnKind {
    Time,
    Int,
    BigInt,
    Json,
    Text,
}

fn column_kind(name: &str) -> ColumnKind {
    match name {
        "time" | "start_time" | "end_time" => ColumnKind::Time,
        "src_endpoint_port" | "dst_endpoint_port" | "protocol_num" | "tcp_flags" | "input_snmp"
        | "output_snmp" | "sampling_rate" | "pid" => ColumnKind::Int,
        "uid"
        | "bytes_total"
        | "packets_total"
        | "bytes_in"
        | "bytes_out"
        | "packets_in"
        | "packets_out"
        | "attribution_version"
        | "src_as_number"
        | "dst_as_number" => ColumnKind::BigInt,
        "public_endpoint" | "src_prefix_tags" | "dst_prefix_tags" | "workload_identity" => {
            ColumnKind::Json
        }
        _ => ColumnKind::Text,
    }
}

fn json_document_text(v: &Value) -> Option<String> {
    match v {
        Value::Object(_) | Value::Array(_) => serde_json::to_string(v).ok(),
        Value::String(s) => match serde_json::from_str::<Value>(s) {
            Ok(Value::Object(_) | Value::Array(_)) => Some(s.clone()),
            _ => None,
        },
        _ => None,
    }
}

fn push_column(sink: &mut TableRowSink, name: &str, v: Option<&Value>) -> Result<(), ()> {
    let v = match v {
        None | Some(Value::Null) if name == "event_type" => {
            sink.push_str(ATTRIBUTED_EVENT_TYPE);
            return Ok(());
        }
        None | Some(Value::Null) => {
            sink.push_null();
            return Ok(());
        }
        Some(v) => v,
    };
    match column_kind(name) {
        ColumnKind::Time => sink.push_timestamp_micros(parse_value_timestamp_micros(v).ok_or(())?),
        ColumnKind::Int => sink.push_i32(opt_i32(Some(v))?.ok_or(())?),
        ColumnKind::BigInt => sink.push_i64(v.as_i64().ok_or(())?),
        ColumnKind::Json => sink.push_json_raw(&json_document_text(v).ok_or(())?),
        ColumnKind::Text => sink.push_str(v.as_str().ok_or(())?),
    }
    Ok(())
}

pub fn transform_attribution_updates(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    _arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    _outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    if !ctx.starrocks_enabled {
        return Ok(TransformOutcome::AckUnstored);
    }
    let val: Value = match serde_json::from_slice(msg.payload) {
        Ok(v) => v,
        Err(err) => {
            return Ok(dead_letter(
                "invalid_flow_attribution_update",
                err.to_string(),
            ));
        }
    };
    let Some(obj) = val.as_object() else {
        return Ok(dead_letter(
            "invalid_flow_attribution_update",
            "payload must be a JSON object",
        ));
    };
    let id_ok = obj
        .get("id")
        .and_then(Value::as_str)
        .is_some_and(|s| !s.is_empty() && s.len() <= 64);
    let version_ok = obj
        .get("attribution_version")
        .and_then(Value::as_i64)
        .is_some_and(|v| v > 0);
    let time_ok = obj
        .get("time")
        .and_then(parse_value_timestamp_micros)
        .is_some();
    if !(id_ok && version_ok && time_ok) {
        return Ok(dead_letter(
            "invalid_flow_attribution_update",
            "id (1..=64 bytes), positive attribution_version, and time are required",
        ));
    }
    if obj
        .get("device_uid")
        .and_then(Value::as_str)
        .is_none_or(str::is_empty)
    {
        return Ok(dead_letter(
            "flow_attribution_update_requires_full_row",
            "update carries no device_uid; a whole-row write would NULL the stored traffic columns",
        ));
    }
    let Some(sink) = wire::find_sink(sinks, TableId::OcsfNetworkActivity) else {
        return Ok(TransformOutcome::AckUnstored);
    };
    sink.begin_row(ctx.msg_idx);
    for &name in OCSF_NETWORK_ACTIVITY_COLUMNS {
        if push_column(sink, name, obj.get(name)).is_err() {
            sink.push_null();
            let _ = sink.end_row();
            return Ok(dead_letter(
                "invalid_flow_attribution_update",
                format!("{name} has the wrong type for its column"),
            ));
        }
    }
    if let Err(err) = sink.end_row() {
        return Ok(super::row_rejected(&err));
    }
    Ok(TransformOutcome::Stored)
}
