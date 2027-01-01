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

use super::{ConfigStanza, push_stanza};
use crate::normalize::VendorSyntax;

pub(super) fn parse_routeros_stanzas(lines: &[&str]) -> Vec<ConfigStanza> {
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
