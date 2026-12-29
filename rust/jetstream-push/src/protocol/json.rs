// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Zero-allocation RFC 8259 JSON scanner primitives for borrowed NATS payloads.

use std::borrow::Cow;

use super::ProtocolError;

const MAX_DEPTH: usize = 32;

pub(super) struct Scanner<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> Scanner<'a> {
    #[inline]
    pub(super) fn new(bytes: &'a [u8]) -> Self {
        Self { bytes, pos: 0 }
    }

    #[inline]
    pub(super) fn skip_ws(&mut self) {
        while let Some(&b) = self.bytes.get(self.pos) {
            if matches!(b, b' ' | b'\t' | b'\r' | b'\n') {
                self.pos += 1;
            } else {
                break;
            }
        }
    }

    #[inline]
    pub(super) fn is_eof(&self) -> bool {
        self.pos >= self.bytes.len()
    }

    #[inline]
    pub(super) fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    #[inline]
    pub(super) fn expect_byte(&mut self, expected: u8) -> Result<(), ProtocolError> {
        if self.peek() == Some(expected) {
            self.pos += 1;
            Ok(())
        } else {
            Err(ProtocolError::InvalidJson)
        }
    }

    #[inline]
    pub(super) fn consume_if(&mut self, expected: u8) -> bool {
        if self.peek() == Some(expected) {
            self.pos += 1;
            true
        } else {
            false
        }
    }

    /// Scans a JSON string literal, validating RFC 8259 escapes and UTF-8.
    /// Returns the raw inner slice (without surrounding quotes) and whether any
    /// escape sequence was encountered.
    pub(super) fn read_string_raw(&mut self) -> Result<(&'a str, bool), ProtocolError> {
        self.expect_byte(b'"')?;
        let start = self.pos;
        let mut has_escape = false;
        while let Some(&b) = self.bytes.get(self.pos) {
            match b {
                b'"' => {
                    let raw = &self.bytes[start..self.pos];
                    self.pos += 1;
                    let s = std::str::from_utf8(raw).map_err(|_| ProtocolError::InvalidUtf8)?;
                    return Ok((s, has_escape));
                }
                b'\\' => {
                    has_escape = true;
                    self.pos += 1;
                    self.skip_escape()?;
                }
                0x00..=0x1f => return Err(ProtocolError::InvalidJson),
                _ => self.pos += 1,
            }
        }
        Err(ProtocolError::InvalidJson)
    }

    /// Reads a JSON string, borrowing directly when unescaped and decoding on escapes.
    pub(super) fn read_string(&mut self) -> Result<Cow<'a, str>, ProtocolError> {
        let (raw, has_escape) = self.read_string_raw()?;
        Ok(decode_validated(raw, has_escape))
    }

    fn skip_escape(&mut self) -> Result<(), ProtocolError> {
        let Some(&esc) = self.bytes.get(self.pos) else {
            return Err(ProtocolError::InvalidJson);
        };
        self.pos += 1;
        match esc {
            b'"' | b'\\' | b'/' | b'b' | b'f' | b'n' | b'r' | b't' => Ok(()),
            b'u' => {
                let first = self.read_hex4()?;
                if (0xd800..=0xdbff).contains(&first) {
                    if self.bytes.get(self.pos..self.pos + 2) != Some(b"\\u") {
                        return Err(ProtocolError::InvalidJson);
                    }
                    self.pos += 2;
                    let low = self.read_hex4()?;
                    if !(0xdc00..=0xdfff).contains(&low) {
                        return Err(ProtocolError::InvalidJson);
                    }
                } else if (0xdc00..=0xdfff).contains(&first) {
                    return Err(ProtocolError::InvalidJson);
                }
                Ok(())
            }
            _ => Err(ProtocolError::InvalidJson),
        }
    }

    fn read_hex4(&mut self) -> Result<u16, ProtocolError> {
        let slice = self
            .bytes
            .get(self.pos..self.pos + 4)
            .ok_or(ProtocolError::InvalidJson)?;
        let mut val = 0u16;
        for &b in slice {
            let d = hex_digit(b).ok_or(ProtocolError::InvalidJson)?;
            val = (val << 4) | u16::from(d);
        }
        self.pos += 4;
        Ok(val)
    }

    pub(super) fn read_bool(&mut self) -> Result<bool, ProtocolError> {
        if self.consume_literal(b"true") {
            Ok(true)
        } else if self.consume_literal(b"false") {
            Ok(false)
        } else {
            Err(ProtocolError::InvalidJson)
        }
    }

    pub(super) fn consume_null(&mut self) -> bool {
        self.consume_literal(b"null")
    }

    fn consume_literal(&mut self, lit: &[u8]) -> bool {
        if self.bytes.get(self.pos..self.pos + lit.len()) == Some(lit) {
            self.pos += lit.len();
            true
        } else {
            false
        }
    }

    /// Reads an unsigned integer strictly per RFC 8259 (no sign, no leading zeros, no fraction).
    pub(super) fn read_u64(&mut self) -> Result<u64, ProtocolError> {
        let start = self.pos;
        let first = self.peek().ok_or(ProtocolError::InvalidJson)?;
        if !first.is_ascii_digit() {
            return Err(ProtocolError::InvalidJson);
        }
        if first == b'0' {
            self.pos += 1;
            if matches!(self.peek(), Some(b'0'..=b'9' | b'.' | b'e' | b'E')) {
                return Err(ProtocolError::InvalidJson);
            }
            return Ok(0);
        }
        let mut val = 0u64;
        while let Some(&b) = self.bytes.get(self.pos) {
            if b.is_ascii_digit() {
                val = val
                    .checked_mul(10)
                    .and_then(|v| v.checked_add(u64::from(b - b'0')))
                    .ok_or(ProtocolError::InvalidJson)?;
                self.pos += 1;
            } else if matches!(b, b'.' | b'e' | b'E') {
                return Err(ProtocolError::InvalidJson);
            } else {
                break;
            }
        }
        if self.pos == start {
            return Err(ProtocolError::InvalidJson);
        }
        Ok(val)
    }

    /// Validates and skips any RFC 8259 value with bounded recursion depth.
    pub(super) fn skip_value(&mut self, depth: usize) -> Result<(), ProtocolError> {
        if depth > MAX_DEPTH {
            return Err(ProtocolError::InvalidJson);
        }
        self.skip_ws();
        match self.peek().ok_or(ProtocolError::InvalidJson)? {
            b'"' => {
                let _ = self.read_string_raw()?;
                Ok(())
            }
            b'{' => {
                self.pos += 1;
                self.skip_ws();
                if self.consume_if(b'}') {
                    return Ok(());
                }
                loop {
                    self.skip_ws();
                    let _ = self.read_string_raw()?;
                    self.skip_ws();
                    self.expect_byte(b':')?;
                    self.skip_value(depth + 1)?;
                    self.skip_ws();
                    if self.consume_if(b',') {
                        continue;
                    }
                    self.expect_byte(b'}')?;
                    return Ok(());
                }
            }
            b'[' => {
                self.pos += 1;
                self.skip_ws();
                if self.consume_if(b']') {
                    return Ok(());
                }
                loop {
                    self.skip_value(depth + 1)?;
                    self.skip_ws();
                    if self.consume_if(b',') {
                        continue;
                    }
                    self.expect_byte(b']')?;
                    return Ok(());
                }
            }
            b't' => {
                if self.consume_literal(b"true") {
                    Ok(())
                } else {
                    Err(ProtocolError::InvalidJson)
                }
            }
            b'f' => {
                if self.consume_literal(b"false") {
                    Ok(())
                } else {
                    Err(ProtocolError::InvalidJson)
                }
            }
            b'n' => {
                if self.consume_literal(b"null") {
                    Ok(())
                } else {
                    Err(ProtocolError::InvalidJson)
                }
            }
            b'-' | b'0'..=b'9' => self.skip_number(),
            _ => Err(ProtocolError::InvalidJson),
        }
    }

    fn skip_number(&mut self) -> Result<(), ProtocolError> {
        self.consume_if(b'-');
        match self.peek().ok_or(ProtocolError::InvalidJson)? {
            b'0' => self.pos += 1,
            b'1'..=b'9' => {
                while matches!(self.peek(), Some(b'0'..=b'9')) {
                    self.pos += 1;
                }
            }
            _ => return Err(ProtocolError::InvalidJson),
        }
        if self.consume_if(b'.') {
            let start = self.pos;
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
            if self.pos == start {
                return Err(ProtocolError::InvalidJson);
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.pos += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos += 1;
            }
            let start = self.pos;
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
            if self.pos == start {
                return Err(ProtocolError::InvalidJson);
            }
        }
        Ok(())
    }

    /// Iterates key-value pairs of a JSON object, passing the raw key slice and
    /// escape flag without allocating.
    pub(super) fn read_object_raw(
        &mut self,
        mut on_field: impl FnMut(&'a str, bool, &mut Self) -> Result<(), ProtocolError>,
    ) -> Result<(), ProtocolError> {
        self.skip_ws();
        self.expect_byte(b'{')?;
        self.skip_ws();
        if self.consume_if(b'}') {
            return Ok(());
        }
        loop {
            self.skip_ws();
            let (key, has_escape) = self.read_string_raw()?;
            self.skip_ws();
            self.expect_byte(b':')?;
            self.skip_ws();
            on_field(key, has_escape, self)?;
            self.skip_ws();
            if self.consume_if(b',') {
                continue;
            }
            self.expect_byte(b'}')?;
            return Ok(());
        }
    }
}

#[inline]
pub(super) fn decode_validated(raw: &str, has_escape: bool) -> Cow<'_, str> {
    if has_escape {
        Cow::Owned(unescape_validated(raw))
    } else {
        Cow::Borrowed(raw)
    }
}

/// Compares a validated raw JSON string slice (without quotes) against expected
/// UTF-8 bytes without allocating, even when escape sequences are present.
#[inline]
pub(super) fn json_string_eq_bytes(raw: &str, has_escape: bool, expected: &[u8]) -> bool {
    if !has_escape {
        return raw.as_bytes() == expected;
    }
    json_escaped_eq_bytes(raw.as_bytes(), expected)
}

#[inline]
fn parse_hex4(slice: &[u8]) -> u16 {
    let mut val = 0u16;
    for &b in slice {
        val = (val << 4) | u16::from(hex_digit(b).expect("validated hex digit"));
    }
    val
}

/// Decodes a validated escape starting at `bytes[i]` (immediately after `\`).
/// Returns `(decoded_utf8_bytes, bytes_consumed_after_backslash)`.
#[inline]
fn decode_escape<'b>(bytes: &[u8], i: usize, ch_buf: &'b mut [u8; 4]) -> (&'b [u8], usize) {
    match bytes[i] {
        b'"' => (b"\"", 1),
        b'\\' => (b"\\", 1),
        b'/' => (b"/", 1),
        b'b' => (b"\x08", 1),
        b'f' => (b"\x0c", 1),
        b'n' => (b"\n", 1),
        b'r' => (b"\r", 1),
        b't' => (b"\t", 1),
        b'u' => {
            let first = parse_hex4(&bytes[i + 1..i + 5]);
            let (code, adv) = if (0xd800..=0xdbff).contains(&first) {
                let low = parse_hex4(&bytes[i + 7..i + 11]);
                let c = 0x10000 + ((u32::from(first) - 0xd800) << 10) + (u32::from(low) - 0xdc00);
                (c, 11)
            } else {
                (u32::from(first), 5)
            };
            let ch = char::from_u32(code).expect("validated Unicode scalar");
            (ch.encode_utf8(ch_buf).as_bytes(), adv)
        }
        _ => unreachable!("escape validated by read_string_raw"),
    }
}

fn json_escaped_eq_bytes(bytes: &[u8], expected: &[u8]) -> bool {
    let mut rem = expected;
    let mut chunk_start = 0usize;
    let mut i = 0usize;
    let mut ch_buf = [0u8; 4];
    while i < bytes.len() {
        if bytes[i] != b'\\' {
            i += 1;
            continue;
        }
        if chunk_start < i {
            let Some(rest) = rem.strip_prefix(&bytes[chunk_start..i]) else {
                return false;
            };
            rem = rest;
        }
        i += 1;
        let (decoded, adv) = decode_escape(bytes, i, &mut ch_buf);
        let Some(rest) = rem.strip_prefix(decoded) else {
            return false;
        };
        rem = rest;
        i += adv;
        chunk_start = i;
    }
    rem == &bytes[chunk_start..]
}

fn unescape_validated(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = String::with_capacity(raw.len());
    let mut chunk_start = 0usize;
    let mut i = 0usize;
    let mut ch_buf = [0u8; 4];
    while i < bytes.len() {
        if bytes[i] != b'\\' {
            i += 1;
            continue;
        }
        if chunk_start < i {
            out.push_str(&raw[chunk_start..i]);
        }
        i += 1;
        let (decoded, adv) = decode_escape(bytes, i, &mut ch_buf);
        out.push_str(std::str::from_utf8(decoded).expect("valid UTF-8 escape"));
        i += adv;
        chunk_start = i;
    }
    if chunk_start < bytes.len() {
        out.push_str(&raw[chunk_start..]);
    }
    out
}

#[inline]
pub(super) fn hex_digit(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// Escapes a string into JSON literal content (without surrounding quotes).
pub(super) fn write_json_escaped(buf: &mut bytes::BytesMut, s: &str) {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    for b in s.bytes() {
        match b {
            b'"' => buf.extend_from_slice(b"\\\""),
            b'\\' => buf.extend_from_slice(b"\\\\"),
            b'\n' => buf.extend_from_slice(b"\\n"),
            b'\r' => buf.extend_from_slice(b"\\r"),
            b'\t' => buf.extend_from_slice(b"\\t"),
            0x08 => buf.extend_from_slice(b"\\b"),
            0x0c => buf.extend_from_slice(b"\\f"),
            0x00..=0x1f => {
                buf.extend_from_slice(b"\\u00");
                buf.extend_from_slice(&[HEX[(b >> 4) as usize], HEX[(b & 0x0f) as usize]]);
            }
            _ => buf.extend_from_slice(&[b]),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::json_string_eq_bytes;

    #[test]
    fn json_string_eq_bytes_handles_all_escapes_and_surrogates() {
        assert!(json_string_eq_bytes("metrics", false, b"metrics"));
        assert!(!json_string_eq_bytes("metrics", false, b"other"));
        assert!(json_string_eq_bytes(r"met\u0072ics", true, b"metrics"));
        assert!(json_string_eq_bytes(
            r#"a\b\f\n\r\t\"\\\/b"#,
            true,
            b"a\x08\x0c\n\r\t\"\\/b"
        ));
        assert!(json_string_eq_bytes(
            r"x\uD83D\uDE00y",
            true,
            "x😀y".as_bytes()
        ));
        assert!(!json_string_eq_bytes(r"\u0065x", true, b"e"));
        assert!(!json_string_eq_bytes(r"\u0065", true, b"ex"));
    }
}
