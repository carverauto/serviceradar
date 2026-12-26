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

//! Zero-allocation stack formatters writing into caller-owned [`BytesMut`]
//! buffers.

use std::fmt::{self, Write as _};

use bytes::BytesMut;

use super::CSV_NULL_LITERAL;
use super::row_error::FieldFault;
use super::simd_scan;
use crate::transforms::ids::{encode_hex_lower, format_uuid_bytes_lower};

/// Fixed-capacity stack writer implementing `core::fmt::Write`.
struct StackFmtBuf<'a> {
    buf: &'a mut [u8],
    len: usize,
}

impl<'a> StackFmtBuf<'a> {
    #[inline]
    fn new(buf: &'a mut [u8]) -> Self {
        Self { buf, len: 0 }
    }

    #[inline]
    fn as_bytes(&self) -> &[u8] {
        &self.buf[..self.len]
    }
}

impl fmt::Write for StackFmtBuf<'_> {
    fn write_str(&mut self, s: &str) -> fmt::Result {
        let bytes = s.as_bytes();
        let avail = self.buf.len().saturating_sub(self.len);
        if bytes.len() > avail {
            return Err(fmt::Error);
        }
        self.buf[self.len..self.len + bytes.len()].copy_from_slice(bytes);
        self.len += bytes.len();
        Ok(())
    }
}

#[inline]
fn write_2digits(dst: &mut [u8], offset: usize, value: u32) {
    dst[offset] = b'0' + (value / 10) as u8;
    dst[offset + 1] = b'0' + (value % 10) as u8;
}

#[inline]
fn write_4digits(dst: &mut [u8], offset: usize, value: i64) {
    let v = value.clamp(0, 9999) as u32;
    dst[offset] = b'0' + (v / 1000) as u8;
    dst[offset + 1] = b'0' + ((v / 100) % 10) as u8;
    dst[offset + 2] = b'0' + ((v / 10) % 10) as u8;
    dst[offset + 3] = b'0' + (v % 10) as u8;
}

#[inline]
fn write_6digits(dst: &mut [u8], offset: usize, value: u32) {
    dst[offset] = b'0' + (value / 100_000) as u8;
    dst[offset + 1] = b'0' + ((value / 10_000) % 10) as u8;
    dst[offset + 2] = b'0' + ((value / 1_000) % 10) as u8;
    dst[offset + 3] = b'0' + ((value / 100) % 10) as u8;
    dst[offset + 4] = b'0' + ((value / 10) % 10) as u8;
    dst[offset + 5] = b'0' + (value % 10) as u8;
}

/// Converts days since Unix epoch (1970-01-01) to Gregorian `(year, month, day)`
/// using Howard Hinnant's branch-free integer algorithm.
#[inline]
fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719_468;
    let era = z.div_euclid(146_097);
    let doe = (z - era * 146_097) as u64; // [0, 146096]
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365; // [0, 399]
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100); // [0, 365]
    let mp = (5 * doy + 2) / 153; // [0, 11]
    let d = doy - (153 * mp + 2) / 5 + 1; // [1, 31]
    let m = if mp < 10 { mp + 3 } else { mp - 9 }; // [1, 12]
    let year = if m <= 2 { y + 1 } else { y };
    (year, m as u32, d as u32)
}

/// Writes UTC `YYYY-MM-DD HH:MM:SS.ffffff` directly into `out` with zero allocation.
#[inline]
pub fn write_datetime_micros(out: &mut BytesMut, unix_micros: i64) {
    let secs = unix_micros.div_euclid(1_000_000);
    let micros = unix_micros.rem_euclid(1_000_000) as u32;
    let days = secs.div_euclid(86_400);
    let sod = secs.rem_euclid(86_400) as u32;

    let (year, month, day) = civil_from_days(days);
    let hour = sod / 3600;
    let minute = (sod % 3600) / 60;
    let second = sod % 60;

    let mut buf = [0u8; 26];
    write_4digits(&mut buf, 0, year);
    buf[4] = b'-';
    write_2digits(&mut buf, 5, month);
    buf[7] = b'-';
    write_2digits(&mut buf, 8, day);
    buf[10] = b' ';
    write_2digits(&mut buf, 11, hour);
    buf[13] = b':';
    write_2digits(&mut buf, 14, minute);
    buf[16] = b':';
    write_2digits(&mut buf, 17, second);
    buf[19] = b'.';
    write_6digits(&mut buf, 20, micros);
    out.extend_from_slice(&buf);
}

/// Writes lowercase hyphenated UUID directly into `out` with zero allocation.
#[inline]
pub fn write_uuid_lower(out: &mut BytesMut, bytes: &[u8; 16]) {
    let mut buf = [0u8; 36];
    format_uuid_bytes_lower(bytes, &mut buf);
    out.extend_from_slice(&buf);
}

/// Writes decimal `u64` directly into `out` with zero allocation.
#[inline]
pub fn write_u64(out: &mut BytesMut, mut value: u64) {
    if value == 0 {
        out.extend_from_slice(b"0");
        return;
    }
    let mut buf = [0u8; 20];
    let mut pos = buf.len();
    while value > 0 {
        pos -= 1;
        buf[pos] = b'0' + (value % 10) as u8;
        value /= 10;
    }
    out.extend_from_slice(&buf[pos..]);
}

/// Writes decimal `i64` directly into `out` with zero allocation.
#[inline]
pub fn write_i64(out: &mut BytesMut, value: i64) {
    if value < 0 {
        out.extend_from_slice(b"-");
    }
    write_u64(out, value.unsigned_abs());
}

/// Writes the shortest round-trip decimal form of `value` into `out` using a
/// stack buffer (no heap allocation).
///
/// Magnitudes in `[1e-5, 1e16)` use plain notation; all others use `1.5e-7`
/// style exponent notation, which StarRocks, PostgreSQL and JSON all accept.
/// Non-finite values are written as `null_literal` (`\N` for CSV, `null` for JSON).
#[inline]
pub fn write_f64(out: &mut BytesMut, value: f64, null_literal: &[u8]) {
    if !value.is_finite() {
        out.extend_from_slice(null_literal);
        return;
    }
    let mut raw = [0u8; 64];
    let mut writer = StackFmtBuf::new(&mut raw);
    let magnitude = value.abs();
    let written = if magnitude == 0.0 || (1e-5..1e16).contains(&magnitude) {
        write!(writer, "{value}")
    } else {
        write!(writer, "{value:e}")
    };
    if written.is_ok() {
        out.extend_from_slice(writer.as_bytes());
    } else {
        out.extend_from_slice(null_literal);
    }
}

/// Writes `bool` as `true` or `false` directly into `out`.
#[inline]
pub fn write_bool(out: &mut BytesMut, value: bool) {
    out.extend_from_slice(if value { b"true" } else { b"false" });
}

/// Writes a StarRocks delimited CSV field into `out`.
///
/// The load is unenclosed and unescaped, so StarRocks takes every byte
/// literally (backslashes included) except for two cases this function cannot
/// represent and therefore refuses, writing nothing: a value containing the
/// `\x1f` / `\x1e` separators, and a value exactly equal to `\N`, which
/// StarRocks would load as SQL NULL. `None` writes the `\N` NULL marker.
#[inline]
pub fn write_csv_field(out: &mut BytesMut, value: Option<&str>) -> Result<(), FieldFault> {
    let Some(s) = value else {
        out.extend_from_slice(CSV_NULL_LITERAL);
        return Ok(());
    };
    let bytes = s.as_bytes();
    if bytes == CSV_NULL_LITERAL {
        return Err(FieldFault::CsvNullMarker);
    }
    if simd_scan::first_match_csv(bytes, 0).is_some() {
        return Err(FieldFault::CsvSeparator);
    }
    out.extend_from_slice(bytes);
    Ok(())
}

/// Writes pre-serialized JSON into `out` as one NDJSON value, dropping
/// insignificant CR/LF whitespace so the line framing holds.
///
/// JSON forbids raw control characters inside strings, so a CR or LF found
/// inside a string literal is rejected as [`FieldFault::InvalidJson`].
#[inline]
pub fn write_json_raw_single_line(out: &mut BytesMut, raw_json: &str) -> Result<(), FieldFault> {
    let bytes = raw_json.as_bytes();
    if !bytes.contains(&b'\n') && !bytes.contains(&b'\r') {
        out.extend_from_slice(bytes);
        return Ok(());
    }
    let mut in_string = false;
    let mut escaped = false;
    let mut start = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        if in_string {
            if escaped {
                escaped = false;
            } else if b == b'\\' {
                escaped = true;
            } else if b == b'"' {
                in_string = false;
            } else if b == b'\n' || b == b'\r' {
                return Err(FieldFault::InvalidJson);
            }
        } else if b == b'"' {
            in_string = true;
        } else if b == b'\n' || b == b'\r' {
            out.extend_from_slice(&bytes[start..i]);
            start = i + 1;
        }
    }
    out.extend_from_slice(&bytes[start..]);
    Ok(())
}

/// Writes a JSON-quoted and escaped string directly into `out`.
///
/// Fast-paths clean strings with no quotes, backslashes, or ASCII control bytes.
#[inline]
pub fn write_json_escaped_str(out: &mut BytesMut, value: &str) {
    let bytes = value.as_bytes();
    out.extend_from_slice(b"\"");
    let mut start = 0usize;
    let mut uni = *b"\\u0000";
    while let Some(i) = simd_scan::first_match_json(bytes, start) {
        if i > start {
            out.extend_from_slice(&bytes[start..i]);
        }
        let b = bytes[i];
        let rep: &[u8] = match b {
            b'"' => b"\\\"",
            b'\\' => b"\\\\",
            0x08 => b"\\b",
            0x0c => b"\\f",
            b'\n' => b"\\n",
            b'\r' => b"\\r",
            b'\t' => b"\\t",
            0x00..=0x1f => {
                let mut hex = [0u8; 2];
                encode_hex_lower(&[b], &mut hex);
                uni[4] = hex[0];
                uni[5] = hex[1];
                &uni
            }
            _ => unreachable!(),
        };
        out.extend_from_slice(rep);
        start = i + 1;
    }
    if start < bytes.len() {
        out.extend_from_slice(&bytes[start..]);
    }
    out.extend_from_slice(b"\"");
}
