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

use super::ConfigStanza;
use crate::normalize::VendorSyntax;
use crate::{InterfaceFact, parse_ipv4_prefix, parse_ipv6_prefix, parse_vlan, strip_ignore_case};
use serde_json::{Map, Value};
use std::collections::HashMap;

pub(super) fn extract_stanza_facts(
    kind: &str,
    key: &str,
    body: &str,
    vendor: VendorSyntax,
) -> Value {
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

pub(super) fn extract_interface_facts_from_stanzas(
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
                let val = unquote_vendor_value(&rest[idx + " description ".len()..]);
                if !val.is_empty() {
                    fact.description = Some(val.to_string());
                }
            }
            if let Some(idx) = rest.find(" address ") {
                let addr = first_unquoted_token(&rest[idx + " address ".len()..]);
                if addr.contains(':') && fact.ipv6_prefix.is_none() {
                    fact.ipv6_prefix = parse_ipv6_prefix(addr);
                } else if fact.ipv4_prefix.is_none() {
                    fact.ipv4_prefix = parse_ipv4_prefix(addr);
                }
            }
            if let Some(idx) = rest.find(" vlan-id ") {
                fact.vlan = parse_vlan(first_unquoted_token(&rest[idx + " vlan-id ".len()..]));
            }
            if rest.ends_with(" disable") {
                fact.shutdown = true;
            }
            continue;
        }
        if let Some(rest) = cmd.strip_prefix("deactivate interfaces ") {
            if targets_interface_activation(rest) {
                fact.shutdown = true;
            }
            continue;
        }
        if let Some(rest) = cmd.strip_prefix("activate interfaces ") {
            if targets_interface_activation(rest) {
                fact.shutdown = false;
            }
            continue;
        }
        if let Some(rest) = cmd.strip_prefix("delete interfaces ") {
            if rest.ends_with(" disable") {
                fact.shutdown = false;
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
            let desc = unquote_vendor_value(rest);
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
            let addr = first_unquoted_token(rest);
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
            fact.vlan = parse_vlan(first_unquoted_token(rest));
        }

        if opens_block {
            brace_stack.push(effective_cmd.to_ascii_lowercase());
        }
    }

    Some(fact)
}

fn unquote_vendor_value(raw: &str) -> &str {
    let trimmed = raw.trim();
    if trimmed.len() >= 2
        && ((trimmed.starts_with('\'') && trimmed.ends_with('\''))
            || (trimmed.starts_with('"') && trimmed.ends_with('"')))
    {
        &trimmed[1..trimmed.len() - 1]
    } else {
        trimmed
    }
}

fn first_unquoted_token(raw: &str) -> &str {
    raw.split_whitespace()
        .next()
        .map(unquote_vendor_value)
        .unwrap_or("")
}

fn targets_interface_activation(rest: &str) -> bool {
    let tokens: Vec<&str> = rest.split_whitespace().collect();
    match tokens.as_slice() {
        [_if_name] => true,
        [if_type, _if_name]
            if matches!(
                if_type.to_ascii_lowercase().as_str(),
                "ethernet" | "loopback" | "bonding"
            ) =>
        {
            true
        }
        [_if_name, "unit", _unit] => true,
        _ => false,
    }
}
