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
//! Arista EOS, Juniper Junos (brace and set), VyOS, MikroTik RouterOS, and
//! Nokia SR Linux. Every stanza retains its verbatim source lines.

use crate::normalize::{VendorSyntax, normalize_for_hash, sha256_hex};
use crate::{InterfaceFact, parse_ipv4_prefix, parse_ipv6_prefix, parse_vlan, strip_ignore_case};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::BTreeMap;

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
    // Strip trailing empty slot produced by a final newline so line_end matches editor lines.
    let effective_len = if lines.last() == Some(&"") && body.ends_with('\n') {
        lines.len().saturating_sub(1)
    } else {
        lines.len()
    };
    let slice = &lines[..effective_len];

    let stanzas = match vendor {
        VendorSyntax::MikrotikRouteros => parse_routeros_stanzas(slice),
        VendorSyntax::JuniperJunos | VendorSyntax::Vyos => {
            if slice.iter().any(|l| l.trim_start().starts_with("set ")) {
                parse_set_stanzas(slice, vendor)
            } else {
                parse_brace_stanzas(slice, vendor)
            }
        }
        VendorSyntax::NokiaSrl => {
            if slice.iter().any(|l| l.trim_start().starts_with("set ")) {
                parse_set_stanzas(slice, vendor)
            } else {
                parse_brace_stanzas(slice, vendor)
            }
        }
        _ => parse_indentation_stanzas(slice, vendor),
    };

    let interface_facts = extract_interface_facts_from_stanzas(&stanzas, vendor);
    (stanzas, interface_facts)
}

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
    let norm = normalize_for_hash(&body, vendor);
    let body_hash = sha256_hex(if norm.is_empty() { &body } else { &norm });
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

        // Look ahead for indented child lines belonging to this stanza block.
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
                if vendor == VendorSyntax::CiscoIosxr && kind == "policy" {
                    cursor += 1;
                    continue;
                }
                break;
            }

            let child_indent = indent_width(child_raw);
            if child_indent > base_indent {
                end = cursor;
                // Detect nested sub-stanzas (e.g. `address-family ipv4 unicast`, `neighbor ...`, `vrf ...`).
                if is_nested_header(child_trimmed) {
                    let (sub_kind, sub_key) = classify_nested_directive(child_trimmed, &kind);
                    nested_headers.push((cursor, child_indent, sub_kind, sub_key));
                }
                cursor += 1;
            } else {
                break;
            }
        }

        // Preserve trailing blank lines inside block only up to last non-empty child.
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

        // Emit nested child stanzas referencing parent_stanza_key.
        for (pos, (sub_start, sub_indent, sub_kind, sub_key)) in nested_headers.iter().enumerate() {
            let search_limit = nested_headers
                .get(pos + 1)
                .map_or(end + 1, |(next_start, _, _, _)| *next_start);
            let mut sub_end = *sub_start;
            for c in (*sub_start + 1)..search_limit {
                let t = lines[c].trim();
                if t.is_empty() {
                    continue;
                }
                if indent_width(lines[c]) > *sub_indent {
                    sub_end = c;
                } else {
                    break;
                }
            }
            let parent_path = format!("{kind}:{key}");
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
        depth: usize,
    }

    let mut out = Vec::new();
    let mut stack: Vec<Frame> = Vec::new();
    let mut depth = 0usize;

    for (idx, raw) in lines.iter().enumerate() {
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') || trimmed.starts_with("//") {
            continue;
        }

        if let Some(header) = trimmed.strip_suffix('{').map(str::trim)
            && !header.is_empty()
        {
            let (kind, key) = classify_brace_header(header, vendor);
            let parent = stack.last().map(|f| format!("{}:{}", f.kind, f.key));
            depth += 1;
            stack.push(Frame {
                kind,
                key,
                parent,
                start: idx,
                depth,
            });
            continue;
        }

        if trimmed == "}" || trimmed == "};" {
            if let Some(frame) = stack.pop() {
                depth = frame.depth.saturating_sub(1);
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

    // Flush unclosed frames deterministically.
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
    struct Group<'a> {
        kind: String,
        key: String,
        parent: Option<String>,
        first_line: usize,
        last_line: usize,
        entries: Vec<&'a str>,
    }

    let mut groups: BTreeMap<(String, Option<String>, String), Group<'_>> = BTreeMap::new();

    for (idx, raw) in lines.iter().enumerate() {
        let trimmed = raw.trim();
        let rest = if let Some(r) = trimmed.strip_prefix("set / ") {
            r
        } else if let Some(r) = trimmed.strip_prefix("set ") {
            r
        } else {
            continue;
        };

        let tokens: Vec<&str> = rest.split_whitespace().collect();
        if tokens.is_empty() {
            continue;
        }

        let (kind, key, parent) = classify_set_tokens(&tokens);
        let entry = groups
            .entry((kind.clone(), parent.clone(), key.clone()))
            .or_insert_with(|| Group {
                kind,
                key,
                parent,
                first_line: idx + 1,
                last_line: idx + 1,
                entries: Vec::new(),
            });
        entry.last_line = idx + 1;
        entry.entries.push(raw);
    }

    let mut out = Vec::new();
    for group in groups.into_values() {
        push_stanza(
            &mut out,
            vendor,
            group.kind,
            group.key,
            group.parent,
            group.first_line,
            group.last_line,
            &group.entries,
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
        let key = rest.split_whitespace().next().unwrap_or("default");
        return ("route_map".to_string(), key.to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "route-policy ") {
        return ("policy".to_string(), rest.trim().to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "ntp ") {
        return ("ntp".to_string(), rest.trim().to_string());
    }
    if let Some(rest) = strip_ignore_case(trimmed, "snmp-server ") {
        let key = rest
            .split_whitespace()
            .take(2)
            .collect::<Vec<_>>()
            .join(" ");
        return ("snmp".to_string(), key);
    }
    if let Some(rest) = strip_ignore_case(trimmed, "aaa ") {
        let key = rest
            .split_whitespace()
            .take(2)
            .collect::<Vec<_>>()
            .join(" ");
        return ("aaa".to_string(), key);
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
    let key = trimmed
        .split_whitespace()
        .take(2)
        .collect::<Vec<_>>()
        .join(" ");
    (
        "other".to_string(),
        if key.is_empty() {
            "line".to_string()
        } else {
            key
        },
    )
}

fn classify_brace_header(header: &str, vendor: VendorSyntax) -> (String, String) {
    let tokens: Vec<&str> = header.split_whitespace().collect();
    if tokens.is_empty() {
        return ("other".to_string(), "block".to_string());
    }
    let head = tokens[0].to_ascii_lowercase();
    match (vendor, head.as_str()) {
        (VendorSyntax::NokiaSrl, "interface") => (
            "interface".to_string(),
            tokens.get(1).copied().unwrap_or("default").to_string(),
        ),
        (VendorSyntax::NokiaSrl, "network-instance") => (
            "vrf".to_string(),
            tokens.get(1).copied().unwrap_or("default").to_string(),
        ),
        (_, "interfaces") => ("interface".to_string(), "interfaces".to_string()),
        (_, "protocols") => ("routing".to_string(), "protocols".to_string()),
        (_, "bgp") => (
            "router_bgp".to_string(),
            tokens.get(1).copied().unwrap_or("default").to_string(),
        ),
        (_, "ospf") => (
            "router_ospf".to_string(),
            tokens.get(1).copied().unwrap_or("default").to_string(),
        ),
        (_, "isis") => (
            "router_isis".to_string(),
            tokens.get(1).copied().unwrap_or("default").to_string(),
        ),
        (_, "firewall") => ("firewall".to_string(), "firewall".to_string()),
        (_, "policy-options") => ("policy".to_string(), "policy-options".to_string()),
        (_, "system") => ("system".to_string(), "system".to_string()),
        (_, "snmp") => ("snmp".to_string(), "snmp".to_string()),
        (_, "vlans") => ("vlan".to_string(), "vlans".to_string()),
        (_, "routing-instances") => ("vrf".to_string(), "routing-instances".to_string()),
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
        ["network-instance", name, ..] => ("vrf".to_string(), (*name).to_string(), None),
        ["interface", name, ..] => ("interface".to_string(), (*name).to_string(), None),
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

    if kind == "interface" {
        if let Some(fact) = parse_interface_block(key, body, vendor) {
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
    }

    Value::Object(map)
}

fn extract_interface_facts_from_stanzas(
    stanzas: &[ConfigStanza],
    vendor: VendorSyntax,
) -> Vec<InterfaceFact> {
    let mut facts = Vec::new();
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
        if let Some(fact) = parse_interface_block(&stanza.stanza_key, &stanza.body, vendor) {
            facts.push(fact);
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

    for raw in body.lines() {
        let cmd = raw.trim().trim_end_matches(';');
        if cmd.is_empty() || cmd == "!" {
            continue;
        }

        // Junos / VyOS `set` lines.
        if let Some(rest) = cmd
            .strip_prefix("set interfaces ")
            .or_else(|| cmd.strip_prefix("set / interface "))
        {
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

        if cmd.eq_ignore_ascii_case("shutdown")
            || cmd.eq_ignore_ascii_case("disable")
            || cmd.eq_ignore_ascii_case("admin-state disable")
        {
            fact.shutdown = true;
        } else if cmd.eq_ignore_ascii_case("no shutdown")
            || cmd.eq_ignore_ascii_case("admin-state enable")
        {
            fact.shutdown = false;
        } else if let Some(rest) = strip_ignore_case(cmd, "description ") {
            let desc = rest.trim().trim_matches('"');
            if !desc.is_empty() {
                fact.description = Some(desc.to_string());
            }
        } else if let Some(rest) = strip_ignore_case(cmd, "ip vrf forwarding ") {
            let vrf = rest.trim();
            if !vrf.is_empty() {
                fact.vrf = Some(vrf.to_string());
            }
        } else if let Some(rest) = strip_ignore_case(cmd, "vrf forwarding ")
            .or_else(|| strip_ignore_case(cmd, "vrf member "))
            .or_else(|| strip_ignore_case(cmd, "vrf "))
        {
            let vrf = rest.trim();
            if !vrf.is_empty() && vendor != VendorSyntax::JuniperJunos {
                fact.vrf = Some(vrf.to_string());
            }
        } else if let Some(rest) = strip_ignore_case(cmd, "ip address ")
            .or_else(|| strip_ignore_case(cmd, "ipv4 address "))
        {
            if !rest.to_ascii_lowercase().contains("secondary") && fact.ipv4_prefix.is_none() {
                fact.ipv4_prefix = parse_ipv4_prefix(rest.trim());
            }
        } else if let Some(rest) = strip_ignore_case(cmd, "ipv6 address ") {
            if fact.ipv6_prefix.is_none() {
                fact.ipv6_prefix = parse_ipv6_prefix(rest.trim());
            }
        } else if let Some(rest) = strip_ignore_case(cmd, "switchport access vlan ")
            .or_else(|| strip_ignore_case(cmd, "encapsulation dot1q "))
            .or_else(|| strip_ignore_case(cmd, "vlan-id "))
        {
            fact.vlan = parse_vlan(rest.trim());
        }
    }

    Some(fact)
}
