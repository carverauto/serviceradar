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

use bytes::{BufMut, BytesMut};

use super::CSV_NULL_LITERAL;
use super::row_error::FieldFault;
use super::simd_scan;
use crate::transforms::ids::{encode_hex_lower, format_uuid_bytes_lower};

#[inline]
fn write_2digits(dst: &mut [u8], offset: usize, value: u32) {
    const PAIRS: [[u8; 2]; 100] = {
        let mut pairs = [[0; 2]; 100];
        let mut i = 0;
        while i < 100 {
            pairs[i] = [b'0' + i as u8 / 10, b'0' + i as u8 % 10];
            i += 1;
        }
        pairs
    };
    dst[offset..offset + 2].copy_from_slice(&PAIRS[value as usize]);
}

#[inline]
fn write_4digits(dst: &mut [u8], offset: usize, value: i64) {
    let v = value.clamp(0, 9999) as u32;
    write_2digits(dst, offset, v / 100);
    write_2digits(dst, offset + 2, v % 100);
}

#[inline]
fn write_6digits(dst: &mut [u8], offset: usize, value: u32) {
    write_2digits(dst, offset, value / 10_000);
    write_2digits(dst, offset + 2, value / 100 % 100);
    write_2digits(dst, offset + 4, value % 100);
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
    out.extend_from_slice(&datetime_bytes(unix_micros));
}

#[inline]
pub(crate) fn datetime_bytes(unix_micros: i64) -> [u8; 26] {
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
    buf
}

/// Writes lowercase hyphenated UUID directly into `out` with zero allocation.
#[inline]
pub fn write_uuid_lower(out: &mut BytesMut, bytes: &[u8; 16]) {
    let mut buf = [0u8; 36];
    format_uuid_bytes_lower(bytes, &mut buf);
    out.extend_from_slice(&buf);
}

#[inline]
pub(crate) fn decimal_bytes(mut value: u64, buf: &mut [u8; 20]) -> &[u8] {
    let mut pos = buf.len();
    while value >= 100 {
        pos -= 2;
        write_2digits(buf, pos, (value % 100) as u32);
        value /= 100;
    }
    if value < 10 {
        pos -= 1;
        buf[pos] = b'0' + value as u8;
    } else {
        pos -= 2;
        write_2digits(buf, pos, value as u32);
    }
    &buf[pos..]
}

#[inline]
pub fn write_u64(out: &mut BytesMut, value: u64) {
    if value < 10 {
        out.put_u8(b'0' + value as u8);
    } else {
        out.extend_from_slice(decimal_bytes(value, &mut [0; 20]));
    }
}

/// Writes decimal `i64` directly into `out` with zero allocation.
#[inline]
pub fn write_i64(out: &mut BytesMut, value: i64) {
    if value < 0 {
        out.extend_from_slice(b"-");
    }
    write_u64(out, value.unsigned_abs());
}

/// Non-finite values are written as `null_literal` (`\N` for CSV, `null` for JSON).
#[inline]
pub fn write_f64(out: &mut BytesMut, value: f64, null_literal: &[u8]) {
    if !value.is_finite() {
        out.extend_from_slice(null_literal);
        return;
    }
    let start = out.len();
    serde_json::to_writer((&mut *out).writer(), &value).expect("BytesMut write");
    if out[start..].ends_with(b".0") {
        out.truncate(out.len() - 2);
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
    for_each_json_fragment(value, |part| out.extend_from_slice(part.as_bytes()));
}

/// The wire projection and database sinks share one escape table and SIMD scan.
#[inline]
pub(crate) fn for_each_json_fragment(value: &str, mut append: impl FnMut(&str)) {
    let bytes = value.as_bytes();
    append("\"");
    let mut start = 0;
    while let Some(i) = simd_scan::first_match_json(bytes, start) {
        if i > start {
            append(&value[start..i]);
        }
        let mut unicode = *b"\\u0000";
        append(match bytes[i] {
            b'"' => "\\\"",
            b'\\' => "\\\\",
            0x08 => "\\b",
            0x0c => "\\f",
            b'\n' => "\\n",
            b'\r' => "\\r",
            b'\t' => "\\t",
            b @ 0x00..=0x1f => {
                encode_hex_lower(&[b], &mut unicode[4..]);
                std::str::from_utf8(&unicode).expect("ASCII escape")
            }
            _ => unreachable!(),
        });
        start = i + 1;
    }
    if start < bytes.len() {
        append(&value[start..]);
    }
    append("\"");
}
