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

//! Stage-1 universal syntax front-ends emitting a canonical `ConfigNode` AST.
//! Supports 5 syntax families (`indent`, `brace`, `set`, `xml`, `json_ietf`)
//! with bounded payload size, nesting depth, and node counts.

mod brace;
mod indent;
mod json_ietf;
mod set_format;
mod xml;

use crate::normalize::sha256_hex;
use serde::{Deserialize, Serialize};
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::fmt::{self, Display, Formatter};
use std::str::FromStr;

/// Parser version written onto AST outputs.
pub const AST_PARSER_VERSION: &str = "config_ast_v1";

/// Default maximum config payload size accepted by AST parsers (8 MiB).
pub const DEFAULT_AST_MAX_BYTES: usize = 8 * 1024 * 1024;
/// Default maximum AST nesting depth.
pub const DEFAULT_AST_MAX_DEPTH: usize = 64;
/// Default maximum total AST nodes emitted per document.
pub const DEFAULT_AST_MAX_NODES: usize = 250_000;

/// Universal configuration syntax families handled by Stage-1 front-ends.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SyntaxFamily {
    Indent,
    Brace,
    Set,
    Xml,
    JsonIetf,
}

impl SyntaxFamily {
    /// Canonical snake_case identifier for this syntax family.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Indent => "indent",
            Self::Brace => "brace",
            Self::Set => "set",
            Self::Xml => "xml",
            Self::JsonIetf => "json_ietf",
        }
    }
}

impl Display for SyntaxFamily {
    fn fmt(&self, f: &mut Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl FromStr for SyntaxFamily {
    type Err = AstParseError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s.trim().to_ascii_lowercase().as_str() {
            "indent" => Ok(Self::Indent),
            "brace" => Ok(Self::Brace),
            "set" => Ok(Self::Set),
            "xml" => Ok(Self::Xml),
            "json_ietf" => Ok(Self::JsonIetf),
            _ => Err(AstParseError::UnsupportedSyntaxFamily(s.to_string())),
        }
    }
}

/// 1-indexed inclusive line span in the source configuration.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct LineSpan {
    pub start_line: u32,
    pub end_line: u32,
}

/// Canonical AST node emitted by all Stage-1 syntax front-ends.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConfigNode {
    pub path: Vec<String>,
    pub tag: String,
    pub attrs: BTreeMap<String, String>,
    pub line_span: LineSpan,
    pub children: Vec<ConfigNode>,
    pub raw: String,
}

/// Resource bounds enforced by Stage-1 AST parsing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct AstParseLimits {
    pub max_bytes: usize,
    pub max_depth: usize,
    pub max_nodes: usize,
}

impl Default for AstParseLimits {
    fn default() -> Self {
        Self {
            max_bytes: DEFAULT_AST_MAX_BYTES,
            max_depth: DEFAULT_AST_MAX_DEPTH,
            max_nodes: DEFAULT_AST_MAX_NODES,
        }
    }
}

/// Complete Stage-1 AST parse output.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AstParseOutput {
    pub parser_version: String,
    pub syntax_family: SyntaxFamily,
    pub content_hash: String,
    pub node_count: usize,
    pub root: ConfigNode,
}

/// Error returned when Stage-1 AST parsing fails or exceeds resource bounds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AstParseError(AstParseErrorKind);

/// Detailed classification for `AstParseError`.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum AstParseErrorKind {
    UnsupportedSyntaxFamily(String),
    PayloadTooLarge {
        actual_bytes: usize,
        max_bytes: usize,
    },
    MaxDepthExceeded {
        max_depth: usize,
        line: u32,
    },
    MaxNodesExceeded {
        max_nodes: usize,
    },
    MemoryBudgetExceeded {
        actual_bytes: usize,
        max_bytes: usize,
    },
    MalformedSyntax {
        syntax: SyntaxFamily,
        line: u32,
        message: String,
    },
}

impl AstParseError {
    /// Classification for callers branching on failure mode.
    #[must_use]
    pub const fn kind(&self) -> &AstParseErrorKind {
        &self.0
    }

    #[allow(non_snake_case)]
    #[must_use]
    pub fn UnsupportedSyntaxFamily(family: String) -> Self {
        Self(AstParseErrorKind::UnsupportedSyntaxFamily(family))
    }

    #[allow(non_snake_case)]
    #[must_use]
    pub const fn PayloadTooLarge(actual_bytes: usize, max_bytes: usize) -> Self {
        Self(AstParseErrorKind::PayloadTooLarge {
            actual_bytes,
            max_bytes,
        })
    }

    #[allow(non_snake_case)]
    #[must_use]
    pub const fn MaxDepthExceeded(max_depth: usize, line: u32) -> Self {
        Self(AstParseErrorKind::MaxDepthExceeded { max_depth, line })
    }

    #[allow(non_snake_case)]
    #[must_use]
    pub const fn MaxNodesExceeded(max_nodes: usize) -> Self {
        Self(AstParseErrorKind::MaxNodesExceeded { max_nodes })
    }

    #[allow(non_snake_case)]
    #[must_use]
    pub const fn MemoryBudgetExceeded(actual_bytes: usize, max_bytes: usize) -> Self {
        Self(AstParseErrorKind::MemoryBudgetExceeded {
            actual_bytes,
            max_bytes,
        })
    }

    #[allow(non_snake_case)]
    #[must_use]
    pub fn MalformedSyntax(syntax: SyntaxFamily, line: u32, message: impl Into<String>) -> Self {
        Self(AstParseErrorKind::MalformedSyntax {
            syntax,
            line,
            message: message.into(),
        })
    }
}

impl Display for AstParseError {
    fn fmt(&self, f: &mut Formatter<'_>) -> fmt::Result {
        match &self.0 {
            AstParseErrorKind::UnsupportedSyntaxFamily(fam) => {
                write!(f, "unsupported syntax family: {fam}")
            }
            AstParseErrorKind::PayloadTooLarge {
                actual_bytes,
                max_bytes,
            } => write!(
                f,
                "payload too large: {actual_bytes} bytes exceeds limit of {max_bytes} bytes"
            ),
            AstParseErrorKind::MaxDepthExceeded { max_depth, line } => {
                write!(f, "maximum AST depth {max_depth} exceeded at line {line}")
            }
            AstParseErrorKind::MaxNodesExceeded { max_nodes } => {
                write!(f, "maximum AST node limit {max_nodes} exceeded")
            }
            AstParseErrorKind::MemoryBudgetExceeded {
                actual_bytes,
                max_bytes,
            } => write!(
                f,
                "AST memory budget exceeded: {actual_bytes} bytes exceeds limit of {max_bytes} bytes"
            ),
            AstParseErrorKind::MalformedSyntax {
                syntax,
                line,
                message,
            } => write!(f, "malformed {syntax} syntax at line {line}: {message}"),
        }
    }
}

impl std::error::Error for AstParseError {}

/// Parse a configuration body into a canonical `ConfigNode` AST using default limits.
pub fn parse_to_ast(
    body: &str,
    syntax_family: SyntaxFamily,
) -> Result<AstParseOutput, AstParseError> {
    parse_to_ast_with_limits(body, syntax_family, AstParseLimits::default())
}

/// Parse a configuration body into a canonical `ConfigNode` AST enforcing `limits`.
pub fn parse_to_ast_with_limits(
    body: &str,
    syntax_family: SyntaxFamily,
    limits: AstParseLimits,
) -> Result<AstParseOutput, AstParseError> {
    if body.len() > limits.max_bytes {
        return Err(AstParseError::PayloadTooLarge(body.len(), limits.max_bytes));
    }

    let normalized = normalize_newlines(body);
    let content_hash = sha256_hex(&normalized);
    let mut budget = NodeBudget::new(limits);
    budget.alloc_node()?;

    let root = match syntax_family {
        SyntaxFamily::Indent => indent::parse(&normalized, &mut budget)?,
        SyntaxFamily::Brace => brace::parse(&normalized, &mut budget)?,
        SyntaxFamily::Set => set_format::parse(&normalized, &mut budget)?,
        SyntaxFamily::Xml => xml::parse(&normalized, &mut budget)?,
        SyntaxFamily::JsonIetf => json_ietf::parse(body, &mut budget)?,
    };

    let node_count = count_nodes(&root);
    Ok(AstParseOutput {
        parser_version: AST_PARSER_VERSION.to_string(),
        syntax_family,
        content_hash,
        node_count,
        root,
    })
}

pub(super) fn normalize_newlines(body: &str) -> Cow<'_, str> {
    if body.contains('\r') {
        Cow::Owned(body.replace("\r\n", "\n").replace('\r', "\n"))
    } else {
        Cow::Borrowed(body)
    }
}

pub(super) fn split_normalized_lines(normalized: &str) -> Vec<&str> {
    if normalized.is_empty() {
        return Vec::new();
    }
    let mut lines: Vec<&str> = normalized.split('\n').collect();
    if normalized.ends_with('\n') && lines.last() == Some(&"") {
        lines.pop();
    }
    lines
}

pub(super) struct NodeBudget {
    count: usize,
    alloc_bytes: usize,
    max_alloc_bytes: usize,
    limits: AstParseLimits,
}

impl NodeBudget {
    pub(super) const fn new(limits: AstParseLimits) -> Self {
        Self {
            count: 0,
            alloc_bytes: 0,
            max_alloc_bytes: limits.max_bytes.saturating_mul(4),
            limits,
        }
    }

    pub(super) fn alloc_node(&mut self) -> Result<(), AstParseError> {
        if self.count >= self.limits.max_nodes {
            return Err(AstParseError::MaxNodesExceeded(self.limits.max_nodes));
        }
        self.count += 1;
        Ok(())
    }

    pub(super) fn reserve_bytes(&mut self, bytes: usize) -> Result<(), AstParseError> {
        let next = self.alloc_bytes.saturating_add(bytes);
        if next > self.max_alloc_bytes {
            return Err(AstParseError::MemoryBudgetExceeded(
                next,
                self.max_alloc_bytes,
            ));
        }
        self.alloc_bytes = next;
        Ok(())
    }

    pub(super) fn reserve_path_and_segment(
        &mut self,
        parent_bytes: usize,
        segment_bytes: usize,
    ) -> Result<(), AstParseError> {
        self.reserve_bytes(parent_bytes.saturating_add(segment_bytes))
    }

    pub(super) fn reserve_attrs(
        &mut self,
        attrs: &BTreeMap<String, String>,
    ) -> Result<(), AstParseError> {
        let total: usize = attrs
            .iter()
            .map(|(k, v)| k.len().saturating_add(v.len()))
            .sum();
        self.reserve_bytes(total)
    }

    pub(super) const fn check_depth(&self, depth: usize, line: u32) -> Result<(), AstParseError> {
        if depth > self.limits.max_depth {
            return Err(AstParseError::MaxDepthExceeded(self.limits.max_depth, line));
        }
        Ok(())
    }
}

pub(super) struct LineIndex {
    line_starts: Vec<usize>,
}

impl LineIndex {
    pub(super) fn new(src: &str) -> Self {
        let bytes = src.as_bytes();
        let mut line_starts = vec![0usize];
        let mut i = 0usize;
        while i < bytes.len() {
            if bytes[i] == b'\r' {
                if bytes.get(i + 1) == Some(&b'\n') {
                    i += 2;
                } else {
                    i += 1;
                }
                line_starts.push(i);
            } else if bytes[i] == b'\n' {
                i += 1;
                line_starts.push(i);
            } else {
                i += 1;
            }
        }
        Self { line_starts }
    }

    pub(super) fn line_at(&self, byte_offset: usize) -> u32 {
        let idx = self
            .line_starts
            .partition_point(|&start| start <= byte_offset);
        u32::try_from(idx.max(1)).unwrap_or(u32::MAX)
    }

    pub(super) fn span_for_bytes(&self, start_byte: usize, end_exclusive: usize) -> LineSpan {
        let start_line = self.line_at(start_byte);
        let end_byte = end_exclusive.saturating_sub(1).max(start_byte);
        let end_line = self.line_at(end_byte).max(start_line);
        LineSpan {
            start_line,
            end_line,
        }
    }
}

pub(super) fn root_span_for_lines(lines: &[&str]) -> LineSpan {
    let end = u32::try_from(lines.len().max(1)).unwrap_or(u32::MAX);
    LineSpan {
        start_line: 1,
        end_line: end,
    }
}

fn count_nodes(node: &ConfigNode) -> usize {
    1 + node.children.iter().map(count_nodes).sum::<usize>()
}
