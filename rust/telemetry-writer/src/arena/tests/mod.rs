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

//! Regression tests for float formatting, the SIMD escape scanners, and the
//! bounded zstd decompressor.

mod cnpg_sink;
mod starrocks_sink;

use bytes::BytesMut;
use zstd::zstd_safe::{CCtx, CParameter};

use super::{ArenaError, CSV_NULL_LITERAL, ScratchArena, simd_scan, write_f64};

#[test]
fn integer_fields_match_decimal_display_at_digit_boundaries() {
    let mut out = BytesMut::new();
    for value in [0, 9, 10, 99, 100, 101, 9999, 10000, u64::MAX] {
        out.clear();
        super::write_u64(&mut out, value);
        assert_eq!(&out[..], value.to_string().as_bytes());
    }
}

#[test]
fn write_f64_round_trips_extreme_magnitudes() {
    let values = [
        0.0,
        -0.0,
        0.1,
        123.456,
        -2.5,
        1e-5,
        9.999_999e-6,
        1.5e-7,
        5e-324,
        f64::MIN_POSITIVE,
        -1e-300,
        1e15,
        1e16,
        9_007_199_254_740_993.0,
        1e64,
        -1e65,
        1e300,
        f64::MAX,
        f64::MIN,
    ];
    for v in values {
        for null in [CSV_NULL_LITERAL, b"null".as_slice()] {
            let mut buf = BytesMut::new();
            write_f64(&mut buf, v, null);
            assert_ne!(&buf[..], null, "{v:e} must not be written as NULL");
            let text = std::str::from_utf8(&buf).unwrap();
            let parsed: f64 = text.parse().unwrap();
            assert_eq!(
                parsed.to_bits(),
                v.to_bits(),
                "{text} does not round-trip {v:e}"
            );
            let json: f64 = serde_json::from_str(text).unwrap();
            assert_eq!(json, v, "{text} is not a JSON number equal to {v:e}");
        }
    }
    for v in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
        let mut buf = BytesMut::new();
        write_f64(&mut buf, v, CSV_NULL_LITERAL);
        assert_eq!(&buf[..], CSV_NULL_LITERAL);
    }
}

fn naive_first(bytes: &[u8], from: usize, pred: impl Fn(u8) -> bool) -> Option<usize> {
    (from..bytes.len()).find(|&i| pred(bytes[i]))
}

fn is_csv_sep(b: u8) -> bool {
    b == 0x1f || b == 0x1e
}

fn is_json_escape(b: u8) -> bool {
    b == b'"' || b == b'\\' || b < 0x20
}

const SCAN_LENGTHS: [usize; 16] = [
    0, 1, 7, 15, 16, 17, 31, 32, 33, 47, 48, 63, 64, 65, 100, 129,
];

#[test]
fn csv_scanner_matches_scalar_oracle_across_simd_widths() {
    for len in SCAN_LENGTHS {
        let clean = vec![b'a'; len];
        for from in [0, 1, 16, 17] {
            let from = from.min(len);
            assert_eq!(simd_scan::first_match_csv(&clean, from), None);
        }
        for pos in 0..len {
            for needle in [0x1fu8, 0x1e] {
                let mut bytes = clean.clone();
                bytes[pos] = needle;
                bytes
                    .iter_mut()
                    .take(pos)
                    .step_by(5)
                    .for_each(|b| *b = b'\\');
                for from in [0, 1, 15, 16, 17, 32, pos, pos + 1] {
                    let from = from.min(len);
                    assert_eq!(
                        simd_scan::first_match_csv(&bytes, from),
                        naive_first(&bytes, from, is_csv_sep),
                        "len {len} pos {pos} needle {needle:#x} from {from}"
                    );
                }
            }
        }
    }
}

#[test]
fn json_scanner_matches_scalar_oracle_across_simd_widths() {
    for len in SCAN_LENGTHS {
        let clean: Vec<u8> = (0..len).map(|i| b'A' + (i % 26) as u8).collect();
        assert_eq!(simd_scan::first_match_json(&clean, 0), None);
        for pos in 0..len {
            for needle in [b'"', b'\\', 0x00, 0x0a, 0x1f] {
                let mut bytes = clean.clone();
                bytes[pos] = needle;
                if pos > 3 {
                    bytes[pos - 3] = 0x7f;
                    bytes[pos - 2] = 0xc3;
                    bytes[pos - 1] = 0x20;
                }
                for from in [0, 1, 15, 16, 17, 32, pos, pos + 1] {
                    let from = from.min(len);
                    assert_eq!(
                        simd_scan::first_match_json(&bytes, from),
                        naive_first(&bytes, from, is_json_escape),
                        "len {len} pos {pos} needle {needle:#x} from {from}"
                    );
                }
            }
        }
    }
}

fn compress(payload: &[u8], content_size: bool) -> Vec<u8> {
    let mut cctx = CCtx::create();
    cctx.set_parameter(CParameter::ChecksumFlag(true)).unwrap();
    cctx.set_parameter(CParameter::ContentSizeFlag(content_size))
        .unwrap();
    let mut out = Vec::with_capacity(zstd::zstd_safe::compress_bound(payload.len()));
    cctx.compress2(&mut out, payload).unwrap();
    out
}

fn payload(len: usize) -> Vec<u8> {
    (0..len).map(|i| (i * 31 % 251) as u8).collect()
}

#[test]
fn zstd_accepts_exactly_the_limit_and_rejects_one_more() {
    const MAX: usize = 70_000;
    for content_size in [false, true] {
        for start_capacity in [None, Some(0), Some(16), Some(MAX - 1)] {
            let mut arena = ScratchArena::new(MAX);
            if let Some(cap) = start_capacity {
                arena.decompress_buf = Vec::with_capacity(cap);
            }
            let exact = payload(MAX);
            let out = arena
                .decompress_zstd(&compress(&exact, content_size))
                .unwrap_or_else(|e| {
                    panic!("exact-limit frame rejected ({content_size}, {start_capacity:?}): {e}")
                });
            assert_eq!(out, &exact[..]);
            assert!(arena.decompress_buf.capacity() <= MAX);

            let over = payload(MAX + 1);
            let err = arena
                .decompress_zstd(&compress(&over, content_size))
                .expect_err("limit + 1 must be rejected");
            assert!(matches!(
                err,
                ArenaError::DecompressLimitExceeded { limit: MAX }
            ));
            assert!(
                arena.decompress_buf.capacity() <= MAX,
                "buffer grew past the limit"
            );
        }
    }
}

#[test]
fn zstd_reports_truncated_frames() {
    let mut arena = ScratchArena::new(1 << 20);
    let frame = compress(&payload(5_000), false);
    let err = arena
        .decompress_zstd(&frame[..frame.len() - 3])
        .expect_err("truncated frame must fail");
    assert!(matches!(err, ArenaError::Zstd(_)), "{err:?}");
}
