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

//! Indentation-based CLI AST front-end (Cisco IOS/IOS-XE, NX-OS, IOS-XR,
//! Arista EOS, Aruba AOS-CX).

use super::{
    AstParseError, ConfigNode, LineSpan, NodeBudget, root_span_for_lines, split_normalized_lines,
};
use crate::strip_ignore_case;
use std::collections::BTreeMap;

struct OpenFrame {
    indent: usize,
    start_idx: usize,
    last_idx: usize,
    node: ConfigNode,
}

pub(super) fn parse(
    normalized: &str,
    budget: &mut NodeBudget,
) -> Result<ConfigNode, AstParseError> {
    let lines = split_normalized_lines(normalized);
    let mut root = ConfigNode {
        path: Vec::new(),
        tag: "root".to_string(),
        attrs: BTreeMap::new(),
        line_span: root_span_for_lines(&lines),
        children: Vec::new(),
        raw: String::new(),
    };

    let mut stack: Vec<OpenFrame> = Vec::new();
    let mut idx = 0usize;

    while idx < lines.len() {
        let raw_line = lines[idx];
        let trimmed = raw_line.trim();
        let line_no = u32::try_from(idx + 1).unwrap_or(u32::MAX);

        if trimmed.is_empty() {
            idx += 1;
            continue;
        }

        let indent = indent_width(raw_line);
        if trimmed == "!" || trimmed.starts_with('!') {
            // An unindented or lesser-indented '!' closes open indented blocks up to its indent.
            while let Some(top) = stack.last() {
                if top.indent > indent || (top.indent == indent && trimmed == "!") {
                    let frame = stack.pop().expect("top frame exists");
                    attach_frame(&mut root, &mut stack, budget, frame, &lines)?;
                } else {
                    break;
                }
            }
            idx += 1;
            continue;
        }

        while let Some(top) = stack.last() {
            if top.indent >= indent {
                let frame = stack.pop().expect("top frame exists");
                attach_frame(&mut root, &mut stack, budget, frame, &lines)?;
            } else {
                break;
            }
        }

        let depth = stack.len() + 1;
        budget.check_depth(depth, line_no)?;
        budget.alloc_node()?;

        if let Some((banner_type, delim, closed_on_header)) = parse_banner_header(trimmed) {
            let mut end_idx = idx;
            if !closed_on_header {
                let mut cursor = idx + 1;
                while cursor < lines.len() {
                    end_idx = cursor;
                    if banner_line_closes(lines[cursor], delim) {
                        break;
                    }
                    cursor += 1;
                }
            }

            let raw_len = joined_lines_len(&lines[idx..=end_idx]);
            budget.reserve_path_and_segment(current_path_bytes(&stack), trimmed.len())?;
            budget.reserve_bytes(
                "banner"
                    .len()
                    .saturating_add("banner_type".len())
                    .saturating_add(banner_type.len())
                    .saturating_add(raw_len),
            )?;
            let mut path = current_path(&stack);
            path.push(trimmed.to_string());
            let mut attrs = BTreeMap::new();
            attrs.insert("banner_type".to_string(), banner_type);
            let node = ConfigNode {
                path,
                tag: "banner".to_string(),
                attrs,
                line_span: LineSpan {
                    start_line: line_no,
                    end_line: u32::try_from(end_idx + 1).unwrap_or(u32::MAX),
                },
                children: Vec::new(),
                raw: lines[idx..=end_idx].join("\n"),
            };
            if let Some(parent) = stack.last_mut() {
                parent.last_idx = end_idx;
                parent.node.children.push(node);
            } else {
                root.children.push(node);
            }
            idx = end_idx + 1;
            continue;
        }

        let (tag, attrs) = classify_indent_line(trimmed);
        budget.reserve_path_and_segment(current_path_bytes(&stack), trimmed.len())?;
        budget.reserve_bytes(tag.len())?;
        budget.reserve_attrs(&attrs)?;
        let mut path = current_path(&stack);
        path.push(trimmed.to_string());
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

        stack.push(OpenFrame {
            indent,
            start_idx: idx,
            last_idx: idx,
            node,
        });
        idx += 1;
    }

    while let Some(frame) = stack.pop() {
        attach_frame(&mut root, &mut stack, budget, frame, &lines)?;
    }

    Ok(root)
}

fn attach_frame(
    root: &mut ConfigNode,
    stack: &mut [OpenFrame],
    budget: &mut NodeBudget,
    mut frame: OpenFrame,
    lines: &[&str],
) -> Result<(), AstParseError> {
    let slice = &lines[frame.start_idx..=frame.last_idx];
    budget.reserve_bytes(joined_lines_len(slice))?;
    frame.node.line_span.end_line = u32::try_from(frame.last_idx + 1).unwrap_or(u32::MAX);
    frame.node.raw = slice.join("\n");
    if let Some(parent) = stack.last_mut() {
        if frame.last_idx > parent.last_idx {
            parent.last_idx = frame.last_idx;
        }
        parent.node.children.push(frame.node);
    } else {
        root.children.push(frame.node);
    }
    Ok(())
}

fn current_path(stack: &[OpenFrame]) -> Vec<String> {
    stack
        .iter()
        .filter_map(|f| f.node.path.last().cloned())
        .collect()
}

fn current_path_bytes(stack: &[OpenFrame]) -> usize {
    stack
        .iter()
        .filter_map(|f| f.node.path.last())
        .map(String::len)
        .sum()
}

fn joined_lines_len(lines: &[&str]) -> usize {
    lines
        .iter()
        .map(|l| l.len())
        .sum::<usize>()
        .saturating_add(lines.len().saturating_sub(1))
}

fn indent_width(line: &str) -> usize {
    let mut width = 0usize;
    for b in line.bytes() {
        match b {
            b' ' => width += 1,
            b'\t' => width += 4,
            _ => break,
        }
    }
    width
}

fn classify_indent_line(trimmed: &str) -> (String, BTreeMap<String, String>) {
    let mut attrs = BTreeMap::new();
    let mut parts = trimmed.splitn(2, char::is_whitespace);
    let head = parts.next().unwrap_or("");
    let tag = if head.is_empty() {
        "statement".to_string()
    } else {
        head.to_ascii_lowercase()
    };
    if let Some(rest) = parts.next() {
        let rest_trimmed = rest.trim();
        if !rest_trimmed.is_empty() {
            attrs.insert("args".to_string(), rest_trimmed.to_string());
        }
    }
    (tag, attrs)
}

fn parse_banner_header(trimmed: &str) -> Option<(String, &str, bool)> {
    let rest = strip_ignore_case(trimmed, "banner ")?.trim_start();
    let (banner_type, after_type) = rest.split_once(char::is_whitespace)?;
    let delim_part = after_type.trim();
    if delim_part.is_empty() {
        return None;
    }

    if delim_part.starts_with("^C") || delim_part.starts_with("^c") {
        let after_caret = &delim_part[2..];
        let closed = after_caret.contains("^C")
            || after_caret.contains("^c")
            || after_caret.contains('\x03');
        return Some((banner_type.to_ascii_lowercase(), &delim_part[..2], closed));
    }

    let first_token = delim_part.split_whitespace().next().unwrap_or(delim_part);
    let delim = if first_token.eq_ignore_ascii_case("EOF") || first_token.chars().count() == 1 {
        first_token
    } else {
        let end = delim_part
            .char_indices()
            .nth(1)
            .map_or(delim_part.len(), |(i, _)| i);
        &delim_part[..end]
    };

    let tail = &delim_part[delim.len()..];
    let closed = !tail.is_empty() && banner_line_closes(tail, delim);
    Some((banner_type.to_ascii_lowercase(), delim, closed))
}

fn banner_line_closes(line: &str, delim: &str) -> bool {
    if delim.eq_ignore_ascii_case("^C") {
        line.contains("^C") || line.contains("^c") || line.contains('\x03')
    } else if delim.eq_ignore_ascii_case("EOF") {
        line.trim().eq_ignore_ascii_case("EOF")
    } else {
        line.contains(delim)
    }
}
