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

use chrono::{DateTime, Datelike, Timelike, Utc};
use serde_json::Value;
use std::io::Write as _;

use crate::transforms::ids::{deterministic_uuid_v7, timestamp_ms_from_micros};

/// An Elixir `DateTime` in UTC: an instant plus the sub-second precision
/// `DateTime.to_string/1` prints.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct ExDateTime {
    pub(super) unix_us: i64,
    pub(super) precision: u8,
}

impl ExDateTime {
    pub(super) const fn new(unix_us: i64, precision: u8) -> Self {
        Self { unix_us, precision }
    }

    /// `DateTime.to_string/1`: `YYYY-MM-DD HH:MM:SS[.f{precision}]Z`.
    fn write_to(&self, out: &mut Vec<u8>) {
        if (-62_167_219_200_000_000..253_402_300_800_000_000).contains(&self.unix_us) {
            let bytes = crate::arena::datetime_bytes(self.unix_us);
            let len = match self.precision {
                0 => 19,
                n => 20 + usize::from(n.min(6)),
            };
            out.extend_from_slice(&bytes[..len]);
            out.push(b'Z');
            return;
        }
        let Some(dt) = DateTime::<Utc>::from_timestamp_micros(self.unix_us) else {
            return;
        };
        let _ = write!(
            out,
            "{:04}-{:02}-{:02} {:02}:{:02}:{:02}",
            dt.year(),
            dt.month(),
            dt.day(),
            dt.hour(),
            dt.minute(),
            dt.second()
        );
        if self.precision > 0 {
            let mut frac = self.unix_us.rem_euclid(1_000_000) as u32;
            let mut digits = [b'0'; 6];
            for d in digits.iter_mut().rev() {
                *d = b'0' + (frac % 10) as u8;
                frac /= 10;
            }
            let prec = usize::from(self.precision.min(6));
            out.push(b'.');
            out.extend_from_slice(&digits[..prec]);
        }
        out.push(b'Z');
    }
}

/// `FieldParser.parse_timestamp/1` for an integer epoch.
#[inline]
fn parse_epoch(ts: i128) -> Option<ExDateTime> {
    let (us, precision) = if ts >= 1_000_000_000_000_000_000 {
        (ts / 1_000, 6)
    } else if ts >= 1_000_000_000_000_000 {
        (ts, 6)
    } else if ts >= 1_000_000_000_000 {
        (ts.checked_mul(1_000)?, 3)
    } else {
        (ts.checked_mul(1_000_000)?, 0)
    };
    let us = i64::try_from(us).ok()?;
    if !(-62_167_219_200_000_000..253_402_300_800_000_000).contains(&us) {
        DateTime::<Utc>::from_timestamp_micros(us)?;
    }
    Some(ExDateTime::new(us, precision))
}

/// `FieldParser.parse_timestamp/1` for an ISO 8601 string with an offset.
pub(super) fn parse_iso8601(s: &str) -> Option<ExDateTime> {
    let dt = DateTime::parse_from_rfc3339(s).ok()?;
    let time_part = s.get(10..).unwrap_or("");
    let precision = time_part
        .split_once('.')
        .map(|(_, frac)| frac.bytes().take_while(u8::is_ascii_digit).count())
        .unwrap_or(0)
        .min(6) as u8;
    Some(ExDateTime::new(dt.timestamp_micros(), precision))
}

/// `FieldParser.parse_timestamp/1` over a decoded JSON value; `None` where
/// Elixir falls back to the wall clock.
pub(super) fn parse_json_timestamp(v: &Value) -> Option<ExDateTime> {
    match v {
        Value::String(s) => parse_iso8601(s),
        Value::Number(n) => n
            .as_i64()
            .map(i128::from)
            .or_else(|| n.as_u64().map(i128::from))
            .and_then(parse_epoch),
        _ => None,
    }
}

/// One component of the hashed observation; `Nil` hashes as the empty string.
pub(super) enum Part<'a> {
    Nil,
    Str(&'a str),
    Int(i64),
    Unsigned(u64),
    Time(ExDateTime),
    Json(&'a Value),
}

impl Part<'_> {
    pub(super) fn opt_str(v: Option<&str>) -> Part<'_> {
        v.map_or(Part::Nil, Part::Str)
    }

    pub(super) fn opt_time(v: Option<ExDateTime>) -> Part<'static> {
        v.map_or(Part::Nil, Part::Time)
    }

    #[inline(always)]
    fn write_to(&self, out: &mut Vec<u8>) {
        match self {
            Part::Nil => {}
            Part::Str(s) => {
                out.extend_from_slice(s.as_bytes());
            }
            Part::Unsigned(i) if *i < 10 => {
                out.push(b'0' + *i as u8);
            }
            Part::Unsigned(i) => {
                let mut buf = [0; 20];
                let digits = crate::arena::decimal_bytes(*i, &mut buf);
                out.extend_from_slice(digits);
            }
            Part::Int(i) => {
                let _ = write!(out, "{i}");
            }
            Part::Time(t) => {
                t.write_to(out);
            }
            Part::Json(v) => write_json_to_writer(v, out),
        }
    }
}

/// Elixir `to_string/1` of a decoded JSON scalar.
#[cold]
fn write_json_to_writer(v: &Value, out: &mut Vec<u8>) {
    match v {
        Value::Null => {}
        Value::Bool(b) => {
            out.extend_from_slice(if *b { b"true" } else { b"false" });
        }
        Value::String(s) => {
            out.extend_from_slice(s.as_bytes());
        }
        Value::Number(n) => {
            if let Some(i) = n.as_i64() {
                let _ = write!(out, "{i}");
            } else if let Some(u) = n.as_u64() {
                let _ = write!(out, "{u}");
            } else if let Some(f) = n.as_f64() {
                if f.fract() == 0.0 && f.abs() < 1e15 {
                    let _ = write!(out, "{f:.1}");
                } else {
                    let _ = write!(out, "{f}");
                }
            }
        }
        other => {
            let _ = write!(out, "{other}");
        }
    }
}

/// The 24 hashed fields in `Identity.hash_observation/1` order.
pub(super) const OBSERVATION_PARTS: usize = 24;

pub(super) fn hash_observation(
    time_us: i64,
    parts: &[Part<'_>; OBSERVATION_PARTS],
    writer: &mut Vec<u8>,
    out: &mut [u8; 36],
) {
    writer.clear();
    for (i, part) in parts.iter().enumerate() {
        if i > 0 {
            writer.push(b'|');
        }
        part.write_to(writer);
    }
    deterministic_uuid_v7(timestamp_ms_from_micros(time_us), writer, out);
}

#[inline]
fn push_u64_nonzero(buf: &mut Vec<u8>, v: u64) {
    if v == 0 {
        return;
    }
    if v < 10 {
        buf.push(b'0' + v as u8);
    } else {
        let mut tmp = [0u8; 20];
        buf.extend_from_slice(crate::arena::decimal_bytes(v, &mut tmp));
    }
}

#[inline]
fn push_u64_always(buf: &mut Vec<u8>, v: u64) {
    if v < 10 {
        buf.push(b'0' + v as u8);
    } else {
        let mut tmp = [0u8; 20];
        buf.extend_from_slice(crate::arena::decimal_bytes(v, &mut tmp));
    }
}

/// Fast-path equivalent of `hash_observation` for protobuf flows: writes the
/// exact 24 pipe-separated fields into a fixed stack buffer (falling back to
/// `writer` only for unusually long partitions) without constructing the
/// 24-element `Part` enum array.
#[allow(clippy::too_many_arguments)]
#[inline]
pub(super) fn hash_proto_observation(
    time: ExDateTime,
    time_dt: Option<&[u8; 26]>,
    chosen_ns: Option<u64>,
    src_ip: Option<&str>,
    src_port: u32,
    dst_ip: Option<&str>,
    dst_port: u32,
    proto: u32,
    sampler: Option<&str>,
    bytes_total: u64,
    packets_total: u64,
    bytes_out: u64,
    packets_out: u64,
    start: Option<ExDateTime>,
    end: Option<ExDateTime>,
    partition: &str,
    tcp_flags: u32,
    in_if: u32,
    out_if: u32,
    src_as: u32,
    dst_as: u32,
    writer: &mut Vec<u8>,
    out: &mut [u8; 36],
) {
    if let Some(dt) = time_dt
        && start.is_none()
        && end.is_none()
        && partition.len() <= 64
    {
        let mut stack = [0u8; 384];
        let mut pos = 0usize;
        macro_rules! put_bytes {
            ($b:expr) => {{
                let slice: &[u8] = $b;
                stack[pos..pos + slice.len()].copy_from_slice(slice);
                pos += slice.len();
            }};
        }
        macro_rules! put_u64 {
            ($v:expr) => {{
                let v: u64 = $v;
                if v < 10 {
                    stack[pos] = b'0' + v as u8;
                    pos += 1;
                } else {
                    let mut tmp = [0u8; 20];
                    put_bytes!(crate::arena::decimal_bytes(v, &mut tmp));
                }
            }};
        }
        macro_rules! put_nz {
            ($v:expr) => {{
                let v: u64 = $v;
                if v != 0 {
                    put_u64!(v);
                }
            }};
        }
        put_bytes!(dt);
        stack[pos] = b'Z';
        pos += 1;
        stack[pos] = b'|';
        pos += 1;
        if let Some(ns) = chosen_ns {
            put_u64!(ns);
        }
        stack[pos] = b'|';
        pos += 1;
        if let Some(s) = src_ip {
            put_bytes!(s.as_bytes());
        }
        stack[pos] = b'|';
        pos += 1;
        put_nz!(u64::from(src_port));
        stack[pos] = b'|';
        pos += 1;
        if let Some(s) = dst_ip {
            put_bytes!(s.as_bytes());
        }
        stack[pos] = b'|';
        pos += 1;
        put_nz!(u64::from(dst_port));
        stack[pos] = b'|';
        pos += 1;
        put_nz!(u64::from(proto));
        stack[pos] = b'|';
        pos += 1;
        if let Some(s) = sampler {
            put_bytes!(s.as_bytes());
        }
        stack[pos] = b'|';
        pos += 1;
        put_u64!(bytes_total);
        stack[pos] = b'|';
        pos += 1;
        put_u64!(packets_total);
        stack[pos] = b'|';
        pos += 1;
        put_nz!(bytes_out);
        stack[pos] = b'|';
        pos += 1;
        put_nz!(packets_out);
        put_bytes!(b"||||");
        put_bytes!(partition.as_bytes());
        stack[pos] = b'|';
        pos += 1;
        put_nz!(u64::from(tcp_flags));
        stack[pos] = b'|';
        pos += 1;
        put_nz!(u64::from(in_if));
        stack[pos] = b'|';
        pos += 1;
        put_nz!(u64::from(out_if));
        stack[pos] = b'|';
        pos += 1;
        put_nz!(u64::from(src_as));
        stack[pos] = b'|';
        pos += 1;
        put_nz!(u64::from(dst_as));
        put_bytes!(b"|||");
        deterministic_uuid_v7(timestamp_ms_from_micros(time.unix_us), &stack[..pos], out);
        return;
    }
    writer.clear();
    if let Some(dt) = time_dt {
        writer.extend_from_slice(dt);
        writer.push(b'Z');
    } else {
        time.write_to(writer);
    }
    writer.push(b'|');
    if let Some(ns) = chosen_ns {
        push_u64_always(writer, ns);
    }
    writer.push(b'|');
    if let Some(s) = src_ip {
        writer.extend_from_slice(s.as_bytes());
    }
    writer.push(b'|');
    push_u64_nonzero(writer, u64::from(src_port));
    writer.push(b'|');
    if let Some(s) = dst_ip {
        writer.extend_from_slice(s.as_bytes());
    }
    writer.push(b'|');
    push_u64_nonzero(writer, u64::from(dst_port));
    writer.push(b'|');
    push_u64_nonzero(writer, u64::from(proto));
    writer.push(b'|');
    if let Some(s) = sampler {
        writer.extend_from_slice(s.as_bytes());
    }
    writer.push(b'|');
    push_u64_always(writer, bytes_total);
    writer.push(b'|');
    push_u64_always(writer, packets_total);
    writer.push(b'|');
    push_u64_nonzero(writer, bytes_out);
    writer.push(b'|');
    push_u64_nonzero(writer, packets_out);
    writer.push(b'|');
    if let Some(t) = start {
        t.write_to(writer);
    }
    writer.push(b'|');
    if let Some(t) = end {
        t.write_to(writer);
    }
    writer.extend_from_slice(b"||");
    writer.extend_from_slice(partition.as_bytes());
    writer.push(b'|');
    push_u64_nonzero(writer, u64::from(tcp_flags));
    writer.push(b'|');
    push_u64_nonzero(writer, u64::from(in_if));
    writer.push(b'|');
    push_u64_nonzero(writer, u64::from(out_if));
    writer.push(b'|');
    push_u64_nonzero(writer, u64::from(src_as));
    writer.push(b'|');
    push_u64_nonzero(writer, u64::from(dst_as));
    writer.extend_from_slice(b"|||");
    deterministic_uuid_v7(timestamp_ms_from_micros(time.unix_us), writer, out);
}
