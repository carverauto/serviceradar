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

//! Zero-allocation OTel trace/span identifier normalization matching
//! `ServiceRadar.EventWriter.OtelId`: already-hex text, legacy double-hex,
//! raw OTLP bytes, or standard base64 of the raw bytes. All-zero and
//! undecodable identifiers normalize to `None`.

use crate::transforms::ids::encode_hex_lower;

/// Normalizes a trace id (16 raw bytes) to 32 lowercase hex characters.
#[inline]
pub(crate) fn normalize_trace_id<'a>(value: &[u8], out: &'a mut [u8; 32]) -> Option<&'a str> {
    normalize(value, out)
}

/// Normalizes a span id (8 raw bytes) to 16 lowercase hex characters.
#[inline]
pub(crate) fn normalize_span_id<'a>(value: &[u8], out: &'a mut [u8; 16]) -> Option<&'a str> {
    normalize(value, out)
}

fn normalize<'a>(value: &[u8], out: &'a mut [u8]) -> Option<&'a str> {
    let hex_len = out.len();
    let byte_len = hex_len / 2;
    if value.is_empty() {
        return None;
    }
    if value.len() == hex_len && value.iter().all(u8::is_ascii_hexdigit) {
        for (dst, src) in out.iter_mut().zip(value) {
            *dst = src.to_ascii_lowercase();
        }
    } else if value.len() == hex_len * 2 && value.iter().all(u8::is_ascii_hexdigit) {
        let (chunks, _) = value.as_chunks::<2>();
        for (dst, pair) in out.iter_mut().zip(chunks) {
            let ch = (hex_val(pair[0])? << 4) | hex_val(pair[1])?;
            if !ch.is_ascii_hexdigit() {
                return None;
            }
            *dst = ch.to_ascii_lowercase();
        }
    } else if value.len() == byte_len {
        encode_hex_lower(value, out);
    } else {
        let mut raw = [0u8; 16];
        let raw = raw.get_mut(..byte_len)?;
        if !decode_base64_exact(value, raw) {
            return None;
        }
        encode_hex_lower(raw, out);
    }
    if out.iter().all(|&b| b == b'0') {
        return None;
    }
    // Every byte written above is lowercase ASCII hex.
    Some(unsafe { std::str::from_utf8_unchecked(out) })
}

#[inline]
fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

#[inline]
fn b64_val(b: u8) -> Option<u32> {
    match b {
        b'A'..=b'Z' => Some(u32::from(b - b'A')),
        b'a'..=b'z' => Some(u32::from(b - b'a') + 26),
        b'0'..=b'9' => Some(u32::from(b - b'0') + 52),
        b'+' => Some(62),
        b'/' => Some(63),
        _ => None,
    }
}

/// Strict padded standard base64 decode that must yield exactly `out.len()` bytes.
fn decode_base64_exact(input: &[u8], out: &mut [u8]) -> bool {
    if input.len() != out.len().div_ceil(3) * 4 {
        return false;
    }
    let mut written = 0usize;
    for (ci, chunk) in input.as_chunks::<4>().0.iter().enumerate() {
        let last = ci == input.len() / 4 - 1;
        let pad = chunk.iter().rev().take_while(|&&b| b == b'=').count();
        if pad > 2 || (pad > 0 && !last) {
            return false;
        }
        let mut acc = 0u32;
        for &b in &chunk[..4 - pad] {
            let Some(v) = b64_val(b) else { return false };
            acc = (acc << 6) | v;
        }
        acc <<= 6 * pad as u32;
        let bytes = [(acc >> 16) as u8, (acc >> 8) as u8, acc as u8];
        for &b in &bytes[..3 - pad] {
            let Some(slot) = out.get_mut(written) else {
                return false;
            };
            *slot = b;
            written += 1;
        }
    }
    written == out.len()
}
