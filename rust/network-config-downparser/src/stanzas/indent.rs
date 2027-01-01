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

use super::{ConfigStanza, classify_directive, push_stanza};
use crate::normalize::VendorSyntax;
use crate::strip_ignore_case;

fn is_groupable_flat_kind(kind: &str) -> bool {
    matches!(kind, "acl" | "prefix_list")
}

pub(super) fn parse_indentation_stanzas(lines: &[&str], vendor: VendorSyntax) -> Vec<ConfigStanza> {
    let mut out = Vec::new();
    let mut idx = 0usize;

    while idx < lines.len() {
        let raw = lines[idx];
        let trimmed = raw.trim();
        let line_no = idx + 1;

        if trimmed.is_empty() || trimmed == "!" || trimmed.starts_with('!') || trimmed == "end" {
            idx += 1;
            continue;
        }

        let base_indent = indent_width(raw);
        let (kind, key) = classify_directive(trimmed);

        let mut end = idx;
        let mut nested_headers: Vec<(usize, usize, String, String)> = Vec::new();

        if kind == "banner"
            && let Some((delim, closed_on_header)) = extract_banner_delimiter(trimmed, vendor)
        {
            if !closed_on_header {
                let mut cursor = idx + 1;
                while cursor < lines.len() {
                    end = cursor;
                    if banner_line_closes(lines[cursor], delim) {
                        break;
                    }
                    cursor += 1;
                }
            }
        } else {
            let mut cursor = idx + 1;

            while cursor < lines.len() {
                let child_raw = lines[cursor];
                let child_trimmed = child_raw.trim();

                if child_trimmed.is_empty() {
                    cursor += 1;
                    continue;
                }
                if child_trimmed == "!" {
                    if indent_width(child_raw) > base_indent
                        || (vendor == VendorSyntax::CiscoIosxr && kind == "policy")
                    {
                        cursor += 1;
                        continue;
                    }
                    break;
                }

                let child_indent = indent_width(child_raw);
                if child_indent > base_indent {
                    end = cursor;
                    if is_nested_header(child_trimmed) {
                        let (sub_kind, sub_key) = classify_nested_directive(child_trimmed, &kind);
                        nested_headers.push((cursor, child_indent, sub_kind, sub_key));
                    }
                    cursor += 1;
                } else {
                    break;
                }
            }
        }

        // Group adjacent flat numbered access-list or ip prefix-list directives
        // sharing the same logical (kind, key) into a single contiguous stanza.
        if end == idx && is_groupable_flat_kind(&kind) {
            let mut next = idx + 1;
            while next < lines.len() {
                let next_raw = lines[next];
                let next_trimmed = next_raw.trim();
                if next_trimmed.is_empty() {
                    break;
                }
                if indent_width(next_raw) != base_indent {
                    break;
                }
                let (next_kind, next_key) = classify_directive(next_trimmed);
                if next_kind == kind && next_key == key {
                    end = next;
                    next += 1;
                } else {
                    break;
                }
            }
        }

        let stanza_lines = &lines[idx..=end];
        push_stanza(
            &mut out,
            vendor,
            kind.clone(),
            key.clone(),
            None,
            line_no,
            end + 1,
            stanza_lines,
        );

        let mut ancestor_stack: Vec<(usize, String)> = vec![(base_indent, format!("{kind}:{key}"))];
        for (pos, (sub_start, sub_indent, sub_kind, sub_key)) in nested_headers.iter().enumerate() {
            while ancestor_stack
                .last()
                .is_some_and(|(anc_indent, _)| *anc_indent >= *sub_indent)
            {
                ancestor_stack.pop();
            }

            let parent_path = ancestor_stack
                .iter()
                .map(|(_, seg)| seg.as_str())
                .collect::<Vec<_>>()
                .join("/");

            let search_limit =
                nested_headers
                    .get(pos + 1)
                    .map_or(end + 1, |(next_start, next_indent, _, _)| {
                        if *next_indent <= *sub_indent {
                            *next_start
                        } else {
                            end + 1
                        }
                    });

            let mut sub_end = *sub_start;
            for (c, line) in lines
                .iter()
                .enumerate()
                .take(search_limit)
                .skip(*sub_start + 1)
            {
                let t = line.trim();
                if t.is_empty() {
                    continue;
                }
                if t == "!" {
                    if indent_width(line) > *sub_indent {
                        continue;
                    }
                    break;
                }
                if indent_width(line) > *sub_indent {
                    sub_end = c;
                } else {
                    break;
                }
            }

            push_stanza(
                &mut out,
                vendor,
                sub_kind.clone(),
                sub_key.clone(),
                Some(parent_path),
                *sub_start + 1,
                sub_end + 1,
                &lines[*sub_start..=sub_end],
            );

            ancestor_stack.push((*sub_indent, format!("{sub_kind}:{sub_key}")));
        }

        idx = end + 1;
    }

    out
}

fn extract_banner_delimiter(header_trimmed: &str, vendor: VendorSyntax) -> Option<(&str, bool)> {
    let rest = strip_ignore_case(header_trimmed, "banner ")?.trim_start();
    let banner_type = rest.split_whitespace().next()?;
    let after_type = rest[banner_type.len()..].trim_start();
    if after_type.is_empty() {
        return if vendor == VendorSyntax::AristaEos && banner_type.eq_ignore_ascii_case("motd") {
            Some(("EOF", false))
        } else {
            None
        };
    }

    let delim = if after_type.starts_with("^C") || after_type.starts_with("^c") {
        &after_type[..2]
    } else if let Some(first_tok) = after_type.split_whitespace().next()
        && first_tok.eq_ignore_ascii_case("EOF")
    {
        first_tok
    } else {
        let first_len = after_type.chars().next()?.len_utf8();
        &after_type[..first_len]
    };

    let trailing = &after_type[delim.len()..];
    let closed_on_header = banner_line_closes(trailing, delim);
    Some((delim, closed_on_header))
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

fn indent_width(line: &str) -> usize {
    line.chars()
        .take_while(|c| *c == ' ' || *c == '\t')
        .map(|c| if c == '\t' { 4 } else { 1 })
        .sum()
}

fn is_nested_header(trimmed: &str) -> bool {
    let lower = trimmed.to_ascii_lowercase();
    lower.starts_with("address-family ")
        || lower.starts_with("vrf ")
        || lower.starts_with("neighbor ")
            && !lower.contains(" remote-as ")
            && !lower.contains(" description ")
            && !lower.contains(" password ")
        || lower.starts_with("template peer ")
}

fn classify_nested_directive(trimmed: &str, parent_kind: &str) -> (String, String) {
    if let Some(rest) = strip_ignore_case(trimmed, "address-family ") {
        return ("address_family".to_string(), rest.trim().to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "vrf ") {
        return ("vrf".to_string(), rest.trim().to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "neighbor ") {
        return (
            format!("{parent_kind}_neighbor"),
            rest.split_whitespace().next().unwrap_or(rest).to_string(),
        );
    }
    classify_directive(trimmed)
}
