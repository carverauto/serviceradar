/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

//! Byte-offset-preserving recursive-descent JSON_IETF AST front-end
//! (OpenConfig / IETF YANG gNMI JSON_IETF). Preserves document key order,
//! accurate `line_span` via `LineIndex`, and verbatim `raw` JSON slices.

use super::{AstParseError, ConfigNode, LineIndex, LineSpan, NodeBudget, SyntaxFamily};
use std::collections::BTreeMap;

pub(super) fn parse(src: &str, budget: &mut NodeBudget) -> Result<ConfigNode, AstParseError> {
    let line_index = LineIndex::new(src);

    if src.trim().is_empty() {
        let end_line = if src.is_empty() {
            1
        } else {
            line_index.line_at(src.len().saturating_sub(1))
        };
        return Ok(ConfigNode {
            path: Vec::new(),
            tag: "root".to_string(),
            attrs: BTreeMap::new(),
            line_span: LineSpan {
                start_line: 1,
                end_line,
            },
            children: Vec::new(),
            raw: String::new(),
        });
    }

    let mut parser = JsonParser {
        src,
        bytes: src.as_bytes(),
        pos: 0,
        line_index: &line_index,
        budget,
    };

    parser.skip_ws();
    let root = parser.parse_value("root", Vec::new(), 0, None)?;
    parser.skip_ws();

    if parser.pos < parser.bytes.len() {
        return Err(parser.malformed("unexpected trailing characters after JSON document"));
    }

    Ok(root)
}

struct JsonParser<'a> {
    src: &'a str,
    bytes: &'a [u8],
    pos: usize,
    line_index: &'a LineIndex,
    budget: &'a mut NodeBudget,
}

impl<'a> JsonParser<'a> {
    fn current_line(&self) -> u32 {
        self.line_index.line_at(self.pos)
    }

    fn malformed(&self, msg: impl Into<String>) -> AstParseError {
        AstParseError::MalformedSyntax(SyntaxFamily::JsonIetf, self.current_line(), msg)
    }

    fn skip_ws(&mut self) {
        while let Some(&b) = self.bytes.get(self.pos) {
            if matches!(b, b' ' | b'\t' | b'\n' | b'\r') {
                self.pos += 1;
            } else {
                break;
            }
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn parse_value(
        &mut self,
        tag: &str,
        path: Vec<String>,
        depth: usize,
        span_start_override: Option<usize>,
    ) -> Result<ConfigNode, AstParseError> {
        self.skip_ws();
        self.budget.check_depth(depth, self.current_line())?;

        let val_start = self.pos;
        let byte = self
            .peek()
            .ok_or_else(|| self.malformed("unexpected end of JSON input"))?;

        let (attrs, children) = match byte {
            b'{' => {
                let kids = self.parse_object(&path, depth)?;
                (BTreeMap::new(), kids)
            }
            b'[' => {
                let kids = self.parse_array(&path, depth)?;
                (BTreeMap::new(), kids)
            }
            b'"' => {
                let s = self.parse_string()?;
                let mut attrs = BTreeMap::new();
                attrs.insert("value".to_string(), s);
                attrs.insert("value_type".to_string(), "string".to_string());
                (attrs, Vec::new())
            }
            b't' => {
                self.expect_literal(b"true")?;
                let mut attrs = BTreeMap::new();
                attrs.insert("value".to_string(), "true".to_string());
                attrs.insert("value_type".to_string(), "boolean".to_string());
                (attrs, Vec::new())
            }
            b'f' => {
                self.expect_literal(b"false")?;
                let mut attrs = BTreeMap::new();
                attrs.insert("value".to_string(), "false".to_string());
                attrs.insert("value_type".to_string(), "boolean".to_string());
                (attrs, Vec::new())
            }
            b'n' => {
                self.expect_literal(b"null")?;
                let mut attrs = BTreeMap::new();
                attrs.insert("value".to_string(), "null".to_string());
                attrs.insert("value_type".to_string(), "null".to_string());
                (attrs, Vec::new())
            }
            b'-' | b'0'..=b'9' => {
                let num = self.parse_number()?;
                let mut attrs = BTreeMap::new();
                attrs.insert("value".to_string(), num.to_string());
                attrs.insert("value_type".to_string(), "number".to_string());
                (attrs, Vec::new())
            }
            _ => return Err(self.malformed("unexpected token in JSON value")),
        };

        let val_end = self.pos;
        let span_start = span_start_override.unwrap_or(val_start);
        self.budget
            .reserve_bytes(tag.len().saturating_add(val_end - val_start))?;
        self.budget.reserve_attrs(&attrs)?;
        Ok(ConfigNode {
            path,
            tag: tag.to_string(),
            attrs,
            line_span: self.line_index.span_for_bytes(span_start, val_end),
            children,
            raw: self.src[val_start..val_end].to_string(),
        })
    }

    fn parse_object(
        &mut self,
        parent_path: &[String],
        depth: usize,
    ) -> Result<Vec<ConfigNode>, AstParseError> {
        self.pos += 1; // '{'
        self.skip_ws();
        let mut children = Vec::new();
        if self.peek() == Some(b'}') {
            self.pos += 1;
            return Ok(children);
        }

        loop {
            self.skip_ws();
            let key_start = self.pos;
            if self.peek() != Some(b'"') {
                return Err(self.malformed("expected string key in JSON object"));
            }
            let key = self.parse_string()?;
            self.skip_ws();
            if self.peek() != Some(b':') {
                return Err(self.malformed("expected ':' after JSON object key"));
            }
            self.pos += 1;

            self.budget.alloc_node()?;
            let parent_bytes: usize = parent_path.iter().map(String::len).sum();
            self.budget
                .reserve_path_and_segment(parent_bytes, key.len())?;
            let mut child_path = parent_path.to_vec();
            child_path.push(key.clone());
            let child = self.parse_value(&key, child_path, depth + 1, Some(key_start))?;
            children.push(child);

            self.skip_ws();
            match self.peek() {
                Some(b',') => {
                    self.pos += 1;
                }
                Some(b'}') => {
                    self.pos += 1;
                    break;
                }
                _ => return Err(self.malformed("expected ',' or '}' in JSON object")),
            }
        }
        Ok(children)
    }

    fn parse_array(
        &mut self,
        parent_path: &[String],
        depth: usize,
    ) -> Result<Vec<ConfigNode>, AstParseError> {
        self.pos += 1; // '['
        self.skip_ws();
        let mut children = Vec::new();
        if self.peek() == Some(b']') {
            self.pos += 1;
            return Ok(children);
        }

        let mut idx = 0usize;
        loop {
            self.skip_ws();
            self.budget.alloc_node()?;
            let seg = format!("[{idx}]");
            let parent_bytes: usize = parent_path.iter().map(String::len).sum();
            self.budget
                .reserve_path_and_segment(parent_bytes, seg.len())?;
            let mut child_path = parent_path.to_vec();
            child_path.push(seg);
            let child = self.parse_value("item", child_path, depth + 1, None)?;
            children.push(child);
            idx += 1;

            self.skip_ws();
            match self.peek() {
                Some(b',') => {
                    self.pos += 1;
                }
                Some(b']') => {
                    self.pos += 1;
                    break;
                }
                _ => return Err(self.malformed("expected ',' or ']' in JSON array")),
            }
        }
        Ok(children)
    }

    fn expect_literal(&mut self, expected: &[u8]) -> Result<(), AstParseError> {
        if self.bytes.get(self.pos..self.pos + expected.len()) == Some(expected) {
            self.pos += expected.len();
            Ok(())
        } else {
            Err(self.malformed("invalid JSON literal"))
        }
    }

    fn parse_number(&mut self) -> Result<&'a str, AstParseError> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.pos += 1;
        }
        match self.peek() {
            Some(b'0') => self.pos += 1,
            Some(b'1'..=b'9') => {
                while matches!(self.peek(), Some(b'0'..=b'9')) {
                    self.pos += 1;
                }
            }
            _ => return Err(self.malformed("invalid JSON number")),
        }
        if self.peek() == Some(b'.') {
            self.pos += 1;
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err(self.malformed("expected digits after decimal point"));
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.pos += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos += 1;
            }
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err(self.malformed("expected exponent digits"));
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
        }
        Ok(&self.src[start..self.pos])
    }

    fn parse_string(&mut self) -> Result<String, AstParseError> {
        self.pos += 1; // '"'
        let mut out = String::new();
        while self.pos < self.bytes.len() {
            let b = self.bytes[self.pos];
            if b == b'"' {
                self.pos += 1;
                return Ok(out);
            }
            if b < 0x20 {
                return Err(self.malformed("unescaped control character in JSON string"));
            }
            if b == b'\\' {
                self.pos += 1;
                let esc = self
                    .peek()
                    .ok_or_else(|| self.malformed("unterminated escape in JSON string"))?;
                self.pos += 1;
                match esc {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'b' => out.push('\u{0008}'),
                    b'f' => out.push('\u{000C}'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    b'u' => out.push(self.parse_unicode_escape()?),
                    _ => return Err(self.malformed("invalid JSON escape sequence")),
                }
                continue;
            }
            let ch = self.src[self.pos..]
                .chars()
                .next()
                .ok_or_else(|| self.malformed("invalid UTF-8 in JSON string"))?;
            out.push(ch);
            self.pos += ch.len_utf8();
        }
        Err(self.malformed("unterminated JSON string"))
    }

    fn parse_unicode_escape(&mut self) -> Result<char, AstParseError> {
        let code = self.read_hex4()?;
        if (0xD800..=0xDBFF).contains(&code) {
            if self.bytes.get(self.pos..self.pos + 2) != Some(b"\\u") {
                return Err(self.malformed("unpaired high UTF-16 surrogate in JSON string"));
            }
            self.pos += 2;
            let low = self.read_hex4()?;
            if !(0xDC00..=0xDFFF).contains(&low) {
                return Err(self.malformed("invalid low UTF-16 surrogate in JSON string"));
            }
            let cp = 0x10000 + ((u32::from(code) - 0xD800) << 10) + (u32::from(low) - 0xDC00);
            char::from_u32(cp).ok_or_else(|| self.malformed("invalid Unicode scalar"))
        } else if (0xDC00..=0xDFFF).contains(&code) {
            Err(self.malformed("unexpected low UTF-16 surrogate in JSON string"))
        } else {
            char::from_u32(u32::from(code)).ok_or_else(|| self.malformed("invalid Unicode scalar"))
        }
    }

    fn read_hex4(&mut self) -> Result<u16, AstParseError> {
        let slice = self
            .src
            .get(self.pos..self.pos + 4)
            .ok_or_else(|| self.malformed("truncated \\uXXXX escape"))?;
        let val = u16::from_str_radix(slice, 16)
            .map_err(|_| self.malformed("invalid hex digits in \\uXXXX escape"))?;
        self.pos += 4;
        Ok(val)
    }
}
