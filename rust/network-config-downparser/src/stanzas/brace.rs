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

use super::{ConfigStanza, classify_directive, is_secret_keyword, push_stanza};
use crate::normalize::VendorSyntax;

pub(super) fn parse_brace_stanzas(lines: &[&str], vendor: VendorSyntax) -> Vec<ConfigStanza> {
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
        "ntp" => ("ntp".to_string(), "ntp".to_string()),
        "snmp" => ("snmp".to_string(), "snmp".to_string()),
        "vlans" => ("vlan".to_string(), "vlans".to_string()),
        "routing-instances" => ("vrf".to_string(), "routing-instances".to_string()),
        _ if is_secret_keyword(&head) => (head.clone(), head),
        _ => (
            head,
            tokens
                .get(1)
                .filter(|t| !is_secret_keyword(t) && !t.contains('=') && !t.starts_with('$'))
                .copied()
                .unwrap_or(tokens[0])
                .to_string(),
        ),
    }
}
