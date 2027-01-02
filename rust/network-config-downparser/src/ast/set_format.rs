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

//! Set-style hierarchical command AST front-end (Juniper Junos `set`,
//! `deactivate`, `activate`, `delete`; VyOS `set`, `delete`).
//!
//! Each operation keeps its own leaf because the Junos pack orders commands by
//! `line_span.start_line`. A synthetic prefix can share the same path, but its
//! span starts at the first descendant command.

use super::{
    AstParseError, ConfigNode, LineSpan, NodeBudget, SyntaxFamily, root_span_for_lines,
    split_normalized_lines,
};
use std::collections::{BTreeMap, HashMap};

struct SetTrieNode {
    path: Vec<String>,
    tag: String,
    attrs: BTreeMap<String, String>,
    line_span: LineSpan,
    raw: String,
    non_leaf_index: HashMap<String, usize>,
    children: Vec<SetTrieNode>,
}

impl SetTrieNode {
    fn into_config_node(self) -> ConfigNode {
        ConfigNode {
            path: self.path,
            tag: self.tag,
            attrs: self.attrs,
            line_span: self.line_span,
            children: self
                .children
                .into_iter()
                .map(SetTrieNode::into_config_node)
                .collect(),
            raw: self.raw,
        }
    }
}

pub(super) fn parse(
    normalized: &str,
    budget: &mut NodeBudget,
) -> Result<ConfigNode, AstParseError> {
    let lines = split_normalized_lines(normalized);
    let mut root = SetTrieNode {
        path: Vec::new(),
        tag: "root".to_string(),
        attrs: BTreeMap::new(),
        line_span: root_span_for_lines(&lines),
        raw: String::new(),
        non_leaf_index: HashMap::new(),
        children: Vec::new(),
    };

    for (idx, raw_line) in lines.iter().enumerate() {
        let trimmed = raw_line.trim();
        let line_no = u32::try_from(idx + 1).unwrap_or(u32::MAX);

        if trimmed.is_empty()
            || trimmed.starts_with('#')
            || trimmed.starts_with("//")
            || trimmed.starts_with('!')
        {
            continue;
        }

        let (op, rest) = split_op(trimmed).ok_or_else(|| {
            AstParseError::MalformedSyntax(
                SyntaxFamily::Set,
                line_no,
                "expected set, delete, activate, or deactivate directive",
            )
        })?;

        let tokens = tokenize_args(rest, line_no)?;
        if tokens.is_empty() {
            return Err(AstParseError::MalformedSyntax(
                SyntaxFamily::Set,
                line_no,
                format!("'{op}' directive has no configuration path"),
            ));
        }

        budget.check_depth(tokens.len(), line_no)?;
        insert_command(&mut root, &tokens, op, raw_line, line_no, budget)?;
    }

    Ok(root.into_config_node())
}

fn split_op(trimmed: &str) -> Option<(&'static str, &str)> {
    for (prefix, op) in [
        ("set ", "set"),
        ("deactivate ", "deactivate"),
        ("activate ", "activate"),
        ("delete ", "delete"),
    ] {
        if let Some(rest) = trimmed.strip_prefix(prefix) {
            return Some((op, rest));
        }
    }
    None
}

fn tokenize_args(input: &str, line_no: u32) -> Result<Vec<String>, AstParseError> {
    let mut tokens = Vec::new();
    let mut current = String::new();
    let mut in_quote: Option<char> = None;
    let mut escaped = false;
    let mut saw_token = false;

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
            continue;
        }

        if ch == '"' || ch == '\'' {
            in_quote = Some(ch);
            saw_token = true;
            continue;
        }

        if ch.is_whitespace() {
            if saw_token {
                tokens.push(std::mem::take(&mut current));
                saw_token = false;
            }
            continue;
        }

        current.push(ch);
        saw_token = true;
    }

    if let Some(q) = in_quote {
        return Err(AstParseError::MalformedSyntax(
            SyntaxFamily::Set,
            line_no,
            format!("unclosed quoted token ({q})"),
        ));
    }

    if saw_token {
        tokens.push(current);
    }

    Ok(tokens)
}

fn insert_command(
    node: &mut SetTrieNode,
    tokens: &[String],
    op: &str,
    raw_line: &str,
    line_no: u32,
    budget: &mut NodeBudget,
) -> Result<(), AstParseError> {
    let Some((head, tail)) = tokens.split_first() else {
        return Ok(());
    };

    if tail.is_empty() {
        budget.alloc_node()?;
        let parent_bytes: usize = node.path.iter().map(String::len).sum();
        budget.reserve_path_and_segment(parent_bytes, head.len())?;
        budget.reserve_bytes(
            head.len()
                .saturating_add(raw_line.len())
                .saturating_add(op.len())
                .saturating_add(2),
        )?;
        let mut path = node.path.clone();
        path.push(head.clone());
        let mut attrs = BTreeMap::new();
        attrs.insert("op".to_string(), op.to_string());
        node.children.push(SetTrieNode {
            path,
            tag: head.clone(),
            attrs,
            line_span: LineSpan {
                start_line: line_no,
                end_line: line_no,
            },
            raw: raw_line.to_string(),
            non_leaf_index: HashMap::new(),
            children: Vec::new(),
        });
        return Ok(());
    }

    let child_idx = match node.non_leaf_index.get(head).copied() {
        Some(pos) => {
            expand_span(&mut node.children[pos].line_span, line_no);
            pos
        }
        None => {
            budget.alloc_node()?;
            let parent_bytes: usize = node.path.iter().map(String::len).sum();
            budget.reserve_path_and_segment(parent_bytes, head.len())?;
            budget.reserve_bytes(head.len())?;
            let mut path = node.path.clone();
            path.push(head.clone());
            let pos = node.children.len();
            node.children.push(SetTrieNode {
                path,
                tag: head.clone(),
                attrs: BTreeMap::new(),
                line_span: LineSpan {
                    start_line: line_no,
                    end_line: line_no,
                },
                raw: String::new(),
                non_leaf_index: HashMap::new(),
                children: Vec::new(),
            });
            node.non_leaf_index.insert(head.clone(), pos);
            pos
        }
    };

    insert_command(
        &mut node.children[child_idx],
        tail,
        op,
        raw_line,
        line_no,
        budget,
    )
}

fn expand_span(span: &mut LineSpan, line_no: u32) {
    if line_no < span.start_line {
        span.start_line = line_no;
    }
    if line_no > span.end_line {
        span.end_line = line_no;
    }
}
