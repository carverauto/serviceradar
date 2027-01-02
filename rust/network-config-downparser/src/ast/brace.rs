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

//! Brace-and-block AST front-end covering `{ ... }` syntaxes (Juniper Junos
//! brace, VyOS brace, F5 TMSH) and FortiOS `config ... / edit ... / next / end`
//! keyword blocks outside quotes and comments.

use super::{
    AstParseError, ConfigNode, LineIndex, LineSpan, NodeBudget, SyntaxFamily, root_span_for_lines,
    split_normalized_lines,
};
use std::collections::BTreeMap;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum FrameKind {
    Curly,
    FortiConfig,
    FortiEdit,
}

struct OpenFrame {
    kind: FrameKind,
    start_byte: usize,
    start_line: u32,
    node: ConfigNode,
}

enum Token {
    Open(usize, String),
    Close(usize),
    Stmt(usize, usize, String),
}

struct BraceBuilder<'a> {
    src: &'a str,
    line_index: &'a LineIndex,
    budget: &'a mut NodeBudget,
    root: ConfigNode,
    stack: Vec<OpenFrame>,
}

pub(super) fn parse(
    normalized: &str,
    budget: &mut NodeBudget,
) -> Result<ConfigNode, AstParseError> {
    let lines = split_normalized_lines(normalized);
    let line_index = LineIndex::new(normalized);
    let tokens = tokenize(normalized, &line_index)?;
    let mut b = BraceBuilder {
        src: normalized,
        line_index: &line_index,
        budget,
        root: ConfigNode {
            path: Vec::new(),
            tag: "root".to_string(),
            attrs: BTreeMap::new(),
            line_span: root_span_for_lines(&lines),
            children: Vec::new(),
            raw: String::new(),
        },
        stack: Vec::new(),
    };

    for tok in tokens {
        match tok {
            Token::Open(start_byte, header) => {
                let label = match header.trim() {
                    "" => "block",
                    s => s,
                };
                let (tag, attrs) = classify_block_header(label);
                b.push_frame(FrameKind::Curly, start_byte, tag, label.to_string(), attrs)?;
            }
            Token::Close(end_byte) => b.pop_expected_frame(FrameKind::Curly, end_byte)?,
            Token::Stmt(start_byte, end_byte, text) => {
                b.handle_statement(text.trim(), start_byte, end_byte)?;
            }
        }
    }

    if let Some(unclosed) = b.stack.last() {
        let desc = match unclosed.kind {
            FrameKind::Curly => "unclosed '{' block",
            FrameKind::FortiConfig => "unclosed FortiOS 'config' block (missing 'end')",
            FrameKind::FortiEdit => "unclosed FortiOS 'edit' block (missing 'next')",
        };
        return Err(AstParseError::MalformedSyntax(
            SyntaxFamily::Brace,
            unclosed.start_line,
            desc,
        ));
    }
    Ok(b.root)
}

impl<'a> BraceBuilder<'a> {
    fn reserve_node(
        &mut self,
        line_no: u32,
        segment_len: usize,
        extra_bytes: usize,
        attrs: &BTreeMap<String, String>,
    ) -> Result<(), AstParseError> {
        let path_bytes: usize = self
            .stack
            .iter()
            .filter_map(|f| f.node.path.last())
            .map(String::len)
            .sum();
        self.budget.check_depth(self.stack.len() + 1, line_no)?;
        self.budget.alloc_node()?;
        self.budget
            .reserve_path_and_segment(path_bytes, segment_len)?;
        self.budget.reserve_bytes(extra_bytes)?;
        self.budget.reserve_attrs(attrs)
    }

    fn current_path(&self) -> Vec<String> {
        self.stack
            .iter()
            .filter_map(|f| f.node.path.last().cloned())
            .collect()
    }

    fn attach_node(&mut self, node: ConfigNode) {
        if let Some(parent) = self.stack.last_mut() {
            parent.node.children.push(node);
        } else {
            self.root.children.push(node);
        }
    }

    fn push_frame(
        &mut self,
        kind: FrameKind,
        start_byte: usize,
        tag: String,
        segment: String,
        attrs: BTreeMap<String, String>,
    ) -> Result<(), AstParseError> {
        let line_no = self.line_index.line_at(start_byte);
        self.reserve_node(line_no, segment.len(), tag.len(), &attrs)?;
        let mut path = self.current_path();
        path.push(segment);
        let node = ConfigNode {
            path,
            tag,
            attrs,
            line_span: LineSpan {
                start_line: line_no,
                end_line: line_no,
            },
            children: Vec::new(),
            raw: String::new(),
        };
        self.stack.push(OpenFrame {
            kind,
            start_byte,
            start_line: line_no,
            node,
        });
        Ok(())
    }

    fn pop_expected_frame(
        &mut self,
        expected: FrameKind,
        end_byte: usize,
    ) -> Result<(), AstParseError> {
        let end_line = self.line_index.line_at(end_byte.saturating_sub(1));
        if self.stack.last().map(|f| f.kind) == Some(expected) {
            let mut frame = self.stack.pop().expect("frame checked");
            let raw_slice = self.src[frame.start_byte..end_byte].trim();
            self.budget.reserve_bytes(raw_slice.len())?;
            frame.node.line_span = self.line_index.span_for_bytes(frame.start_byte, end_byte);
            frame.node.raw = raw_slice.to_string();
            self.attach_node(frame.node);
            return Ok(());
        }
        let msg = match expected {
            FrameKind::Curly => "unexpected closing '}'",
            FrameKind::FortiEdit => "unexpected 'next' without matching 'edit'",
            FrameKind::FortiConfig => "unexpected 'end' without matching 'config'",
        };
        Err(AstParseError::MalformedSyntax(
            SyntaxFamily::Brace,
            end_line,
            msg,
        ))
    }

    fn handle_statement(
        &mut self,
        stmt: &str,
        start_byte: usize,
        end_byte: usize,
    ) -> Result<(), AstParseError> {
        if stmt.is_empty() {
            return Ok(());
        }
        let (head, rest) = split_head_rest(stmt);
        match head.to_ascii_lowercase().as_str() {
            "config" if !rest.is_empty() => {
                let attrs = BTreeMap::from([("section".to_string(), rest.to_string())]);
                return self.push_frame(
                    FrameKind::FortiConfig,
                    start_byte,
                    "config".to_string(),
                    format!("config {rest}"),
                    attrs,
                );
            }
            "edit" if !rest.is_empty() => {
                let key = unquote(rest);
                let attrs = BTreeMap::from([("key".to_string(), key.clone())]);
                return self.push_frame(
                    FrameKind::FortiEdit,
                    start_byte,
                    "edit".to_string(),
                    format!("edit {key}"),
                    attrs,
                );
            }
            "next" if rest.is_empty() => {
                return self.pop_expected_frame(FrameKind::FortiEdit, end_byte);
            }
            "end" if rest.is_empty() => {
                return self.pop_expected_frame(FrameKind::FortiConfig, end_byte);
            }
            _ => {}
        }

        let start_line = self.line_index.line_at(start_byte);
        let (tag, attrs) = classify_leaf_statement(stmt);
        let raw_slice = self.src[start_byte..end_byte].trim();
        self.reserve_node(
            start_line,
            stmt.len(),
            tag.len().saturating_add(raw_slice.len()),
            &attrs,
        )?;
        let mut path = self.current_path();
        path.push(stmt.to_string());
        self.attach_node(ConfigNode {
            path,
            tag,
            attrs,
            line_span: self.line_index.span_for_bytes(start_byte, end_byte),
            children: Vec::new(),
            raw: raw_slice.to_string(),
        });
        Ok(())
    }
}

fn tokenize(src: &str, line_index: &LineIndex) -> Result<Vec<Token>, AstParseError> {
    let mut tokens = Vec::new();
    let mut current = String::new();
    let mut start_byte: Option<usize> = None;
    let mut last_non_ws_end = 0usize;
    let mut in_quote: Option<char> = None;
    let (mut escaped, mut in_block_comment, mut in_line_comment) = (false, false, false);
    let bytes = src.as_bytes();
    let mut i = 0usize;

    while i < bytes.len() {
        let ch = src[i..].chars().next().expect("valid char boundary");
        let ch_len = ch.len_utf8();

        if in_line_comment {
            if ch == '\n' {
                in_line_comment = false;
                flush_statement(&mut tokens, &mut current, &mut start_byte, last_non_ws_end);
            }
            i += ch_len;
            continue;
        }
        if in_block_comment {
            if ch == '*' && bytes.get(i + 1) == Some(&b'/') {
                in_block_comment = false;
                if !current.is_empty() && !current.ends_with(char::is_whitespace) {
                    current.push(' ');
                }
                i += 2;
            } else {
                i += ch_len;
            }
            continue;
        }
        if let Some(quote) = in_quote {
            start_byte.get_or_insert(i);
            current.push(ch);
            last_non_ws_end = i + ch_len;
            if escaped {
                escaped = false;
            } else if ch == '\\' {
                escaped = true;
            } else if ch == quote {
                in_quote = None;
            }
            i += ch_len;
            continue;
        }
        if ch == '"' || ch == '\'' {
            start_byte.get_or_insert(i);
            in_quote = Some(ch);
            current.push(ch);
            last_non_ws_end = i + ch_len;
        } else if ch == '#' || (ch == '/' && bytes.get(i + 1) == Some(&b'/')) {
            in_line_comment = true;
            if ch == '/' {
                i += 2;
                continue;
            }
        } else if ch == '/' && bytes.get(i + 1) == Some(&b'*') {
            in_block_comment = true;
            i += 2;
            continue;
        } else if ch == '{' {
            let sb = start_byte.take().unwrap_or(i);
            tokens.push(Token::Open(sb, std::mem::take(&mut current)));
            last_non_ws_end = i + ch_len;
        } else if ch == '}' {
            flush_statement(&mut tokens, &mut current, &mut start_byte, last_non_ws_end);
            tokens.push(Token::Close(i + ch_len));
            last_non_ws_end = i + ch_len;
        } else if ch == ';' || ch == '\n' {
            let end = if ch == ';' {
                i + ch_len
            } else {
                last_non_ws_end
            };
            flush_statement(&mut tokens, &mut current, &mut start_byte, end);
            if ch == ';' {
                last_non_ws_end = i + ch_len;
            }
        } else {
            if !ch.is_whitespace() {
                start_byte.get_or_insert(i);
                last_non_ws_end = i + ch_len;
            }
            if start_byte.is_some() {
                current.push(ch);
            }
        }
        i += ch_len;
    }

    if let Some(ch) = in_quote {
        return Err(AstParseError::MalformedSyntax(
            SyntaxFamily::Brace,
            line_index.line_at(src.len().saturating_sub(1)),
            format!("unclosed quoted string ({ch})"),
        ));
    }
    if in_block_comment {
        return Err(AstParseError::MalformedSyntax(
            SyntaxFamily::Brace,
            line_index.line_at(src.len().saturating_sub(1)),
            "unclosed block comment '/*'",
        ));
    }
    flush_statement(&mut tokens, &mut current, &mut start_byte, last_non_ws_end);
    Ok(tokens)
}

fn flush_statement(
    tokens: &mut Vec<Token>,
    current: &mut String,
    start_byte: &mut Option<usize>,
    end_byte: usize,
) {
    let text = std::mem::take(current);
    if let Some(sb) = start_byte.take()
        && !text.trim().is_empty()
    {
        tokens.push(Token::Stmt(sb, end_byte.max(sb), text));
    }
}

fn split_head_rest(s: &str) -> (&str, &str) {
    let trimmed = s.trim();
    trimmed
        .split_once(char::is_whitespace)
        .map_or((trimmed, ""), |(h, r)| (h, r.trim()))
}

fn unquote(s: &str) -> String {
    let t = s.trim();
    if t.len() >= 2
        && ((t.starts_with('"') && t.ends_with('"')) || (t.starts_with('\'') && t.ends_with('\'')))
    {
        t[1..t.len() - 1].to_string()
    } else {
        t.to_string()
    }
}

fn classify_block_header(header: &str) -> (String, BTreeMap<String, String>) {
    let (head, rest) = split_head_rest(header);
    let mut attrs = BTreeMap::new();
    let tag = match head {
        "" => "block".to_string(),
        h => h.to_ascii_lowercase(),
    };
    if !rest.is_empty() {
        attrs.insert("name".to_string(), unquote(rest));
    }
    (tag, attrs)
}

fn classify_leaf_statement(stmt: &str) -> (String, BTreeMap<String, String>) {
    let (head, rest) = split_head_rest(stmt);
    let mut attrs = BTreeMap::new();
    let tag = match head {
        "" => "statement".to_string(),
        h => h.to_ascii_lowercase(),
    };
    if !rest.is_empty() {
        if tag == "set" || tag == "unset" {
            let (k, v) = split_head_rest(rest);
            attrs.insert("key".to_string(), k.to_string());
            if !v.is_empty() {
                attrs.insert("value".to_string(), v.to_string());
                if tag == "set"
                    && let Ok(encoded) = serde_json::to_string(&tokenize_quoted_values(v))
                {
                    attrs.insert("values_json".to_string(), encoded);
                }
            }
        } else {
            attrs.insert("value".to_string(), rest.to_string());
        }
    }
    (tag, attrs)
}

fn tokenize_quoted_values(input: &str) -> Vec<String> {
    let (mut tokens, mut current) = (Vec::new(), String::new());
    let (mut in_quote, mut escaped, mut saw_token) = (None, false, false);
    for ch in input.chars() {
        if let Some(q) = in_quote {
            if escaped {
                current.push(ch);
                escaped = false;
            } else if ch == '\\' && q == '"' {
                escaped = true;
            } else if ch == q {
                in_quote = None;
            } else {
                current.push(ch);
            }
        } else if ch == '"' || ch == '\'' {
            in_quote = Some(ch);
            saw_token = true;
        } else if ch.is_whitespace() {
            if saw_token {
                tokens.push(std::mem::take(&mut current));
                saw_token = false;
            }
        } else {
            current.push(ch);
            saw_token = true;
        }
    }
    if saw_token {
        tokens.push(current);
    }
    tokens
}
