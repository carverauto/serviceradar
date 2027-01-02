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

use super::{ConfigStanza, is_secret_keyword, push_stanza};
use crate::normalize::VendorSyntax;

pub(super) fn strip_set_directive(trimmed: &str) -> Option<&str> {
    trimmed
        .strip_prefix("set ")
        .or_else(|| trimmed.strip_prefix("deactivate "))
        .or_else(|| trimmed.strip_prefix("activate "))
        .or_else(|| trimmed.strip_prefix("delete "))
}

pub(super) fn parse_set_stanzas(lines: &[&str], vendor: VendorSyntax) -> Vec<ConfigStanza> {
    let mut out = Vec::new();
    let mut current: Option<(String, Option<String>, String, usize, usize)> = None;

    for (idx, raw) in lines.iter().enumerate() {
        let trimmed = raw.trim();
        let Some(rest) = strip_set_directive(trimmed) else {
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
        ["service", "ntp", ..] => (
            "ntp".to_string(),
            "ntp".to_string(),
            Some("service:service".to_string()),
        ),
        ["service", "snmp", ..] => (
            "snmp".to_string(),
            "snmp".to_string(),
            Some("service:service".to_string()),
        ),
        ["snmp", ..] => ("snmp".to_string(), "snmp".to_string(), None),
        ["firewall", ..] => ("firewall".to_string(), "firewall".to_string(), None),
        ["policy-options", ..] => ("policy".to_string(), "policy-options".to_string(), None),
        [first, second, ..]
            if !is_secret_keyword(first)
                && !is_secret_keyword(second)
                && !first.contains('=')
                && !second.contains('=') =>
        {
            ("other".to_string(), format!("{first} {second}"), None)
        }
        [first, ..] => (
            "other".to_string(),
            first
                .split_once('=')
                .map_or(*first, |(lhs, _)| lhs)
                .to_string(),
            None,
        ),
        [] => ("other".to_string(), "line".to_string(), None),
    }
}
