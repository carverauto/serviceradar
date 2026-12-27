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

//! JSON trace transform and span events/links JSON serializers.

use std::borrow::Cow;
use std::fmt::Write as _;

use serde_json::Value;

use crate::arena::TableRowSink;
use crate::tables::TableId;
use crate::transforms::events::parse_value_timestamp_micros;
use crate::transforms::logs::wire;
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::traces::{MAX_TIMESTAMP_US, emit_trace_summary_refresh};

pub(super) fn write_span_events_json(
    span_bytes: &[u8],
    dst: &mut String,
) -> Result<(), wire::WireError> {
    dst.push('[');
    let mut r = wire::WireReader::new(span_bytes);
    let mut first = true;
    while let Some((tag, wt)) = r.next_tag()? {
        if tag != 11 || wt != wire::WIRE_LEN_DELIM {
            r.skip(wt)?;
            continue;
        }
        let eb = r.read_len_delimited()?;
        let mut er = wire::WireReader::new(eb);
        let mut time_ns = 0u64;
        let mut name = "";
        let mut dropped = 0u64;
        while let Some((etag, ewt)) = er.next_tag()? {
            match (etag, ewt) {
                (1, wire::WIRE_FIXED64) => time_ns = er.read_fixed64()?,
                (2, wire::WIRE_LEN_DELIM) => name = er.read_str()?,
                (4, wire::WIRE_VARINT) => dropped = er.read_varint()?,
                _ => er.skip(ewt)?,
            }
        }
        if !first {
            dst.push(',');
        }
        first = false;
        dst.push_str("{\"time_unix_nano\":");
        let _ = write!(dst, "{time_ns}");
        dst.push_str(",\"name\":");
        wire::push_json_str(dst, name);
        dst.push_str(",\"attributes\":");
        wire::write_kv_fields_json(eb, 3, None, None, dst)?;
        dst.push_str(",\"dropped_attributes_count\":");
        let _ = write!(dst, "{dropped}");
        dst.push('}');
    }
    dst.push(']');
    Ok(())
}

pub(super) fn write_span_links_json(
    span_bytes: &[u8],
    dst: &mut String,
) -> Result<(), wire::WireError> {
    dst.push('[');
    let mut r = wire::WireReader::new(span_bytes);
    let mut first = true;
    while let Some((tag, wt)) = r.next_tag()? {
        if tag != 13 || wt != wire::WIRE_LEN_DELIM {
            r.skip(wt)?;
            continue;
        }
        let lb = r.read_len_delimited()?;
        let mut lr = wire::WireReader::new(lb);
        let mut tid: &[u8] = &[];
        let mut sid: &[u8] = &[];
        let mut ts = "";
        while let Some((ltag, lwt)) = lr.next_tag()? {
            match (ltag, lwt) {
                (1, wire::WIRE_LEN_DELIM) => tid = lr.read_len_delimited()?,
                (2, wire::WIRE_LEN_DELIM) => sid = lr.read_len_delimited()?,
                (3, wire::WIRE_LEN_DELIM) => ts = lr.read_str()?,
                _ => lr.skip(lwt)?,
            }
        }
        if !first {
            dst.push(',');
        }
        first = false;
        let mut t_hex = [0u8; 32];
        let mut s_hex = [0u8; 16];
        dst.push_str("{\"trace_id\":");
        match wire::normalize_trace_id(tid, &mut t_hex) {
            Some(t) => wire::push_json_str(dst, t),
            None => dst.push_str("null"),
        }
        dst.push_str(",\"span_id\":");
        match wire::normalize_span_id(sid, &mut s_hex) {
            Some(sp) => wire::push_json_str(dst, sp),
            None => dst.push_str("null"),
        }
        dst.push_str(",\"trace_state\":");
        wire::push_json_str(dst, ts);
        dst.push_str(",\"attributes\":");
        wire::write_kv_fields_json(lb, 4, None, None, dst)?;
        dst.push('}');
    }
    dst.push(']');
    Ok(())
}

#[inline]
fn field<'a>(
    obj: &'a serde_json::Map<String, Value>,
    snake: &str,
    camel: &str,
) -> Option<&'a Value> {
    obj.get(snake)
        .filter(|v| !v.is_null())
        .or_else(|| obj.get(camel))
        .filter(|v| !v.is_null())
}

/// Mirrors `FieldParser.safe_bigint/1`: integers (or leading-integer strings)
/// clamped to the signed 64-bit range; anything else is `None`.
fn json_bigint(v: Option<&Value>) -> Option<i64> {
    match v? {
        Value::Number(n) => n
            .as_i64()
            .or_else(|| n.as_u64().map(|u| i64::try_from(u).unwrap_or(i64::MAX))),
        Value::String(s) => {
            let b = s.as_bytes();
            let digits_start = usize::from(matches!(b.first(), Some(b'+' | b'-')));
            let digits = b[digits_start..]
                .iter()
                .take_while(|c| c.is_ascii_digit())
                .count();
            if digits == 0 {
                return None;
            }
            let lit = &s[..digits_start + digits];
            Some(
                lit.parse::<i64>()
                    .unwrap_or(if b[0] == b'-' { i64::MIN } else { i64::MAX }),
            )
        }
        _ => None,
    }
}

/// Mirrors `FieldParser.encode_json/1`: objects and arrays are JSON-encoded,
/// strings already holding a JSON object/array pass through verbatim, and
/// anything else (null, scalars, non-JSON text) is `None` rather than `"null"`.
fn json_text(v: Option<&Value>) -> Option<Cow<'_, str>> {
    match v? {
        Value::String(s) => {
            let lead = s.trim_start().as_bytes().first();
            (matches!(lead, Some(b'{' | b'['))
                && serde_json::from_str::<serde::de::IgnoredAny>(s).is_ok())
            .then_some(Cow::Borrowed(s.as_str()))
        }
        v @ (Value::Object(_) | Value::Array(_)) => serde_json::to_string(v).ok().map(Cow::Owned),
        _ => None,
    }
}

#[inline]
fn json_i32(v: Option<&Value>) -> Option<i32> {
    v.and_then(Value::as_i64)
        .and_then(|i| i32::try_from(i).ok())
}

pub(super) fn transform_json_trace(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let val: Value = match serde_json::from_slice(msg.payload) {
        Ok(v) => v,
        Err(err) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json_trace".to_owned(),
                detail: err.to_string(),
            });
        }
    };
    let Some(obj) = val.as_object() else {
        return Ok(TransformOutcome::AckUnstored);
    };
    let id_bytes = |snake, camel| {
        field(obj, snake, camel)
            .and_then(Value::as_str)
            .map(str::as_bytes)
            .unwrap_or(&[])
    };
    let mut trace_hex = [0u8; 32];
    let Some(trace_id) = wire::normalize_trace_id(id_bytes("trace_id", "traceId"), &mut trace_hex)
    else {
        return Ok(TransformOutcome::AckUnstored);
    };
    let mut span_hex = [0u8; 16];
    let Some(span_id) = wire::normalize_span_id(id_bytes("span_id", "spanId"), &mut span_hex)
    else {
        return Ok(TransformOutcome::AckUnstored);
    };
    let mut parent_hex = [0u8; 16];
    let parent_id =
        wire::normalize_span_id(id_bytes("parent_span_id", "parentSpanId"), &mut parent_hex);
    let start_ns = json_bigint(field(obj, "start_time_unix_nano", "startTimeUnixNano"));
    let end_ns = json_bigint(field(obj, "end_time_unix_nano", "endTimeUnixNano"));
    let ts_us = obj
        .get("timestamp")
        .filter(|v| !v.is_null())
        .and_then(parse_value_timestamp_micros)
        .or_else(|| {
            [start_ns, end_ns]
                .into_iter()
                .flatten()
                .find(|&ns| ns > 0)
                .map(|ns| ns / 1_000)
        })
        .filter(|&us| us <= MAX_TIMESTAMP_US)
        .unwrap_or(msg.received_at_us);
    let service_name = field(obj, "service_name", "serviceName")
        .and_then(Value::as_str)
        .unwrap_or("unknown");
    let res_attrs = field(obj, "resource_attributes", "resourceAttributes");
    let res_str = |keys: &[&str]| {
        keys.iter().find_map(|k| {
            res_attrs
                .and_then(|r| r.get(*k))
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
        })
    };
    let non_empty_field = |snake, camel| {
        field(obj, snake, camel)
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
    };
    let service_ns = non_empty_field("service_namespace", "serviceNamespace")
        .or_else(|| res_str(&["service.namespace"]))
        .unwrap_or("");
    let deploy_env = non_empty_field("deployment_environment", "deploymentEnvironment")
        .or_else(|| res_str(&["deployment.environment.name", "deployment.environment"]))
        .unwrap_or("");

    let attrs_json = json_text(obj.get("attributes"));
    let res_json = json_text(res_attrs);
    let events_json = json_text(obj.get("events"));
    let links_json = json_text(obj.get("links"));
    let scope_attrs = match field(obj, "scope_attributes", "scopeAttributes") {
        Some(Value::Object(m)) if m.is_empty() => None,
        other => json_text(other).filter(|s| !s.is_empty() && &**s != "{}"),
    };
    let dropped = |snake, camel| {
        match field(obj, snake, camel) {
            Some(Value::Number(n)) => n.as_i64().filter(|&v| v >= 0),
            Some(Value::String(s)) => s.parse::<i64>().ok().filter(|&v| v >= 0),
            _ => None,
        }
        .map_or(0, |v| i32::try_from(v).unwrap_or(i32::MAX))
    };

    if let Some(sink) = wire::find_sink(sinks, TableId::OtelTraces) {
        use crate::transforms::logs::nul;
        let trace_state = nul::replace_nul_opt(non_empty_field("trace_state", "traceState"));
        let name = nul::replace_nul_opt(obj.get("name").and_then(Value::as_str));
        let service_name_clean = nul::replace_nul_cow(service_name);
        let service_version = nul::replace_nul_opt(
            field(obj, "service_version", "serviceVersion").and_then(Value::as_str),
        );
        let service_instance = nul::replace_nul_opt(
            field(obj, "service_instance", "serviceInstance").and_then(Value::as_str),
        );
        let service_ns_clean = nul::replace_nul_cow(service_ns);
        let deploy_env_clean = nul::replace_nul_cow(deploy_env);
        let scope_name =
            nul::replace_nul_opt(field(obj, "scope_name", "scopeName").and_then(Value::as_str));
        let scope_version = nul::replace_nul_opt(
            field(obj, "scope_version", "scopeVersion").and_then(Value::as_str),
        );
        let status_message = nul::replace_nul_opt(
            field(obj, "status_message", "statusMessage").and_then(Value::as_str),
        );
        sink.begin_row(ctx.msg_idx);
        sink.push_str(trace_id); // 0
        sink.push_str(span_id); // 1
        sink.push_timestamp_micros(ts_us); // 2
        sink.push_opt_str(parent_id); // 3
        sink.push_opt_str(trace_state.as_deref()); // 4
        sink.push_opt_str(name.as_deref()); // 5
        sink.push_opt_i32(json_i32(obj.get("kind"))); // 6
        sink.push_opt_i64(start_ns); // 7
        sink.push_opt_i64(end_ns); // 8
        sink.push_str(&service_name_clean); // 9
        sink.push_opt_str(service_version.as_deref()); // 10
        sink.push_opt_str(service_instance.as_deref()); // 11
        sink.push_str(&service_ns_clean); // 12
        sink.push_str(&deploy_env_clean); // 13
        sink.push_opt_str(scope_name.as_deref()); // 14
        sink.push_opt_str(scope_version.as_deref()); // 15
        sink.push_opt_json_raw(scope_attrs.as_deref()); // 16
        sink.push_i32(json_i32(field(obj, "status_code", "statusCode")).unwrap_or(0)); // 17
        sink.push_opt_str(status_message.as_deref()); // 18
        sink.push_opt_json_raw(attrs_json.as_deref()); // 19
        sink.push_opt_json_raw(res_json.as_deref()); // 20
        sink.push_opt_json_raw(events_json.as_deref()); // 21
        sink.push_opt_json_raw(links_json.as_deref()); // 22
        sink.push_i32(dropped(
            "dropped_attributes_count",
            "droppedAttributesCount",
        )); // 23
        sink.push_i32(dropped("dropped_events_count", "droppedEventsCount")); // 24
        sink.push_i32(dropped("dropped_links_count", "droppedLinksCount")); // 25
        sink.push_str(msg.ingest_identity); // 26
        sink.push_str(msg.ingest_agent_id); // 27
        sink.push_str(msg.ingest_partition); // 28
        if let Err(err) = sink.end_row() {
            return Ok(wire::row_rejected(&err));
        }
    }

    if !service_name.is_empty() && service_name != "unknown" {
        wire::emit_service_catalog_observation(msg, "traces", service_name, outputs);
    }
    emit_trace_summary_refresh(msg, ts_us, ts_us, outputs);
    Ok(TransformOutcome::Stored)
}
