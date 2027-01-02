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

//! XML configuration AST front-end (Palo Alto PAN-OS XML, Juniper Junos XML)
//! using `quick-xml` with DOCTYPE/entity expansion rejection and exact
//! `line_span` / `raw` preservation.

use super::{
    AstParseError, ConfigNode, LineIndex, NodeBudget, SyntaxFamily, root_span_for_lines,
    split_normalized_lines,
};
use quick_xml::XmlVersion;
use quick_xml::events::{BytesStart, Event};
use quick_xml::reader::Reader;
use std::collections::BTreeMap;

struct OpenElement {
    start_byte: usize,
    node: ConfigNode,
    text_buf: String,
}

pub(super) fn parse(
    normalized: &str,
    budget: &mut NodeBudget,
) -> Result<ConfigNode, AstParseError> {
    let lines = split_normalized_lines(normalized);
    let line_index = LineIndex::new(normalized);
    let mut root = ConfigNode {
        path: Vec::new(),
        tag: "root".to_string(),
        attrs: BTreeMap::new(),
        line_span: root_span_for_lines(&lines),
        children: Vec::new(),
        raw: String::new(),
    };

    let mut reader = Reader::from_str(normalized);
    reader.config_mut().trim_text(false);

    let mut stack: Vec<OpenElement> = Vec::new();

    loop {
        let pos_before = usize::try_from(reader.buffer_position()).unwrap_or(normalized.len());
        let event = reader.read_event().map_err(|err| {
            let err_pos = usize::try_from(reader.error_position()).unwrap_or(pos_before);
            AstParseError::MalformedSyntax(
                SyntaxFamily::Xml,
                line_index.line_at(err_pos),
                err.to_string(),
            )
        })?;
        let pos_after = usize::try_from(reader.buffer_position()).unwrap_or(normalized.len());

        match event {
            Event::Eof => break,
            Event::DocType(_) => {
                return Err(AstParseError::MalformedSyntax(
                    SyntaxFamily::Xml,
                    line_index.line_at(pos_before),
                    "XML DOCTYPE declarations are rejected",
                ));
            }
            Event::GeneralRef(ref_ev) => {
                let ref_name: &str = ref_ev.as_ref();
                if let Some(ch) = decode_predefined_or_numeric_ref(ref_name) {
                    if let Some(top) = stack.last_mut() {
                        top.text_buf.push(ch);
                    }
                } else {
                    return Err(AstParseError::MalformedSyntax(
                        SyntaxFamily::Xml,
                        line_index.line_at(pos_before),
                        format!("XML entity reference '&{ref_name};' is rejected"),
                    ));
                }
            }
            Event::Start(start) => {
                let start_byte = find_tag_start(normalized, pos_before, pos_after);
                let line_no = line_index.line_at(start_byte);
                budget.check_depth(stack.len() + 1, line_no)?;
                budget.alloc_node()?;
                let node = build_node(&start, &stack, budget, &line_index, start_byte, pos_after)?;
                stack.push(OpenElement {
                    start_byte,
                    node,
                    text_buf: String::new(),
                });
            }
            Event::Empty(start) => {
                let start_byte = find_tag_start(normalized, pos_before, pos_after);
                let line_no = line_index.line_at(start_byte);
                budget.check_depth(stack.len() + 1, line_no)?;
                budget.alloc_node()?;
                let mut node =
                    build_node(&start, &stack, budget, &line_index, start_byte, pos_after)?;
                budget.reserve_bytes(pos_after - start_byte)?;
                node.raw = normalized[start_byte..pos_after].to_string();
                attach_node(&mut root, &mut stack, node);
            }
            Event::End(_) => {
                let Some(mut elem) = stack.pop() else {
                    return Err(AstParseError::MalformedSyntax(
                        SyntaxFamily::Xml,
                        line_index.line_at(pos_before),
                        "unexpected closing XML tag",
                    ));
                };
                let trimmed_text = elem.text_buf.trim();
                if !trimmed_text.is_empty() && elem.node.children.is_empty() {
                    budget.reserve_bytes("text".len().saturating_add(trimmed_text.len()))?;
                    elem.node
                        .attrs
                        .insert("text".to_string(), trimmed_text.to_string());
                }
                budget.reserve_bytes(pos_after - elem.start_byte)?;
                elem.node.line_span = line_index.span_for_bytes(elem.start_byte, pos_after);
                elem.node.raw = normalized[elem.start_byte..pos_after].to_string();
                attach_node(&mut root, &mut stack, elem.node);
            }
            Event::Text(text) => {
                let s: &str = text.as_ref();
                if let Some(top) = stack.last_mut() {
                    top.text_buf.push_str(s);
                } else if !s.trim().is_empty() {
                    return Err(AstParseError::MalformedSyntax(
                        SyntaxFamily::Xml,
                        line_index.line_at(pos_before),
                        "unexpected text outside root XML element",
                    ));
                }
            }
            Event::CData(cdata) => {
                let s: &str = cdata.as_ref();
                if let Some(top) = stack.last_mut() {
                    top.text_buf.push_str(s);
                } else {
                    return Err(AstParseError::MalformedSyntax(
                        SyntaxFamily::Xml,
                        line_index.line_at(pos_before),
                        "unexpected CDATA outside root XML element",
                    ));
                }
            }
            Event::Decl(_) | Event::Comment(_) | Event::PI(_) => {}
        }
    }

    if let Some(unclosed) = stack.last() {
        return Err(AstParseError::MalformedSyntax(
            SyntaxFamily::Xml,
            line_index.line_at(unclosed.start_byte),
            format!("unclosed XML element <{}>", unclosed.node.tag),
        ));
    }

    Ok(root)
}

fn find_tag_start(src: &str, pos_before: usize, pos_after: usize) -> usize {
    let slice = &src[pos_before..pos_after.min(src.len())];
    slice.find('<').map_or(pos_before, |rel| pos_before + rel)
}

fn build_node(
    start: &BytesStart<'_>,
    stack: &[OpenElement],
    budget: &mut NodeBudget,
    line_index: &LineIndex,
    start_byte: usize,
    end_byte: usize,
) -> Result<ConfigNode, AstParseError> {
    let line_no = line_index.line_at(start_byte);
    let local_name = start.local_name();
    let tag: String = AsRef::<str>::as_ref(&local_name).to_string();

    let mut attrs = BTreeMap::new();
    for attr_res in start.attributes() {
        let attr = attr_res.map_err(|e| {
            AstParseError::MalformedSyntax(SyntaxFamily::Xml, line_no, e.to_string())
        })?;
        let key: &str = attr.key.as_ref();
        let val = attr
            .normalized_value(XmlVersion::Implicit1_0)
            .map_err(|e| AstParseError::MalformedSyntax(SyntaxFamily::Xml, line_no, e.to_string()))?
            .into_owned();
        attrs.insert(key.to_string(), val);
    }

    let segment = if let Some(name) = attrs.get("name") {
        format!("{tag}[name={name}]")
    } else {
        tag.clone()
    };

    let parent_bytes: usize = stack
        .iter()
        .filter_map(|e| e.node.path.last())
        .map(String::len)
        .sum();
    budget.reserve_path_and_segment(parent_bytes, segment.len())?;
    budget.reserve_bytes(tag.len())?;
    budget.reserve_attrs(&attrs)?;

    let mut path: Vec<String> = stack
        .iter()
        .filter_map(|e| e.node.path.last().cloned())
        .collect();
    path.push(segment);

    Ok(ConfigNode {
        path,
        tag,
        attrs,
        line_span: line_index.span_for_bytes(start_byte, end_byte),
        children: Vec::new(),
        raw: String::new(),
    })
}

fn attach_node(root: &mut ConfigNode, stack: &mut [OpenElement], node: ConfigNode) {
    if let Some(parent) = stack.last_mut() {
        parent.node.children.push(node);
    } else {
        root.children.push(node);
    }
}

fn decode_predefined_or_numeric_ref(name: &str) -> Option<char> {
    match name {
        "lt" => Some('<'),
        "gt" => Some('>'),
        "amp" => Some('&'),
        "quot" => Some('"'),
        "apos" => Some('\''),
        _ if name.starts_with("#x") || name.starts_with("#X") => {
            let code = u32::from_str_radix(&name[2..], 16).ok()?;
            char::from_u32(code)
        }
        _ if name.starts_with('#') => {
            let code = name[1..].parse::<u32>().ok()?;
            char::from_u32(code)
        }
        _ => None,
    }
}
