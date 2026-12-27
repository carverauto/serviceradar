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

//! Stack formatting, IP/MAC parsing, JSON/canonical string escaping, and
//! pure-Rust Base64 encoding helpers.

use std::fmt::Write as _;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

use crate::transforms::MessageView;
use crate::transforms::ids::encode_hex_lower;

use super::StackStr;

/// Formats `"msg:<Nats-Msg-Id>"`, `"seq:<domain>:<stream>:<seq>"` (for leaf
/// sources with an external domain hash), or `"seq:<stream>:<seq>"` into stack
/// storage.
#[inline]
pub(crate) fn format_msg_identity<'a>(
    msg: &MessageView<'_>,
    out: &'a mut StackStr<256>,
) -> Option<&'a str> {
    use sha2::{Digest, Sha256};
    let mut render = |args: std::fmt::Arguments<'_>| {
        if out.write_fmt(args).is_err() {
            struct IdentityHash(Sha256);
            impl std::fmt::Write for IdentityHash {
                fn write_str(&mut self, text: &str) -> std::fmt::Result {
                    self.0.update(text.as_bytes());
                    Ok(())
                }
            }
            let mut hash = IdentityHash(Sha256::new());
            hash.write_fmt(args).unwrap();
            let digest = hash.0.finalize();
            out.clear();
            let mut hex = [0; 64];
            encode_hex_lower(&digest, &mut hex);
            write!(out, "sha256:{}", std::str::from_utf8(&hex).unwrap()).unwrap();
        }
    };
    if let Some(id) = msg.nats_msg_id_nonempty() {
        render(format_args!("msg:{id}"));
    } else if let Some(leaf) = msg.leaf_source
        && let Some(seq) = leaf.sequence
    {
        match leaf.domain {
            Some(domain) => render(format_args!("seq:{domain}:{}:{seq}", leaf.stream)),
            None => render(format_args!("seq:{}:{seq}", leaf.stream)),
        }
    } else if !msg.stream.is_empty() {
        render(format_args!("seq:{}:{}", msg.stream, msg.stream_seq));
    } else {
        return None;
    }
    Some(out.as_str())
}

/// Formats 4-byte IPv4 or 16-byte IPv6 address bytes into stack storage.
#[inline]
pub(crate) fn format_ip_bytes<'a>(
    bytes: &[u8],
    out: &'a mut StackStr<64>,
) -> Option<(IpAddr, &'a str)> {
    let addr = match bytes.len() {
        4 => {
            let ip = Ipv4Addr::new(bytes[0], bytes[1], bytes[2], bytes[3]);
            const OCTETS: [([u8; 4], u8); 256] = {
                let mut entries = [([0; 4], 0); 256];
                let mut i = 0;
                while i < 256 {
                    let n = i as u8;
                    let len = 1 + (n >= 10) as usize + (n >= 100) as usize;
                    let mut digits = [b'.'; 4];
                    digits[len - 1] = b'0' + n % 10;
                    if len >= 2 {
                        digits[len - 2] = b'0' + n / 10 % 10;
                    }
                    if len == 3 {
                        digits[0] = b'0' + n / 100;
                    }
                    entries[i] = (digits, len as u8 + 1);
                    i += 1;
                }
                entries
            };
            if out.len > 48 {
                return None;
            }
            for octet in ip.octets() {
                let (digits, len) = OCTETS[octet as usize];
                out.buf[out.len..out.len + 4].copy_from_slice(&digits);
                out.len += usize::from(len);
            }
            out.len -= 1;
            return Some((IpAddr::V4(ip), out.as_str()));
        }
        16 => {
            let mut octets = [0u8; 16];
            octets.copy_from_slice(bytes);
            IpAddr::V6(Ipv6Addr::from(octets))
        }
        _ => return None,
    };
    if write!(out, "{addr}").is_ok() {
        Some((addr, out.as_str()))
    } else {
        None
    }
}

/// Formats a 48-bit MAC stored in the low 6 bytes of `mac` as uppercase `XX:XX:XX:XX:XX:XX`.
#[inline]
pub(crate) fn format_mac_u64(mac: u64, out: &mut [u8; 17]) -> Option<&str> {
    if mac == 0 {
        return None;
    }
    const HEX_UPPER: &[u8; 16] = b"0123456789ABCDEF";
    let bytes = [
        ((mac >> 40) & 0xff) as u8,
        ((mac >> 32) & 0xff) as u8,
        ((mac >> 24) & 0xff) as u8,
        ((mac >> 16) & 0xff) as u8,
        ((mac >> 8) & 0xff) as u8,
        (mac & 0xff) as u8,
    ];
    let mut o = 0usize;
    for (i, b) in bytes.into_iter().enumerate() {
        if i > 0 {
            out[o] = b':';
            o += 1;
        }
        out[o] = HEX_UPPER[(b >> 4) as usize];
        out[o + 1] = HEX_UPPER[(b & 0x0f) as usize];
        o += 2;
    }
    // ASCII hex + colons is always valid UTF-8.
    Some(unsafe { std::str::from_utf8_unchecked(&out[..]) })
}

/// Extracts an IPv4 or IPv6 literal from a sender address string that may
/// carry a partition prefix, port, or IPv6 brackets (matches `LogRow.address/1`).
#[inline]
pub(crate) fn extract_ip_address(raw: &str) -> Option<(&str, IpAddr)> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Some((s, ip)) = try_parse_strict_ip(trimmed) {
        return Some((s, ip));
    }
    let unbracketed = strip_brackets_and_port(trimmed);
    if let Some((s, ip)) = try_parse_strict_ip(unbracketed) {
        return Some((s, ip));
    }
    if let Some((prefix, rest)) = trimmed.split_once(':') {
        if let Some((s, ip)) = try_parse_strict_ip(prefix) {
            return Some((s, ip));
        }
        if let Some((s, ip)) = try_parse_strict_ip(rest) {
            return Some((s, ip));
        }
        let rest_unb = strip_brackets_and_port(rest);
        if let Some((s, ip)) = try_parse_strict_ip(rest_unb) {
            return Some((s, ip));
        }
    }
    None
}

#[inline]
fn strip_brackets_and_port(s: &str) -> &str {
    if let Some(after_open) = s.strip_prefix('[')
        && let Some((inner, tail)) = after_open.split_once(']')
        && (tail.is_empty()
            || (tail.starts_with(':')
                && tail.len() > 1
                && tail[1..].bytes().all(|b| b.is_ascii_digit())))
    {
        return inner;
    }
    s
}

#[inline]
fn try_parse_strict_ip(s: &str) -> Option<(&str, IpAddr)> {
    if s.contains('%') {
        return None;
    }
    if let Ok(ip) = s.parse::<IpAddr>() {
        return Some((s, ip));
    }
    None
}

/// Returns `true` if `data` begins with `{` or `[` after ASCII whitespace.
#[inline]
pub(crate) fn looks_like_json(data: &[u8]) -> bool {
    data.iter()
        .copied()
        .find(|b| !b.is_ascii_whitespace())
        .is_some_and(|b| matches!(b, b'{' | b'['))
        && (data.first() != Some(&10)
            || sonic_rs::from_slice::<sonic_rs::LazyValue<'_>>(data).is_ok())
}

/// Writes a JSON-escaped string directly into a reusable `String`.
#[inline]
pub(crate) fn push_json_str(dst: &mut String, value: &str) {
    dst.push('"');
    let bytes = value.as_bytes();
    if !bytes.iter().any(|&b| b == b'"' || b == b'\\' || b < 0x20) {
        dst.push_str(value);
        dst.push('"');
        return;
    }
    let mut start = 0usize;
    let mut hex = [0u8; 2];
    for (i, &b) in bytes.iter().enumerate() {
        let esc = match b {
            b'"' => Some("\\\""),
            b'\\' => Some("\\\\"),
            0x08 => Some("\\b"),
            0x0c => Some("\\f"),
            b'\n' => Some("\\n"),
            b'\r' => Some("\\r"),
            b'\t' => Some("\\t"),
            0x00..=0x1f => {
                encode_hex_lower(&[b], &mut hex);
                if i > start {
                    dst.push_str(&value[start..i]);
                }
                dst.push_str("\\u00");
                dst.push(hex[0] as char);
                dst.push(hex[1] as char);
                start = i + 1;
                continue;
            }
            _ => None,
        };
        if let Some(rep) = esc {
            if i > start {
                dst.push_str(&value[start..i]);
            }
            dst.push_str(rep);
            start = i + 1;
        }
    }
    if start < bytes.len() {
        dst.push_str(&value[start..]);
    }
    dst.push('"');
}

/// Writes canonical-bytes-escaped string (escapes ONLY `\` and `"`).
#[inline]
pub(crate) fn push_canonical_str(dst: &mut Vec<u8>, value: &str) {
    dst.push(b'"');
    let bytes = value.as_bytes();
    if !bytes.iter().any(|&b| b == b'"' || b == b'\\') {
        dst.extend_from_slice(bytes);
        dst.push(b'"');
        return;
    }
    let mut start = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        if b == b'\\' || b == b'"' {
            if i > start {
                dst.extend_from_slice(&bytes[start..i]);
            }
            dst.push(b'\\');
            dst.push(b);
            start = i + 1;
        }
    }
    if start < bytes.len() {
        dst.extend_from_slice(&bytes[start..]);
    }
    dst.push(b'"');
}

const B64_TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

/// Pure-Rust standard Base64 encoder appending into `dst` (zero heap allocation).
pub(crate) fn push_base64_bytes(dst: &mut Vec<u8>, input: &[u8]) {
    let mut i = 0usize;
    while i + 3 <= input.len() {
        let n =
            ((input[i] as usize) << 16) | ((input[i + 1] as usize) << 8) | (input[i + 2] as usize);
        dst.push(B64_TABLE[(n >> 18) & 0x3f]);
        dst.push(B64_TABLE[(n >> 12) & 0x3f]);
        dst.push(B64_TABLE[(n >> 6) & 0x3f]);
        dst.push(B64_TABLE[n & 0x3f]);
        i += 3;
    }
    let rem = input.len() - i;
    if rem == 1 {
        let n = (input[i] as usize) << 16;
        dst.push(B64_TABLE[(n >> 18) & 0x3f]);
        dst.push(B64_TABLE[(n >> 12) & 0x3f]);
        dst.push(b'=');
        dst.push(b'=');
    } else if rem == 2 {
        let n = ((input[i] as usize) << 16) | ((input[i + 1] as usize) << 8);
        dst.push(B64_TABLE[(n >> 18) & 0x3f]);
        dst.push(B64_TABLE[(n >> 12) & 0x3f]);
        dst.push(B64_TABLE[(n >> 6) & 0x3f]);
        dst.push(b'=');
    }
}

#[inline]
pub(crate) fn push_base64_str(dst: &mut String, input: &[u8]) {
    // Base64 output is strictly ASCII.
    unsafe { push_base64_bytes(dst.as_mut_vec(), input) };
}
