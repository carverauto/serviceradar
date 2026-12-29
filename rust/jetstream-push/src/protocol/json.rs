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
        if has_escape {
            Ok(Cow::Owned(unescape_validated(raw)))
        } else {
            Ok(Cow::Borrowed(raw))
        }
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

    /// Iterates key-value pairs of a JSON object, passing the decoded key to `f`.
    pub(super) fn read_object(
        &mut self,
        mut on_field: impl FnMut(&str, &mut Self) -> Result<(), ProtocolError>,
    ) -> Result<(), ProtocolError> {
        self.skip_ws();
        self.expect_byte(b'{')?;
        self.skip_ws();
        if self.consume_if(b'}') {
            return Ok(());
        }
        loop {
            self.skip_ws();
            let key = self.read_string()?;
            self.skip_ws();
            self.expect_byte(b':')?;
            self.skip_ws();
            on_field(&key, self)?;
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
fn parse_hex4(slice: &[u8]) -> u16 {
    let mut val = 0u16;
    for &b in slice {
        val = (val << 4) | u16::from(hex_digit(b).expect("validated hex digit"));
    }
    val
}

fn unescape_validated(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = String::with_capacity(raw.len());
    let mut chunk_start = 0usize;
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] != b'\\' {
            i += 1;
            continue;
        }
        if chunk_start < i {
            out.push_str(&raw[chunk_start..i]);
        }
        i += 1;
        match bytes[i] {
            b'"' => out.push('"'),
            b'\\' => out.push('\\'),
            b'/' => out.push('/'),
            b'b' => out.push('\u{0008}'),
            b'f' => out.push('\u{000c}'),
            b'n' => out.push('\n'),
            b'r' => out.push('\r'),
            b't' => out.push('\t'),
            b'u' => {
                let first = parse_hex4(&bytes[i + 1..i + 5]);
                i += 4;
                if (0xd800..=0xdbff).contains(&first) {
                    let low = parse_hex4(&bytes[i + 3..i + 7]);
                    i += 6;
                    let code = 0x10000
                        + ((u32::from(first) - 0xd800) << 10)
                        + (u32::from(low) - 0xdc00);
                    out.push(char::from_u32(code).expect("validated surrogate pair"));
                } else {
                    out.push(char::from_u32(u32::from(first)).expect("validated BMP scalar"));
                }
            }
            _ => unreachable!("escape validated by read_string_raw"),
        }
        i += 1;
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
