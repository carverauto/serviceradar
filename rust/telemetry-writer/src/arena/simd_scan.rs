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

//! Zero-dependency 16-byte SIMD byte scanners for StarRocks CSV and JSON
//! string escaping, with portable scalar fallback for tail bytes and other
//! architectures.

use super::{CSV_COLUMN_SEP, CSV_ROW_DELIM};

#[inline]
fn first_match_csv_scalar(bytes: &[u8], from: usize) -> Option<usize> {
    let mut i = from;
    while bytes.len().saturating_sub(i) >= 8 {
        let word = u64::from_le_bytes(bytes[i..i + 8].try_into().unwrap());
        let diff = (word ^ u64::from_le_bytes([CSV_ROW_DELIM; 8])) & 0xfefe_fefe_fefe_fefe;
        let hits = diff.wrapping_sub(0x0101_0101_0101_0101) & !diff & 0x8080_8080_8080_8080;
        if hits != 0 {
            return Some(i + hits.trailing_zeros() as usize / 8);
        }
        i += 8;
    }
    while i < bytes.len() {
        let b = bytes[i];
        if b == CSV_COLUMN_SEP || b == CSV_ROW_DELIM {
            return Some(i);
        }
        i += 1;
    }
    None
}

#[inline]
fn first_match_json_scalar(bytes: &[u8], from: usize) -> Option<usize> {
    let mut i = from;
    while i < bytes.len() {
        let b = bytes[i];
        if b == b'"' || b == b'\\' || b < 0x20 {
            return Some(i);
        }
        i += 1;
    }
    None
}

/// Returns the index of the first StarRocks CSV separator byte (`\x1f` or
/// `\x1e`) in `bytes[from..]`.
#[cfg(all(target_arch = "aarch64", target_endian = "little"))]
#[inline]
pub(crate) fn first_match_csv(bytes: &[u8], from: usize) -> Option<usize> {
    use std::arch::aarch64::{
        vceqq_u8, vdupq_n_u8, vgetq_lane_u64, vld1q_u8, vmaxvq_u8, vorrq_u8, vreinterpretq_u64_u8,
    };

    let len = bytes.len();
    let ptr = bytes.as_ptr();
    let mut i = from;
    // SAFETY: Each loop iteration verifies `i + 16 <= len` before reading 16 bytes
    // with `vld1q_u8`, which permits unaligned loads on AArch64.
    unsafe {
        let v_sep = vdupq_n_u8(CSV_COLUMN_SEP);
        let v_row = vdupq_n_u8(CSV_ROW_DELIM);
        while i + 16 <= len {
            let v = vld1q_u8(ptr.add(i));
            let m = vorrq_u8(vceqq_u8(v, v_sep), vceqq_u8(v, v_row));
            if vmaxvq_u8(m) != 0 {
                let lo = vgetq_lane_u64::<0>(vreinterpretq_u64_u8(m));
                if lo != 0 {
                    return Some(i + (lo.trailing_zeros() as usize >> 3));
                }
                let hi = vgetq_lane_u64::<1>(vreinterpretq_u64_u8(m));
                return Some(i + 8 + (hi.trailing_zeros() as usize >> 3));
            }
            i += 16;
        }
    }
    first_match_csv_scalar(bytes, i)
}

/// Returns the index of the first StarRocks CSV separator byte (`\x1f` or
/// `\x1e`) in `bytes[from..]`.
#[cfg(target_arch = "x86_64")]
#[inline]
pub(crate) fn first_match_csv(bytes: &[u8], from: usize) -> Option<usize> {
    use std::arch::x86_64::{
        __m128i, _mm_cmpeq_epi8, _mm_loadu_si128, _mm_movemask_epi8, _mm_or_si128, _mm_set1_epi8,
    };

    let len = bytes.len();
    let ptr = bytes.as_ptr();
    let mut i = from;
    // SAFETY: SSE2 is guaranteed on x86_64, and each iteration checks `i + 16 <= len`
    // before issuing an unaligned 16-byte load.
    unsafe {
        let v_sep = _mm_set1_epi8(CSV_COLUMN_SEP as i8);
        let v_row = _mm_set1_epi8(CSV_ROW_DELIM as i8);
        while i + 16 <= len {
            let v = _mm_loadu_si128(ptr.add(i) as *const __m128i);
            let m = _mm_or_si128(_mm_cmpeq_epi8(v, v_sep), _mm_cmpeq_epi8(v, v_row));
            let mask = _mm_movemask_epi8(m);
            if mask != 0 {
                return Some(i + mask.trailing_zeros() as usize);
            }
            i += 16;
        }
    }
    first_match_csv_scalar(bytes, i)
}

/// Returns the index of the first StarRocks CSV separator byte (`\x1f` or
/// `\x1e`) in `bytes[from..]`.
#[cfg(not(any(
    all(target_arch = "aarch64", target_endian = "little"),
    target_arch = "x86_64"
)))]
#[inline]
pub(crate) fn first_match_csv(bytes: &[u8], from: usize) -> Option<usize> {
    first_match_csv_scalar(bytes, from)
}

/// Returns the index of the first byte in `bytes[from..]` that must be escaped
/// in a JSON string (`"`, `\\`, or `< 0x20`).
#[cfg(all(target_arch = "aarch64", target_endian = "little"))]
#[inline]
pub(crate) fn first_match_json(bytes: &[u8], from: usize) -> Option<usize> {
    use std::arch::aarch64::{
        vceqq_u8, vcltq_u8, vdupq_n_u8, vgetq_lane_u64, vld1q_u8, vmaxvq_u8, vorrq_u8,
        vreinterpretq_u64_u8,
    };

    let len = bytes.len();
    let ptr = bytes.as_ptr();
    let mut i = from;
    // SAFETY: Each loop iteration verifies `i + 16 <= len` before reading 16 bytes
    // with `vld1q_u8`, which permits unaligned loads on AArch64.
    unsafe {
        let v_q = vdupq_n_u8(b'"');
        let v_bs = vdupq_n_u8(b'\\');
        let v_ctl = vdupq_n_u8(0x20);
        while i + 16 <= len {
            let v = vld1q_u8(ptr.add(i));
            let m = vorrq_u8(
                vorrq_u8(vceqq_u8(v, v_q), vceqq_u8(v, v_bs)),
                vcltq_u8(v, v_ctl),
            );
            if vmaxvq_u8(m) != 0 {
                let lo = vgetq_lane_u64::<0>(vreinterpretq_u64_u8(m));
                if lo != 0 {
                    return Some(i + (lo.trailing_zeros() as usize >> 3));
                }
                let hi = vgetq_lane_u64::<1>(vreinterpretq_u64_u8(m));
                return Some(i + 8 + (hi.trailing_zeros() as usize >> 3));
            }
            i += 16;
        }
    }
    first_match_json_scalar(bytes, i)
}

/// Returns the index of the first byte in `bytes[from..]` that must be escaped
/// in a JSON string (`"`, `\\`, or `< 0x20`).
#[cfg(target_arch = "x86_64")]
#[inline]
pub(crate) fn first_match_json(bytes: &[u8], from: usize) -> Option<usize> {
    use std::arch::x86_64::{
        __m128i, _mm_cmpeq_epi8, _mm_loadu_si128, _mm_max_epu8, _mm_movemask_epi8, _mm_or_si128,
        _mm_set1_epi8,
    };

    let len = bytes.len();
    let ptr = bytes.as_ptr();
    let mut i = from;
    // SAFETY: SSE2 is guaranteed on x86_64, and each iteration checks `i + 16 <= len`
    // before issuing an unaligned 16-byte load.
    unsafe {
        let v_q = _mm_set1_epi8(b'"' as i8);
        let v_bs = _mm_set1_epi8(b'\\' as i8);
        let v_ctl = _mm_set1_epi8(0x1f);
        while i + 16 <= len {
            let v = _mm_loadu_si128(ptr.add(i) as *const __m128i);
            // Unsigned byte < 0x20 iff max_epu8(v, 0x1f) == 0x1f.
            let is_ctl = _mm_cmpeq_epi8(_mm_max_epu8(v, v_ctl), v_ctl);
            let m = _mm_or_si128(
                _mm_or_si128(_mm_cmpeq_epi8(v, v_q), _mm_cmpeq_epi8(v, v_bs)),
                is_ctl,
            );
            let mask = _mm_movemask_epi8(m);
            if mask != 0 {
                return Some(i + mask.trailing_zeros() as usize);
            }
            i += 16;
        }
    }
    first_match_json_scalar(bytes, i)
}

/// Returns the index of the first byte in `bytes[from..]` that must be escaped
/// in a JSON string (`"`, `\\`, or `< 0x20`).
#[cfg(not(any(
    all(target_arch = "aarch64", target_endian = "little"),
    target_arch = "x86_64"
)))]
#[inline]
pub(crate) fn first_match_json(bytes: &[u8], from: usize) -> Option<usize> {
    first_match_json_scalar(bytes, from)
}
