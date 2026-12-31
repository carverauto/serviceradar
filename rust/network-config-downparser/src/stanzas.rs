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

//! Multi-vendor structured stanza decomposition for IOS/IOS-XE, NX-OS, IOS-XR,
//! Arista EOS, Juniper Junos (brace and set), VyOS, and MikroTik RouterOS.
//! Every stanza retains its verbatim source lines and a unique
//! `(stanza_kind, parent_stanza_key, stanza_key)` identity within its revision.

use crate::normalize::{VendorSyntax, hash_stanza_body};
use crate::{InterfaceFact, parse_ipv4_prefix, parse_ipv6_prefix, parse_vlan, strip_ignore_case};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::HashMap;

/// One immutable hierarchical stanza extracted from a verbatim config revision.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConfigStanza {
    pub stanza_kind: String,
    pub stanza_key: String,
    pub parent_stanza_key: Option<String>,
    pub ordinal: i32,
    pub line_start: i32,
    pub line_end: i32,
    pub body_hash: String,
    pub body: String,
    pub facts_json: String,
}

/// Decompose a verbatim config into structured stanzas and interface facts.
#[must_use]
pub fn decompose(body: &str, vendor: VendorSyntax) -> (Vec<ConfigStanza>, Vec<InterfaceFact>) {
    let lines: Vec<&str> = body.split('\n').collect();
    let effective_len = if lines.last() == Some(&"") && body.ends_with('\n') {
        lines.len().saturating_sub(1)
    } else {
        lines.len()
    };
    let slice = &lines[..effective_len];

    let mut stanzas = match vendor {
        VendorSyntax::MikrotikRouteros => parse_routeros_stanzas(slice),
        VendorSyntax::JuniperJunos | VendorSyntax::Vyos => {
            if slice.iter().any(|l| l.trim_start().starts_with("set ")) {
                parse_set_stanzas(slice, vendor)
            } else {
                parse_brace_stanzas(slice, vendor)
            }
        }
        _ => parse_indentation_stanzas(slice, vendor),
    };

    ensure_unique_identities(&mut stanzas);
    let interface_facts = extract_interface_facts_from_stanzas(&stanzas, vendor);
    (stanzas, interface_facts)
}

fn ensure_unique_identities(stanzas: &mut [ConfigStanza]) {
    let mut seen: HashMap<(String, Option<String>, String), usize> = HashMap::new();
    for stanza in stanzas.iter_mut() {
        let base_key = stanza.stanza_key.clone();
        let identity = (
            stanza.stanza_kind.clone(),
            stanza.parent_stanza_key.clone(),
            base_key.clone(),
        );
        let mut n = {
            let count = seen.entry(identity.clone()).or_insert(0);
            *count += 1;
            *count
        };
        if n > 1 {
            let mut candidate = format!("{base_key}#{n}");
            while seen.contains_key(&(
                stanza.stanza_kind.clone(),
                stanza.parent_stanza_key.clone(),
                candidate.clone(),
            )) {
                n += 1;
                candidate = format!("{base_key}#{n}");
            }
            seen.insert(identity, n);
            seen.insert(
                (
                    stanza.stanza_kind.clone(),
                    stanza.parent_stanza_key.clone(),
                    candidate.clone(),
                ),
                1,
            );
            stanza.stanza_key = candidate;
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn push_stanza(
    out: &mut Vec<ConfigStanza>,
    vendor: VendorSyntax,
    stanza_kind: String,
    stanza_key: String,
    parent_stanza_key: Option<String>,
    line_start: usize,
    line_end: usize,
    raw_lines: &[&str],
) {
    let body = raw_lines.join("\n");
    let body_hash = hash_stanza_body(&body);
    let facts = extract_stanza_facts(&stanza_kind, &stanza_key, &body, vendor);
    let ordinal = out.len() as i32;
    out.push(ConfigStanza {
        stanza_kind,
        stanza_key,
        parent_stanza_key,
        ordinal,
        line_start: line_start as i32,
        line_end: line_end as i32,
        body_hash,
        body,
        facts_json: serde_json::to_string(&facts).unwrap_or_else(|_| "{}".to_string()),
    });
}

fn is_groupable_flat_kind(kind: &str) -> bool {
    matches!(kind, "acl" | "prefix_list")
}

fn parse_indentation_stanzas(lines: &[&str], vendor: VendorSyntax) -> Vec<ConfigStanza> {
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

fn parse_brace_stanzas(lines: &[&str], vendor: VendorSyntax) -> Vec<ConfigStanza> {
    struct Frame {
        kind: String,
        key: String,
        parent: Option<String>,
        start: usize,
    }

    let mut out = Vec::new();
    let mut stack: Vec<Frame> = Vec::new();

    for (idx, raw) in lines.iter().enumerate() {
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') || trimmed.starts_with("//") {
            continue;
        }

        if let Some(header) = trimmed.strip_suffix('{').map(str::trim)
            && !header.is_empty()
        {
            let parent_ref = stack.last().map(|f| (f.kind.as_str(), f.key.as_str()));
            let (kind, key) = classify_brace_header_with_parent(header, parent_ref);
            let parent = if stack.is_empty() {
                None
            } else {
                Some(
                    stack
                        .iter()
                        .map(|f| format!("{}:{}", f.kind, f.key))
                        .collect::<Vec<_>>()
                        .join("/"),
                )
            };
            stack.push(Frame {
                kind,
                key,
                parent,
                start: idx,
            });
            continue;
        }

        if trimmed == "}" || trimmed == "};" {
            if let Some(frame) = stack.pop() {
                push_stanza(
                    &mut out,
                    vendor,
                    frame.kind,
                    frame.key,
                    frame.parent,
                    frame.start + 1,
                    idx + 1,
                    &lines[frame.start..=idx],
                );
            }
            continue;
        }

        if stack.is_empty() {
            let (kind, key) = classify_directive(trimmed.trim_end_matches(';'));
            push_stanza(
                &mut out,
                vendor,
                kind,
                key,
                None,
                idx + 1,
                idx + 1,
                &lines[idx..=idx],
            );
        }
    }

    while let Some(frame) = stack.pop() {
        let end = lines.len().saturating_sub(1);
        push_stanza(
            &mut out,
            vendor,
            frame.kind,
            frame.key,
            frame.parent,
            frame.start + 1,
            end + 1,
            &lines[frame.start..=end],
        );
    }

    out
}

fn parse_set_stanzas(lines: &[&str], vendor: VendorSyntax) -> Vec<ConfigStanza> {
    let mut out = Vec::new();
    let mut current: Option<(String, Option<String>, String, usize, usize)> = None;

    for (idx, raw) in lines.iter().enumerate() {
        let trimmed = raw.trim();
        let Some(rest) = trimmed.strip_prefix("set ") else {
            if let Some((kind, parent, key, start, end)) = current.take() {
                push_stanza(
                    &mut out,
                    vendor,
                    kind,
                    key,
                    parent,
                    start + 1,
                    end + 1,
                    &lines[start..=end],
                );
            }
            continue;
        };

        let tokens: Vec<&str> = rest.split_whitespace().collect();
        if tokens.is_empty() {
            if let Some((kind, parent, key, start, end)) = current.take() {
                push_stanza(
                    &mut out,
                    vendor,
                    kind,
                    key,
                    parent,
                    start + 1,
                    end + 1,
                    &lines[start..=end],
                );
            }
            continue;
        }

        let (kind, key, parent) = classify_set_tokens(&tokens);
        if let Some((cur_kind, cur_parent, cur_key, _, cur_end)) = current.as_mut()
            && *cur_kind == kind
            && *cur_parent == parent
            && *cur_key == key
            && *cur_end + 1 == idx
        {
            *cur_end = idx;
        } else {
            if let Some((prev_kind, prev_parent, prev_key, start, end)) = current.take() {
                push_stanza(
                    &mut out,
                    vendor,
                    prev_kind,
                    prev_key,
                    prev_parent,
                    start + 1,
                    end + 1,
                    &lines[start..=end],
                );
            }
            current = Some((kind, parent, key, idx, idx));
        }
    }

    if let Some((kind, parent, key, start, end)) = current {
        push_stanza(
            &mut out,
            vendor,
            kind,
            key,
            parent,
            start + 1,
            end + 1,
            &lines[start..=end],
        );
    }

    out
}

fn parse_routeros_stanzas(lines: &[&str]) -> Vec<ConfigStanza> {
    let mut out = Vec::new();
    let mut current_start: Option<usize> = None;
    let mut current_section = String::new();

    for (idx, raw) in lines.iter().enumerate() {
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if trimmed.starts_with('/') {
            if let Some(start) = current_start.take() {
                let (kind, key) = classify_routeros_section(&current_section);
                push_stanza(
                    &mut out,
                    VendorSyntax::MikrotikRouteros,
                    kind,
                    key,
                    None,
                    start + 1,
                    idx,
                    &lines[start..idx],
                );
            }
            current_start = Some(idx);
            current_section = trimmed.to_string();
        }
    }

    if let Some(start) = current_start {
        let (kind, key) = classify_routeros_section(&current_section);
        push_stanza(
            &mut out,
            VendorSyntax::MikrotikRouteros,
            kind,
            key,
            None,
            start + 1,
            lines.len(),
            &lines[start..],
        );
    }

    out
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

fn classify_directive(trimmed: &str) -> (String, String) {
    if let Some(rest) = strip_ignore_case(trimmed, "interface ") {
        return ("interface".to_string(), rest.trim().to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "router bgp ") {
        return ("router_bgp".to_string(), rest.trim().to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "router ospf ") {
        return ("router_ospf".to_string(), rest.trim().to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "router ospfv3 ") {
        return ("router_ospf".to_string(), rest.trim().to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "router isis") {
        let key = if rest.trim().is_empty() {
            "default".to_string()
        } else {
            rest.trim().to_string()
        };
        return ("router_isis".to_string(), key);
    }
    if let Some(rest) = strip_ignore_case(trimmed, "ip access-list ") {
        let tokens: Vec<&str> = rest.split_whitespace().collect();
        let name = if tokens.len() >= 2
            && (tokens[0].eq_ignore_ascii_case("standard")
                || tokens[0].eq_ignore_ascii_case("extended"))
        {
            tokens[1..].join(" ")
        } else {
            rest.trim().to_string()
        };
        return ("acl".to_string(), name);
    }
    if let Some(rest) = strip_ignore_case(trimmed, "ipv6 access-list ") {
        return ("acl".to_string(), rest.trim().to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "access-list ") {
        let key = rest.split_whitespace().next().unwrap_or("default");
        return ("acl".to_string(), key.to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "ip prefix-list ") {
        let key = rest.split_whitespace().next().unwrap_or("default");
        return ("prefix_list".to_string(), key.to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "route-map ") {
        return ("route_map".to_string(), rest.trim().to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "route-policy ") {
        return ("policy".to_string(), rest.trim().to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "ntp ") {
        return ("ntp".to_string(), rest.trim().to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "snmp-server ") {
        return ("snmp".to_string(), rest.trim().to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "aaa ") {
        return ("aaa".to_string(), rest.trim().to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "tacacs") {
        return (
            "tacacs".to_string(),
            format!("tacacs{rest}").trim().to_string(),
        );
    }
    if let Some(rest) = strip_ignore_case(trimmed, "radius") {
        return (
            "radius".to_string(),
            format!("radius{rest}").trim().to_string(),
        );
    }
    if let Some(rest) = strip_ignore_case(trimmed, "logging ") {
        return ("syslog".to_string(), rest.trim().to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "line ") {
        return ("line".to_string(), rest.trim().to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "vlan ") {
        return ("vlan".to_string(), rest.trim().to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "vrf ") {
        return ("vrf".to_string(), rest.trim().to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "ip vrf ") {
        return ("vrf".to_string(), rest.trim().to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "hostname ") {
        return ("system".to_string(), format!("hostname:{}", rest.trim()));
    }
    if let Some(rest) = strip_ignore_case(trimmed, "banner ") {
        let key = rest.split_whitespace().next().unwrap_or("banner");
        return ("banner".to_string(), key.to_string());
    }
    let key = trimmed.trim().to_string();
    (
        "other".to_string(),
        if key.is_empty() {
            "line".to_string()
        } else {
            key
        },
    )
}

fn classify_brace_header_with_parent(
    header: &str,
    parent: Option<(&str, &str)>,
) -> (String, String) {
    let tokens: Vec<&str> = header.split_whitespace().collect();
    if tokens.is_empty() {
        return ("other".to_string(), "block".to_string());
    }
    let head = tokens[0].to_ascii_lowercase();
    if let Some(("interface", "interfaces")) = parent {
        return match tokens.as_slice() {
            ["interface-range", name, ..] => ("interface_range".to_string(), (*name).to_string()),
            [if_type, if_name]
                if matches!(
                    if_type.to_ascii_lowercase().as_str(),
                    "ethernet" | "loopback" | "bonding"
                ) =>
            {
                ("interface".to_string(), format!("{if_type} {if_name}"))
            }
            [only]
                if !matches!(
                    head.as_str(),
                    "traceoptions" | "apply-groups" | "apply-groups-except" | "apply-macro"
                ) =>
            {
                ("interface".to_string(), (*only).to_string())
            }
            _ => classify_brace_header(header),
        };
    }
    classify_brace_header(header)
}

fn classify_brace_header(header: &str) -> (String, String) {
    let tokens: Vec<&str> = header.split_whitespace().collect();
    if tokens.is_empty() {
        return ("other".to_string(), "block".to_string());
    }
    let head = tokens[0].to_ascii_lowercase();
    match head.as_str() {
        "interfaces" => ("interface".to_string(), "interfaces".to_string()),
        "protocols" => ("routing".to_string(), "protocols".to_string()),
        "bgp" => (
            "router_bgp".to_string(),
            tokens.get(1).copied().unwrap_or("default").to_string(),
        ),
        "ospf" => (
            "router_ospf".to_string(),
            tokens.get(1).copied().unwrap_or("default").to_string(),
        ),
        "isis" => (
            "router_isis".to_string(),
            tokens.get(1).copied().unwrap_or("default").to_string(),
        ),
        "firewall" => ("firewall".to_string(), "firewall".to_string()),
        "policy-options" => ("policy".to_string(), "policy-options".to_string()),
        "system" => ("system".to_string(), "system".to_string()),
        "snmp" => ("snmp".to_string(), "snmp".to_string()),
        "vlans" => ("vlan".to_string(), "vlans".to_string()),
        "routing-instances" => ("vrf".to_string(), "routing-instances".to_string()),
        _ => (
            head,
            tokens.get(1).copied().unwrap_or(tokens[0]).to_string(),
        ),
    }
}

fn classify_set_tokens(tokens: &[&str]) -> (String, String, Option<String>) {
    match tokens {
        ["interfaces", if_type, if_name, ..]
            if tokens.len() >= 3
                && (*if_type == "ethernet" || *if_type == "loopback" || *if_type == "bonding") =>
        {
            (
                "interface".to_string(),
                format!("{if_type} {if_name}"),
                None,
            )
        }
        ["interfaces", if_name, ..] => ("interface".to_string(), (*if_name).to_string(), None),
        ["protocols", "bgp", "group", group, ..] => (
            "router_bgp".to_string(),
            format!("group {group}"),
            Some("routing:protocols".to_string()),
        ),
        ["protocols", "bgp", ..] => ("router_bgp".to_string(), "bgp".to_string(), None),
        ["protocols", "ospf", ..] => ("router_ospf".to_string(), "ospf".to_string(), None),
        ["protocols", "isis", ..] => ("router_isis".to_string(), "isis".to_string(), None),
        ["system", "ntp", ..] => (
            "ntp".to_string(),
            "ntp".to_string(),
            Some("system:system".to_string()),
        ),
        ["system", "syslog", ..] => (
            "syslog".to_string(),
            "syslog".to_string(),
            Some("system:system".to_string()),
        ),
        ["system", "services", ..] => (
            "system".to_string(),
            "services".to_string(),
            Some("system:system".to_string()),
        ),
        ["system", ..] => ("system".to_string(), "system".to_string(), None),
        ["snmp", ..] => ("snmp".to_string(), "snmp".to_string(), None),
        ["firewall", ..] => ("firewall".to_string(), "firewall".to_string(), None),
        ["policy-options", ..] => ("policy".to_string(), "policy-options".to_string(), None),
        _ => (
            "other".to_string(),
            tokens.iter().take(2).copied().collect::<Vec<_>>().join(" "),
            None,
        ),
    }
}

fn classify_routeros_section(section: &str) -> (String, String) {
    let lower = section.to_ascii_lowercase();
    if lower.starts_with("/interface") {
        ("interface".to_string(), section.to_string())
    } else if lower.starts_with("/routing bgp") {
        ("router_bgp".to_string(), section.to_string())
    } else if lower.starts_with("/routing ospf") {
        ("router_ospf".to_string(), section.to_string())
    } else if lower.starts_with("/ip firewall") || lower.starts_with("/ipv6 firewall") {
        ("firewall".to_string(), section.to_string())
    } else if lower.starts_with("/snmp") {
        ("snmp".to_string(), section.to_string())
    } else if lower.starts_with("/system ntp") {
        ("ntp".to_string(), section.to_string())
    } else if lower.starts_with("/system logging") {
        ("syslog".to_string(), section.to_string())
    } else if lower.starts_with("/system") {
        ("system".to_string(), section.to_string())
    } else if lower.starts_with("/ip address") {
        ("interface".to_string(), section.to_string())
    } else {
        ("other".to_string(), section.to_string())
    }
}

fn extract_stanza_facts(kind: &str, key: &str, body: &str, vendor: VendorSyntax) -> Value {
    let mut map = Map::new();
    map.insert(
        "vendor_syntax".to_string(),
        Value::String(vendor.as_str().to_string()),
    );
    map.insert(
        "line_count".to_string(),
        Value::Number(body.lines().count().into()),
    );

    if kind == "router_bgp"
        && let Ok(asn) = key.split_whitespace().next().unwrap_or("").parse::<u32>()
    {
        map.insert("local_asn".to_string(), Value::Number(asn.into()));
    }

    if kind == "interface"
        && key != "interfaces"
        && !key.starts_with('/')
        && strip_ignore_case(key, "range ").is_none()
        && let Some(fact) = parse_interface_block(key, body, vendor)
    {
        if let Some(v) = fact.ipv4_prefix {
            map.insert("ipv4_prefix".to_string(), Value::String(v));
        }
        if let Some(v) = fact.ipv6_prefix {
            map.insert("ipv6_prefix".to_string(), Value::String(v));
        }
        if let Some(v) = fact.vlan {
            map.insert("vlan".to_string(), Value::Number(v.into()));
        }
        if let Some(v) = fact.description {
            map.insert("description".to_string(), Value::String(v));
        }
        if let Some(v) = fact.vrf {
            map.insert("vrf".to_string(), Value::String(v));
        }
        map.insert("shutdown".to_string(), Value::Bool(fact.shutdown));
    }

    Value::Object(map)
}

fn strip_disambiguation_suffix(key: &str) -> &str {
    if let Some((base, suffix)) = key.rsplit_once('#')
        && !base.is_empty()
        && !suffix.is_empty()
        && suffix.bytes().all(|b| b.is_ascii_digit())
    {
        return base;
    }
    key
}

fn merge_interface_fact(dst: &mut InterfaceFact, src: InterfaceFact) {
    if dst.ipv4_prefix.is_none() {
        dst.ipv4_prefix = src.ipv4_prefix;
    }
    if dst.ipv6_prefix.is_none() {
        dst.ipv6_prefix = src.ipv6_prefix;
    }
    if src.vlan.is_some() {
        dst.vlan = src.vlan;
    }
    if src.description.is_some() {
        dst.description = src.description;
    }
    if src.vrf.is_some() {
        dst.vrf = src.vrf;
    }
    dst.shutdown |= src.shutdown;
}

fn extract_interface_facts_from_stanzas(
    stanzas: &[ConfigStanza],
    vendor: VendorSyntax,
) -> Vec<InterfaceFact> {
    let mut facts: Vec<InterfaceFact> = Vec::new();
    let mut index_by_name: HashMap<String, usize> = HashMap::new();

    for stanza in stanzas {
        if stanza.stanza_kind != "interface" {
            continue;
        }
        if stanza.stanza_key == "interfaces" || stanza.stanza_key.starts_with('/') {
            continue;
        }
        if strip_ignore_case(&stanza.stanza_key, "range ").is_some() {
            continue;
        }
        let is_set_stanza = matches!(vendor, VendorSyntax::JuniperJunos | VendorSyntax::Vyos)
            && stanza.body.trim_start().starts_with("set ");
        let target_name = if is_set_stanza {
            strip_disambiguation_suffix(&stanza.stanza_key)
        } else {
            stanza.stanza_key.as_str()
        };
        if let Some(fact) = parse_interface_block(target_name, &stanza.body, vendor) {
            if is_set_stanza && let Some(&existing_idx) = index_by_name.get(target_name) {
                merge_interface_fact(&mut facts[existing_idx], fact);
            } else {
                if is_set_stanza {
                    index_by_name.insert(target_name.to_string(), facts.len());
                }
                facts.push(fact);
            }
        }
    }
    facts
}

fn parse_interface_block(if_name: &str, body: &str, vendor: VendorSyntax) -> Option<InterfaceFact> {
    if if_name.trim().is_empty() {
        return None;
    }

    let mut fact = InterfaceFact {
        if_name: if_name.trim().to_string(),
        ipv4_prefix: None,
        ipv6_prefix: None,
        vlan: None,
        description: None,
        shutdown: false,
        vrf: None,
    };

    let mut brace_stack: Vec<String> = Vec::new();

    for raw in body.lines() {
        let cmd = raw.trim().trim_end_matches(';').trim();
        if cmd.is_empty() || cmd == "!" || cmd.starts_with('#') || cmd.starts_with("//") {
            continue;
        }
        if cmd == "}" {
            brace_stack.pop();
            continue;
        }

        if let Some(rest) = cmd.strip_prefix("set interfaces ") {
            if let Some(idx) = rest.find(" description ") {
                let val = rest[idx + " description ".len()..].trim().trim_matches('"');
                if !val.is_empty() {
                    fact.description = Some(val.to_string());
                }
            }
            if let Some(idx) = rest.find(" address ") {
                let addr = rest[idx + " address ".len()..].trim();
                if addr.contains(':') && fact.ipv6_prefix.is_none() {
                    fact.ipv6_prefix = parse_ipv6_prefix(addr);
                } else if fact.ipv4_prefix.is_none() {
                    fact.ipv4_prefix = parse_ipv4_prefix(addr);
                }
            }
            if let Some(idx) = rest.find(" vlan-id ") {
                fact.vlan = parse_vlan(rest[idx + " vlan-id ".len()..].trim());
            }
            if rest.ends_with(" disable") {
                fact.shutdown = true;
            }
            continue;
        }

        let opens_block = cmd.ends_with('{');
        let effective_cmd = if opens_block {
            cmd.trim_end_matches('{').trim()
        } else {
            cmd
        };
        let in_inet = brace_stack.iter().any(|h| h == "family inet");
        let in_inet6 = brace_stack.iter().any(|h| h == "family inet6");

        if effective_cmd.eq_ignore_ascii_case("shutdown")
            || effective_cmd.eq_ignore_ascii_case("disable")
        {
            fact.shutdown = true;
        } else if effective_cmd.eq_ignore_ascii_case("no shutdown") {
            fact.shutdown = false;
        } else if let Some(rest) = strip_ignore_case(effective_cmd, "description ") {
            let desc = rest.trim().trim_matches('"');
            if !desc.is_empty() {
                fact.description = Some(desc.to_string());
            }
        } else if let Some(rest) = strip_ignore_case(effective_cmd, "ip vrf forwarding ") {
            let vrf = rest.trim();
            if !vrf.is_empty() {
                fact.vrf = Some(vrf.to_string());
            }
        } else if let Some(rest) = strip_ignore_case(effective_cmd, "vrf forwarding ")
            .or_else(|| strip_ignore_case(effective_cmd, "vrf member "))
            .or_else(|| strip_ignore_case(effective_cmd, "vrf "))
        {
            let vrf = rest.trim();
            if !vrf.is_empty() && vendor != VendorSyntax::JuniperJunos {
                fact.vrf = Some(vrf.to_string());
            }
        } else if let Some(rest) = strip_ignore_case(effective_cmd, "ip address ")
            .or_else(|| strip_ignore_case(effective_cmd, "ipv4 address "))
        {
            if !rest.to_ascii_lowercase().contains("secondary") && fact.ipv4_prefix.is_none() {
                fact.ipv4_prefix = parse_ipv4_prefix(rest.trim());
            }
        } else if let Some(rest) = strip_ignore_case(effective_cmd, "ipv6 address ") {
            if fact.ipv6_prefix.is_none() {
                fact.ipv6_prefix = parse_ipv6_prefix(rest.trim());
            }
        } else if matches!(vendor, VendorSyntax::JuniperJunos | VendorSyntax::Vyos)
            && (vendor == VendorSyntax::Vyos || in_inet || in_inet6)
            && let Some(rest) = strip_ignore_case(effective_cmd, "address ")
        {
            let addr = rest.trim().trim_matches('"');
            if in_inet6 || addr.contains(':') {
                if fact.ipv6_prefix.is_none() {
                    fact.ipv6_prefix = parse_ipv6_prefix(addr);
                }
            } else if fact.ipv4_prefix.is_none() {
                fact.ipv4_prefix = parse_ipv4_prefix(addr);
            }
        } else if let Some(rest) = strip_ignore_case(effective_cmd, "switchport access vlan ")
            .or_else(|| strip_ignore_case(effective_cmd, "encapsulation dot1q "))
            .or_else(|| strip_ignore_case(effective_cmd, "vlan-id "))
        {
            fact.vlan = parse_vlan(rest.trim());
        }

        if opens_block {
            brace_stack.push(effective_cmd.to_ascii_lowercase());
        }
    }

    Some(fact)
}
