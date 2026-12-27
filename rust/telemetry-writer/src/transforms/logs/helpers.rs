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

//! Severity, timestamp, UUID derivation, hex normalization, and JSON column
//! helpers shared across the `logs` transform submodules.

use chrono::{DateTime, Utc};
use serde_json::{Map, Value};

use sha2::{Digest, Sha256};

use crate::transforms::ids::{
    deterministic_uuid_v7_bytes, encode_hex_lower, otel_span_id_hex, otel_trace_id_hex,
};

use super::wire;

const RFC3164_TOLERANCE_SECS: i64 = 3_600;
const SYSLOG_AHEAD_SECS: i64 = 24 * 3_600;
const SYSLOG_BEHIND_SECS: i64 = 30 * 24 * 3_600;
const RFC3339_FIRST_SEC: i64 = -62_167_219_200;
const RFC3339_LAST_SEC: i64 = 253_402_300_799;

#[inline]
pub(super) fn source_kind(subject: &str) -> Option<&str> {
    let s = subject.trim();
    let mut parts = s.splitn(4, '.');
    let p0 = parts.next()?;
    let p1 = parts.next()?;
    if p0 == "traps" && p1 == "snmp" {
        return Some("snmp");
    }
    if p0 != "logs" || p1.is_empty() {
        return None;
    }
    if p1 == "normalized" {
        return parts.next().filter(|p| !p.is_empty());
    }
    Some(p1)
}

#[inline]
pub(super) fn normalize_otlp_severity(
    sev_num: i32,
    sev_text: Option<&str>,
    normalized: bool,
) -> (Option<&str>, Option<i32>) {
    let text = sev_text.filter(|s| !s.is_empty());
    let num = if sev_num == 0 && normalized {
        None
    } else if sev_num == 0 {
        Some(0)
    } else {
        Some(sev_num)
    };
    if (1..=24).contains(&sev_num) && text.is_none() {
        let derived = match (sev_num - 1) / 4 {
            0 => "TRACE",
            1 => "DEBUG",
            2 => "INFO",
            3 => "WARN",
            4 => "ERROR",
            _ => "FATAL",
        };
        (Some(derived), Some(sev_num))
    } else {
        (text, num)
    }
}

#[inline]
pub(super) fn derive_log_row_uuid(
    timestamp_ms: u64,
    msg_identity: Option<&str>,
    idx: usize,
    fallback_bytes: &[u8],
) -> [u8; 16] {
    let mut seed = wire::StackStr::<320>::new();
    if let Some(identity) = msg_identity
        && seed.push_str("log:")
        && seed.push_str(identity)
        && seed.push_byte(b':')
        && seed.push_u64(idx as u64)
    {
        return deterministic_uuid_v7_bytes(timestamp_ms, seed.as_bytes());
    }
    let digest = Sha256::digest(fallback_bytes);
    let mut hex = [0u8; 64];
    encode_hex_lower(&digest, &mut hex);
    seed.clear();
    let _ = seed.push_str("log:raw:");
    let _ = seed.push_u64(idx as u64);
    let _ = seed.push_byte(b':');
    let _ = seed.push_str(unsafe { std::str::from_utf8_unchecked(&hex) });
    deterministic_uuid_v7_bytes(timestamp_ms, seed.as_bytes())
}

pub(super) fn json_object_field(val: Option<&Value>) -> Map<String, Value> {
    match val {
        Some(Value::Object(m)) => m.clone(),
        Some(Value::String(s)) => serde_json::from_str::<Value>(s)
            .ok()
            .and_then(|v| v.as_object().cloned())
            .unwrap_or_default(),
        _ => Map::new(),
    }
}

pub(super) fn json_scalar_text(val: &Value) -> Option<String> {
    match val {
        Value::String(s) => Some(s.clone()),
        Value::Bool(b) => Some(if *b { "true" } else { "false" }.to_owned()),
        Value::Number(n) => {
            if let Some(i) = n.as_i64() {
                Some(i.to_string())
            } else {
                n.as_u64().map(|u| u.to_string())
            }
        }
        _ => None,
    }
}

pub(super) fn json_int_field(val: Option<&Value>) -> Option<i64> {
    match val? {
        Value::Number(n) => n
            .as_i64()
            .or_else(|| n.as_u64().map(|u| u.min(i64::MAX as u64) as i64)),
        Value::String(s) => {
            let trimmed = s.trim_start();
            let mut end = 0usize;
            for (i, ch) in trimmed.char_indices() {
                if (i == 0 && (ch == '+' || ch == '-')) || ch.is_ascii_digit() {
                    end = i + ch.len_utf8();
                } else {
                    break;
                }
            }
            if end == 0 {
                return None;
            }
            trimmed[..end].parse::<i64>().ok()
        }
        _ => None,
    }
}

fn json_unix_nanos(val: &Value, fallback: i64) -> i64 {
    match val {
        Value::String(s) => DateTime::parse_from_rfc3339(s)
            .ok()
            .and_then(|dt| dt.with_timezone(&Utc).timestamp_nanos_opt())
            .unwrap_or(fallback),
        Value::Number(n) => {
            if let Some(u) = n.as_u64() {
                if u > 1_000_000_000_000_000_000 {
                    i64::try_from(u).unwrap_or(fallback)
                } else if u > 1_000_000_000_000 {
                    (u as i64).saturating_mul(1_000_000)
                } else {
                    (u as i64).saturating_mul(1_000_000_000)
                }
            } else if let Some(f) = n.as_f64()
                && (-1.0e10..1.0e10).contains(&f)
            {
                (f * 1.0e6).round() as i64 * 1_000
            } else {
                fallback
            }
        }
        _ => fallback,
    }
}

pub(super) fn json_sender_time(
    obj: &Map<String, Value>,
    received_ns: i64,
) -> (i64, Vec<(String, Value)>) {
    let raw = obj
        .get("timestamp")
        .or_else(|| obj.get("time_unix_nano"))
        .or_else(|| obj.get("timeUnixNano"))
        .or_else(|| obj.get("observed_time_unix_nano"))
        .or_else(|| obj.get("observedTimeUnixNano"));
    let sender_ns = raw.map_or(received_ns, |v| json_unix_nanos(v, received_ns));
    let sender_sec = sender_ns.div_euclid(1_000_000_000);
    let recv_sec = received_ns.div_euclid(1_000_000_000);
    let ahead = sender_sec - recv_sec;
    let syslog_fmt = obj.get("_syslog_format").and_then(Value::as_str);
    let implausible = match syslog_fmt {
        Some("rfc3164") => ahead.abs() > RFC3164_TOLERANCE_SECS,
        Some(_) => !(-SYSLOG_BEHIND_SECS..=SYSLOG_AHEAD_SECS).contains(&ahead),
        None => false,
    };
    if sender_ns >= 0 && !implausible {
        (sender_ns, Vec::new())
    } else {
        let mut extra = vec![("_syslog_timestamp_fallback".to_owned(), Value::Bool(true))];
        if (RFC3339_FIRST_SEC..=RFC3339_LAST_SEC).contains(&sender_sec)
            && let Some(dt) = DateTime::<Utc>::from_timestamp(sender_sec, 0)
        {
            extra.push((
                "_syslog_original_timestamp".to_owned(),
                Value::String(dt.to_rfc3339()),
            ));
        }
        (received_ns, extra)
    }
}

pub(super) fn json_observed_time(obj: &Map<String, Value>, received_ns: i64) -> i64 {
    obj.get("observed_timestamp")
        .or_else(|| obj.get("observedTimestamp"))
        .or_else(|| obj.get("observed_time_unix_nano"))
        .or_else(|| obj.get("observedTimeUnixNano"))
        .map(|v| json_unix_nanos(v, received_ns))
        .filter(|&ns| ns >= 0)
        .unwrap_or(received_ns)
}

pub(super) fn json_severity(obj: &Map<String, Value>) -> (Option<String>, Option<i32>) {
    let explicit = obj
        .get("severity_text")
        .or_else(|| obj.get("severityText"))
        .or_else(|| obj.get("severity"));
    let number = json_int_field(
        obj.get("severity_number")
            .or_else(|| obj.get("severityNumber")),
    );
    let (text, num) = if let Some(Value::String(s)) = explicit
        && !s.is_empty()
    {
        (Some(s.clone()), number)
    } else if let Some(lvl) = obj.get("level")
        && !lvl.is_null()
    {
        let (lt, ln) = severity_from_level(lvl);
        (Some(lt.to_owned()), number.or(Some(i64::from(ln))))
    } else {
        (
            explicit
                .and_then(json_scalar_text)
                .filter(|s| !s.is_empty()),
            number,
        )
    };
    let valid_num = num
        .filter(|&n| n > 0 && n <= i64::from(i32::MAX))
        .map(|n| n as i32);
    (text, valid_num)
}

fn severity_from_level(level: &Value) -> (&'static str, i32) {
    let numeric = match level {
        Value::Number(n) => n.as_i64().or_else(|| n.as_f64().map(|f| f.round() as i64)),
        Value::String(s) => s.trim().parse::<i64>().ok(),
        _ => None,
    };
    if let Some(v) = numeric {
        return match v {
            0..=2 => ("FATAL", 21),
            3 => ("ERROR", 19),
            4 => ("WARN", 15),
            5 | 6 => ("INFO", 9),
            7 => ("DEBUG", 5),
            _ => ("INFO", 9),
        };
    }
    let name = match level {
        Value::String(s) => s.trim().to_ascii_lowercase(),
        Value::Bool(b) => (if *b { "true" } else { "false" }).to_owned(),
        _ => String::new(),
    };
    match name.as_str() {
        "fatal" | "critical" | "emergency" | "alert" | "very high" | "very_high" => ("FATAL", 23),
        "high" | "error" => ("ERROR", 19),
        "medium" | "warn" | "warning" => ("WARN", 15),
        "debug" | "trace" => ("DEBUG", 7),
        _ => ("INFO", 11),
    }
}

pub(super) fn json_extract_body(obj: &Map<String, Value>) -> Option<String> {
    if let Some(b) = obj.get("body") {
        match b {
            Value::String(s) => return Some(s.clone()),
            Value::Object(_) | Value::Array(_) => return serde_json::to_string(b).ok(),
            _ => {}
        }
    }
    obj.get("message")
        .or_else(|| obj.get("msg"))
        .or_else(|| obj.get("short_message"))
        .and_then(Value::as_str)
        .map(str::to_owned)
}

pub(super) fn json_service_field(
    obj: &Map<String, Value>,
    res: &Map<String, Value>,
    snake: &str,
    camel: &str,
    res_key: &str,
) -> Option<String> {
    obj.get(snake)
        .or_else(|| obj.get(camel))
        .or_else(|| res.get(res_key))
        .and_then(json_scalar_text)
}

pub(super) fn json_scope(
    obj: &Map<String, Value>,
) -> (Option<String>, Option<String>, Map<String, Value>) {
    let described = obj.get("scope");
    let described_obj = described.and_then(Value::as_object);
    let name = obj
        .get("scope_name")
        .or_else(|| obj.get("scopeName"))
        .or_else(|| {
            described_obj.and_then(|d| {
                d.get("name")
                    .or_else(|| d.get("scopeName"))
                    .or_else(|| d.get("scope_name"))
            })
        })
        .or_else(|| described.filter(|v| v.as_str().is_some_and(|s| !s.is_empty())))
        .and_then(json_scalar_text)
        .filter(|s| !s.is_empty());
    let version = obj
        .get("scope_version")
        .or_else(|| obj.get("scopeVersion"))
        .or_else(|| {
            described_obj.and_then(|d| {
                d.get("version")
                    .or_else(|| d.get("scopeVersion"))
                    .or_else(|| d.get("scope_version"))
            })
        })
        .and_then(json_scalar_text)
        .filter(|s| !s.is_empty());
    let attrs = json_object_field(
        obj.get("scope_attributes")
            .or_else(|| obj.get("scopeAttributes"))
            .or(described),
    );
    (name, version, attrs)
}

pub(super) fn normalize_hex_trace_id(s: &str) -> Option<String> {
    let mut raw = [0u8; 16];
    let bytes = s.trim().as_bytes();
    if bytes.len() != 32 {
        return None;
    }
    hex::decode_to_slice(bytes, &mut raw).ok()?;
    let mut out = [0u8; 32];
    if otel_trace_id_hex(&raw, &mut out) {
        std::str::from_utf8(&out).ok().map(str::to_owned)
    } else {
        None
    }
}

pub(super) fn normalize_hex_span_id(s: &str) -> Option<String> {
    let mut raw = [0u8; 8];
    let bytes = s.trim().as_bytes();
    if bytes.len() != 16 {
        return None;
    }
    hex::decode_to_slice(bytes, &mut raw).ok()?;
    let mut out = [0u8; 16];
    if otel_span_id_hex(&raw, &mut out) {
        std::str::from_utf8(&out).ok().map(str::to_owned)
    } else {
        None
    }
}

pub(super) fn put_ingest(
    dst: &mut String,
    start: usize,
    msg: &crate::transforms::MessageView<'_>,
    scratch: &mut serviceradar_rule_index::RecordArena,
) -> Result<(), wire::WireError> {
    use crate::transforms::candidates::{node_field, string_field};

    if dst[start..].contains(r#""serviceradar"#) {
        if !scratch.decode(&dst[start..]) {
            return Err(wire::WireError::new("invalid log attributes"));
        }
        dst.truncate(start);
        dst.push('{');
        scratch.root().for_each_field(|key, value| {
            if key == "serviceradar" && value.is_object() {
                if !dst.ends_with('{') {
                    dst.push(',');
                }
                dst.push_str(r#""serviceradar":{"#);
                value.for_each_field(|name, field| {
                    if name != "ingest" && !name.starts_with("ingest.") {
                        node_field(dst, name, field);
                    }
                });
                dst.push('}');
            } else if key != "serviceradar.ingest" && !key.starts_with("serviceradar.ingest.") {
                node_field(dst, key, value);
            }
        });
    } else {
        dst.pop();
    }
    if !dst.ends_with('{') {
        dst.push(',');
    }
    dst.push_str(r#""serviceradar.ingest":{"#);
    string_field(dst, "subject", msg.subject);
    if let Some(reply) = msg.reply_to {
        string_field(dst, "reply_to", reply);
    }
    let mut time = crate::arena::datetime_bytes(msg.received_at_us);
    time[10] = b'T';
    dst.push_str(r#","received_at":""#);
    dst.push_str(std::str::from_utf8(&time).unwrap());
    dst.push_str("Z\"");
    if let Some(kind) = source_kind(msg.subject).filter(|_| msg.subject.trim().starts_with("logs."))
    {
        string_field(dst, "source_kind", kind);
    }
    if msg.subject.starts_with(super::NORMALIZED_SUBJECT_PREFIX)
        && let Some(id) = msg.ruleset_id.filter(|v| !v.is_empty())
    {
        string_field(dst, "ruleset_id", id);
    }
    dst.push_str("}}");
    Ok(())
}
