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

//! Zero-allocation deterministic RFC 9562 UUIDv7 identity and header helpers
//! (`Rows.key_id`, `OtlpAttributes.attributes_hash`, and OTel trace/span ID
//! validation).

use ring::digest::{Context as Sha256Context, SHA256, digest as sha256_digest};

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

/// Parsed `Nats-Stream-Source` header identifying a message sourced from a
/// JetStream leaf/upstream stream.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LeafSourceInfo<'a> {
    pub stream: &'a str,
    pub domain: Option<&'a str>,
    pub sequence: Option<u64>,
    pub raw: &'a str,
}

/// Formats 16 raw UUID bytes into lowercase hyphenated ASCII into `out`.
#[inline]
pub fn format_uuid_bytes_lower(bytes: &[u8; 16], out: &mut [u8; 36]) {
    let mut o = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        if i == 4 || i == 6 || i == 8 || i == 10 {
            out[o] = b'-';
            o += 1;
        }
        out[o] = HEX_LOWER[(b >> 4) as usize];
        out[o + 1] = HEX_LOWER[(b & 0x0f) as usize];
        o += 2;
    }
}

/// Encodes `src` into lowercase hex bytes in `dst` (`dst.len() == src.len() * 2`).
#[inline]
pub fn encode_hex_lower(src: &[u8], dst: &mut [u8]) {
    debug_assert_eq!(dst.len(), src.len() * 2);
    for (i, &b) in src.iter().enumerate() {
        dst[i * 2] = HEX_LOWER[(b >> 4) as usize];
        dst[i * 2 + 1] = HEX_LOWER[(b & 0x0f) as usize];
    }
}

/// Converts Unix microseconds to non-negative Unix milliseconds for RFC 9562
/// UUIDv7 timestamps (clamping negative timestamps to `0`).
#[inline]
pub const fn timestamp_ms_from_micros(us: i64) -> u64 {
    if us <= 0 { 0 } else { (us as u64) / 1_000 }
}

/// Deterministic RFC 9562 UUIDv7 (raw 16-byte form):
/// 48-bit big-endian `timestamp_ms` in bytes `0..6`, followed by the first
/// 10 bytes of SHA-256(`seed`) in bytes `6..16` with version nibble `7` and
/// RFC 9562 variant bits `10xx`.
#[inline]
pub fn deterministic_uuid_v7_bytes(timestamp_ms: u64, seed: &[u8]) -> [u8; 16] {
    let digest = sha256_digest(&SHA256, seed);
    let ts = timestamp_ms.to_be_bytes();
    let mut bytes = [0u8; 16];
    bytes[..6].copy_from_slice(&ts[2..8]);
    bytes[6..16].copy_from_slice(&digest.as_ref()[..10]);
    bytes[6] = (bytes[6] & 0x0f) | 0x70;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    bytes
}

/// Deterministic RFC 9562 UUIDv7 formatted as lowercase hyphenated ASCII into `out`.
#[inline]
pub fn deterministic_uuid_v7(timestamp_ms: u64, seed: &[u8], out: &mut [u8; 36]) {
    let bytes = deterministic_uuid_v7_bytes(timestamp_ms, seed);
    format_uuid_bytes_lower(&bytes, out);
}

/// Elixir `ServiceRadar.Analytics.StarRocks.Rows.key_id/1`:
/// lowercase hex SHA-256 of `"-"` for `None` and `"+<len>:<bytes>"` for `Some`.
pub fn length_prefixed_key_id(parts: &[Option<&[u8]>], out: &mut [u8; 64]) {
    encode_hex_lower(key_hasher(parts).finish().as_ref(), out);
}

pub(super) fn metric_row_id(timestamp_us: i64, parts: &[Option<&[u8]>], out: &mut [u8; 36]) {
    let mut hash = key_hasher(parts);
    hash.update(&timestamp_us.to_be_bytes());
    let digest = hash.finish();
    let ts = timestamp_ms_from_micros(timestamp_us).to_be_bytes();
    let mut bytes = [0u8; 16];
    bytes[..6].copy_from_slice(&ts[2..8]);
    bytes[6..16].copy_from_slice(&digest.as_ref()[..10]);
    bytes[6] = (bytes[6] & 0x0f) | 0x70;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    format_uuid_bytes_lower(&bytes, out);
}

fn key_hasher(parts: &[Option<&[u8]>]) -> Sha256Context {
    let mut hasher = Sha256Context::new(&SHA256);
    let mut len_buf = [0u8; 20];
    for part in parts {
        match part {
            None => hasher.update(b"-"),
            Some(bytes) => {
                hasher.update(b"+");
                let len_str = format_usize_decimal(bytes.len(), &mut len_buf);
                hasher.update(len_str);
                hasher.update(b":");
                hasher.update(bytes);
            }
        }
    }
    hasher
}

#[inline]
fn format_usize_decimal(mut n: usize, buf: &mut [u8; 20]) -> &[u8] {
    if n == 0 {
        buf[19] = b'0';
        return &buf[19..];
    }
    let mut pos = buf.len();
    while n > 0 {
        pos -= 1;
        buf[pos] = b'0' + (n % 10) as u8;
        n /= 10;
    }
    &buf[pos..]
}

/// Normalizes a 16-byte raw OTel `trace_id` into 32 lowercase hex bytes.
///
/// Returns `false` if `raw.len() != 16` or all bytes are zero.
#[inline]
pub fn otel_trace_id_hex(raw: &[u8], out: &mut [u8; 32]) -> bool {
    if raw.len() != 16 || raw.iter().all(|&b| b == 0) {
        return false;
    }
    encode_hex_lower(raw, out);
    true
}

/// Normalizes an 8-byte raw OTel `span_id` into 16 lowercase hex bytes.
///
/// Returns `false` if `raw.len() != 8` or all bytes are zero.
#[inline]
pub fn otel_span_id_hex(raw: &[u8], out: &mut [u8; 16]) -> bool {
    if raw.len() != 8 || raw.iter().all(|&b| b == 0) {
        return false;
    }
    encode_hex_lower(raw, out);
    true
}

/// Computes recipe-v2 `attributes_hash` matching Elixir
/// `ServiceRadar.EventWriter.OtlpAttributes.attributes_hash/3`:
/// lowercase hex MD5 of `canonical_attrs + "\n" + service_instance + "\n" + scope_name`.
pub fn otlp_attributes_hash_v2(
    canonical_attrs: &[u8],
    service_instance: &str,
    scope_name: &str,
    out: &mut [u8; 32],
) {
    let mut hasher = Md5::new();
    hasher.update(canonical_attrs);
    hasher.update(b"\n");
    hasher.update(service_instance.as_bytes());
    hasher.update(b"\n");
    hasher.update(scope_name.as_bytes());
    let digest = hasher.finalize();
    encode_hex_lower(&digest, out);
}

/// Extracts `LeafSourceInfo` from a message's `Nats-Stream-Source` header.
///
/// Accepts `"<stream>"`, `"<stream> <seq>"`, or NATS 2.12+ external-domain
/// `"<stream>:<domain_hash> <seq> ..."` (splitting off the `:<domain_hash>` suffix
/// into `stream`, while keeping the full header value in `raw`).
pub fn extract_leaf_source_header<'a>(
    headers: impl IntoIterator<Item = (&'a str, &'a str)>,
) -> Option<LeafSourceInfo<'a>> {
    for (key, value) in headers {
        if key.eq_ignore_ascii_case("nats-stream-source") {
            let trimmed = value.trim();
            if trimmed.is_empty() {
                return None;
            }
            let mut parts = trimmed.split_ascii_whitespace();
            let raw_stream = parts.next()?;
            let (stream, domain) = match raw_stream.split_once(':') {
                Some((name, dom)) => (name, (!dom.is_empty()).then_some(dom)),
                None => (raw_stream, None),
            };
            let sequence = parts.next().and_then(|s| s.parse::<u64>().ok());
            return Some(LeafSourceInfo {
                stream,
                domain,
                sequence,
                raw: trimmed,
            });
        }
    }
    None
}

/// Computes raw 16-byte RFC 1321 MD5 digest without heap allocation.
#[inline]
pub fn md5_digest(input: &[u8]) -> [u8; 16] {
    let mut hasher = Md5::new();
    hasher.update(input);
    hasher.finalize()
}

// ---------------------------------------------------------------------------
// Compact, pure-Rust RFC 1321 MD5 implementation (zero dependencies, zero alloc)
// ---------------------------------------------------------------------------

const MD5_S: [u32; 64] = [
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9,
    14, 20, 5, 9, 14, 20, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 6, 10, 15,
    21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
];

const MD5_K: [u32; 64] = [
    0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
    0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
    0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
    0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
    0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
    0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
    0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
    0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
];

/// Streaming RFC 1321 MD5 hasher using fixed stack storage.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Md5 {
    state: [u32; 4],
    count_bytes: u64,
    buf: [u8; 64],
    buf_len: usize,
}

impl Default for Md5 {
    fn default() -> Self {
        Self::new()
    }
}

impl Md5 {
    #[inline]
    pub const fn new() -> Self {
        Self {
            state: [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476],
            count_bytes: 0,
            buf: [0u8; 64],
            buf_len: 0,
        }
    }

    #[inline]
    pub fn update(&mut self, mut data: &[u8]) {
        self.count_bytes = self.count_bytes.wrapping_add(data.len() as u64);
        if self.buf_len > 0 {
            let take = (64 - self.buf_len).min(data.len());
            self.buf[self.buf_len..self.buf_len + take].copy_from_slice(&data[..take]);
            self.buf_len += take;
            data = &data[take..];
            if self.buf_len == 64 {
                let block = self.buf;
                self.compress(&block);
                self.buf_len = 0;
            }
        }
        while data.len() >= 64 {
            let block: &[u8; 64] = data[..64].try_into().unwrap();
            self.compress(block);
            data = &data[64..];
        }
        if !data.is_empty() {
            self.buf[..data.len()].copy_from_slice(data);
            self.buf_len = data.len();
        }
    }

    pub fn finalize(mut self) -> [u8; 16] {
        let bit_len = self.count_bytes.wrapping_mul(8);
        self.buf[self.buf_len] = 0x80;
        self.buf_len += 1;
        if self.buf_len > 56 {
            self.buf[self.buf_len..64].fill(0);
            let block = self.buf;
            self.compress(&block);
            self.buf_len = 0;
        }
        self.buf[self.buf_len..56].fill(0);
        self.buf[56..64].copy_from_slice(&bit_len.to_le_bytes());
        let block = self.buf;
        self.compress(&block);

        let mut out = [0u8; 16];
        for (i, word) in self.state.iter().enumerate() {
            out[i * 4..i * 4 + 4].copy_from_slice(&word.to_le_bytes());
        }
        out
    }

    fn compress(&mut self, block: &[u8; 64]) {
        let mut m = [0u32; 16];
        for (i, word) in m.iter_mut().enumerate() {
            let off = i * 4;
            *word =
                u32::from_le_bytes([block[off], block[off + 1], block[off + 2], block[off + 3]]);
        }
        let mut a = self.state[0];
        let mut b = self.state[1];
        let mut c = self.state[2];
        let mut d = self.state[3];
        macro_rules! rounds {
            ($($i:literal),*) => {
                $({
                    let (f, g) = match $i {
                        0..=15 => ((b & c) | ((!b) & d), $i),
                        16..=31 => ((d & b) | ((!d) & c), (5 * $i + 1) % 16),
                        32..=47 => (b ^ c ^ d, (3 * $i + 5) % 16),
                        _ => (c ^ (b | (!d)), (7 * $i) % 16),
                    };
                    let sum = a.wrapping_add(f).wrapping_add(MD5_K[$i]).wrapping_add(m[g]);
                    (a, b, c, d) = (d, b.wrapping_add(sum.rotate_left(MD5_S[$i])), b, c);
                })*
            };
        }
        rounds!(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15);
        rounds!(
            16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
        );
        rounds!(
            32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47
        );
        rounds!(
            48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63
        );
        self.state[0] = self.state[0].wrapping_add(a);
        self.state[1] = self.state[1].wrapping_add(b);
        self.state[2] = self.state[2].wrapping_add(c);
        self.state[3] = self.state[3].wrapping_add(d);
    }
}
