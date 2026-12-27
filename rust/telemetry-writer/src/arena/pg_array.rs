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

//! Allocation-free decoding of a JSON array of strings straight into a
//! PostgreSQL binary one-dimensional `text[]` field.

use bytes::BytesMut;

use super::row_error::FieldFault;

const PG_TEXT_OID: i32 = 25;

/// Writes the length-prefixed binary `text[]` field for `json` (a JSON array
/// whose elements are strings or `null`). A top-level JSON `null` becomes SQL
/// `NULL`; an empty array becomes the zero-dimension empty array.
pub(super) fn put_json_text_array(buf: &mut BytesMut, json: &[u8]) -> Result<(), FieldFault> {
    let mut p = Parser { s: json, i: 0 };
    p.ws();
    if p.literal(b"null") {
        p.ws();
        if p.i != json.len() {
            return Err(FieldFault::InvalidJson);
        }
        buf.extend_from_slice(&(-1i32).to_be_bytes());
        return Ok(());
    }
    if !p.eat(b'[') {
        return Err(FieldFault::TypeMismatch);
    }
    let field_at = buf.len();
    buf.extend_from_slice(&[0u8; 4]);
    let ndim_at = buf.len();
    buf.extend_from_slice(&1i32.to_be_bytes());
    let flags_at = buf.len();
    buf.extend_from_slice(&0i32.to_be_bytes());
    buf.extend_from_slice(&PG_TEXT_OID.to_be_bytes());
    let dim_at = buf.len();
    buf.extend_from_slice(&0i32.to_be_bytes());
    buf.extend_from_slice(&1i32.to_be_bytes());

    let mut count: i32 = 0;
    let mut has_null = false;
    p.ws();
    if !p.eat(b']') {
        loop {
            p.ws();
            if p.literal(b"null") {
                buf.extend_from_slice(&(-1i32).to_be_bytes());
                has_null = true;
            } else if p.peek() == Some(b'"') {
                let len_at = buf.len();
                buf.extend_from_slice(&[0u8; 4]);
                p.string_into(buf)?;
                let len =
                    i32::try_from(buf.len() - len_at - 4).map_err(|_| FieldFault::OutOfRange)?;
                buf[len_at..len_at + 4].copy_from_slice(&len.to_be_bytes());
            } else {
                return Err(FieldFault::TypeMismatch);
            }
            count = count.checked_add(1).ok_or(FieldFault::OutOfRange)?;
            p.ws();
            if p.eat(b',') {
                continue;
            }
            if p.eat(b']') {
                break;
            }
            return Err(FieldFault::InvalidJson);
        }
    }
    p.ws();
    if p.i != json.len() {
        return Err(FieldFault::InvalidJson);
    }

    if count == 0 {
        buf.truncate(ndim_at);
        buf.extend_from_slice(&0i32.to_be_bytes());
        buf.extend_from_slice(&0i32.to_be_bytes());
        buf.extend_from_slice(&PG_TEXT_OID.to_be_bytes());
    } else {
        buf[flags_at..flags_at + 4].copy_from_slice(&i32::from(has_null).to_be_bytes());
        buf[dim_at..dim_at + 4].copy_from_slice(&count.to_be_bytes());
    }
    let total = i32::try_from(buf.len() - field_at - 4).map_err(|_| FieldFault::OutOfRange)?;
    buf[field_at..field_at + 4].copy_from_slice(&total.to_be_bytes());
    Ok(())
}

struct Parser<'a> {
    s: &'a [u8],
    i: usize,
}

impl Parser<'_> {
    fn peek(&self) -> Option<u8> {
        self.s.get(self.i).copied()
    }

    fn eat(&mut self, b: u8) -> bool {
        if self.peek() == Some(b) {
            self.i += 1;
            true
        } else {
            false
        }
    }

    fn literal(&mut self, lit: &[u8]) -> bool {
        if self.s[self.i..].starts_with(lit) {
            self.i += lit.len();
            true
        } else {
            false
        }
    }

    fn ws(&mut self) {
        while matches!(self.peek(), Some(b' ' | b'\t' | b'\n' | b'\r')) {
            self.i += 1;
        }
    }

    fn hex4(&mut self) -> Result<u32, FieldFault> {
        let digits = self
            .s
            .get(self.i..self.i + 4)
            .ok_or(FieldFault::InvalidJson)?;
        let mut v = 0u32;
        for &d in digits {
            v = (v << 4) | (d as char).to_digit(16).ok_or(FieldFault::InvalidJson)?;
        }
        self.i += 4;
        Ok(v)
    }

    fn string_into(&mut self, out: &mut BytesMut) -> Result<(), FieldFault> {
        self.i += 1;
        let mut start = self.i;
        loop {
            let b = self.peek().ok_or(FieldFault::InvalidJson)?;
            match b {
                b'"' => {
                    out.extend_from_slice(&self.s[start..self.i]);
                    self.i += 1;
                    return Ok(());
                }
                b'\\' => {
                    out.extend_from_slice(&self.s[start..self.i]);
                    self.i += 1;
                    let esc = self.peek().ok_or(FieldFault::InvalidJson)?;
                    self.i += 1;
                    let simple = match esc {
                        b'"' => Some(b'"'),
                        b'\\' => Some(b'\\'),
                        b'/' => Some(b'/'),
                        b'b' => Some(0x08),
                        b'f' => Some(0x0c),
                        b'n' => Some(b'\n'),
                        b'r' => Some(b'\r'),
                        b't' => Some(b'\t'),
                        b'u' => None,
                        _ => return Err(FieldFault::InvalidJson),
                    };
                    match simple {
                        Some(c) => out.extend_from_slice(&[c]),
                        None => self.unicode_escape_into(out)?,
                    }
                    start = self.i;
                }
                0x00..=0x1f => return Err(FieldFault::InvalidJson),
                _ => self.i += 1,
            }
        }
    }

    fn unicode_escape_into(&mut self, out: &mut BytesMut) -> Result<(), FieldFault> {
        let hi = self.hex4()?;
        let code = if (0xd800..0xdc00).contains(&hi) {
            if !self.literal(b"\\u") {
                return Err(FieldFault::InvalidJson);
            }
            let lo = self.hex4()?;
            if !(0xdc00..0xe000).contains(&lo) {
                return Err(FieldFault::InvalidJson);
            }
            0x10000 + ((hi - 0xd800) << 10) + (lo - 0xdc00)
        } else {
            hi
        };
        if code == 0 {
            return Err(FieldFault::NulInText);
        }
        let ch = char::from_u32(code).ok_or(FieldFault::InvalidJson)?;
        let mut utf8 = [0u8; 4];
        out.extend_from_slice(ch.encode_utf8(&mut utf8).as_bytes());
        Ok(())
    }
}
