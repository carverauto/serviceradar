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

mod brace;
mod facts;
mod indent;
mod routeros;
mod set_facts;
mod set_format;

use crate::normalize::{VendorSyntax, hash_stanza_body};
use crate::{InterfaceFact, strip_ignore_case};
use brace::parse_brace_stanzas;
use facts::{extract_interface_facts_from_stanzas, extract_stanza_facts};
use indent::parse_indentation_stanzas;
use routeros::parse_routeros_stanzas;
use serde::{Deserialize, Serialize};
use set_format::{parse_set_stanzas, strip_set_directive};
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
    #[serde(default)]
    pub yang_path: Option<String>,
    #[serde(default)]
    pub config_format: Option<String>,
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
            if slice
                .iter()
                .any(|l| strip_set_directive(l.trim_start()).is_some())
            {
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

pub(crate) fn ensure_unique_identities(stanzas: &mut [ConfigStanza]) {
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
pub(super) fn push_stanza(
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
        yang_path: None,
        config_format: Some("cli_text".to_string()),
    });
}

pub(super) fn classify_directive(trimmed: &str) -> (String, String) {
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
        return ("ntp".to_string(), classify_ntp_key(rest));
    }
    if let Some(rest) = strip_ignore_case(trimmed, "snmp-server ") {
        return ("snmp".to_string(), classify_snmp_key(rest));
    }
    if let Some(rest) = strip_ignore_case(trimmed, "aaa ") {
        return ("aaa".to_string(), safe_key_prefix(rest, 3, "aaa"));
    }
    if strip_ignore_case(trimmed, "tacacs").is_some() {
        return (
            "tacacs".to_string(),
            classify_auth_server_key("tacacs", trimmed),
        );
    }
    if strip_ignore_case(trimmed, "radius").is_some() {
        return (
            "radius".to_string(),
            classify_auth_server_key("radius", trimmed),
        );
    }
    if let Some(rest) = strip_ignore_case(trimmed, "logging ") {
        return ("syslog".to_string(), safe_key_prefix(rest, 2, "logging"));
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
    ("other".to_string(), safe_other_key(trimmed))
}

pub(super) fn is_secret_keyword(token: &str) -> bool {
    let lower = token
        .trim_matches(|c: char| c == '"' || c == '\'' || c == ';')
        .to_ascii_lowercase();
    matches!(
        lower.as_str(),
        "community"
            | "password"
            | "secret"
            | "passphrase"
            | "key"
            | "key-string"
            | "pre-shared-key"
            | "preshared-key"
            | "shared-secret"
            | "authentication-key"
            | "private-key"
            | "encrypted-password"
            | "plaintext-password"
            | "authentication-password"
            | "encryption-password"
            | "wpa-pre-shared-key"
            | "wpa2-pre-shared-key"
    )
}

fn sanitize_key_token(token: &str) -> &str {
    match token.split_once('=') {
        Some((lhs, _)) => lhs,
        None => token,
    }
}

fn classify_ntp_key(rest: &str) -> String {
    let tokens: Vec<&str> = rest.split_whitespace().collect();
    match tokens.as_slice() {
        [sub, arg, ..]
            if sub.eq_ignore_ascii_case("server")
                || sub.eq_ignore_ascii_case("peer")
                || sub.eq_ignore_ascii_case("authentication-key")
                || sub.eq_ignore_ascii_case("trusted-key") =>
        {
            format!("{} {}", sanitize_key_token(sub), sanitize_key_token(arg))
        }
        [first, ..] => sanitize_key_token(first).to_string(),
        [] => "ntp".to_string(),
    }
}

fn classify_snmp_key(rest: &str) -> String {
    let tokens: Vec<&str> = rest.split_whitespace().collect();
    match tokens.as_slice() {
        [sub, ..] if sub.eq_ignore_ascii_case("community") => "community".to_string(),
        [sub, arg, ..]
            if sub.eq_ignore_ascii_case("host")
                || sub.eq_ignore_ascii_case("user")
                || sub.eq_ignore_ascii_case("group")
                || sub.eq_ignore_ascii_case("view") =>
        {
            format!("{} {}", sanitize_key_token(sub), sanitize_key_token(arg))
        }
        [first, ..] => sanitize_key_token(first).to_string(),
        [] => "snmp".to_string(),
    }
}

fn classify_auth_server_key(kind: &str, trimmed: &str) -> String {
    let tokens: Vec<&str> = trimmed.split_whitespace().collect();
    match tokens.as_slice() {
        [_, sub, name, ..]
            if sub.eq_ignore_ascii_case("server")
                || sub.eq_ignore_ascii_case("host")
                || sub.eq_ignore_ascii_case("group") =>
        {
            format!("{} {}", sanitize_key_token(sub), sanitize_key_token(name))
        }
        [_, sub, ..] => sanitize_key_token(sub).to_string(),
        _ => kind.to_string(),
    }
}

fn safe_key_prefix(rest: &str, max_tokens: usize, fallback: &str) -> String {
    let mut kept = Vec::new();
    for tok in rest.split_whitespace().take(max_tokens) {
        if tok.contains('=') || is_secret_keyword(tok) || tok.starts_with('$') {
            if kept.is_empty() {
                kept.push(sanitize_key_token(tok));
            }
            break;
        }
        kept.push(tok);
    }
    if kept.is_empty() {
        fallback.to_string()
    } else {
        kept.join(" ")
    }
}

fn safe_other_key(trimmed: &str) -> String {
    let tokens: Vec<&str> = trimmed.split_whitespace().collect();
    match tokens.as_slice() {
        [] => "line".to_string(),
        [first, second, ..]
            if first.eq_ignore_ascii_case("enable")
                && (second.eq_ignore_ascii_case("secret")
                    || second.eq_ignore_ascii_case("password")) =>
        {
            format!("enable {}", second.to_ascii_lowercase())
        }
        [first, user, ..] if first.eq_ignore_ascii_case("username") => {
            format!("username {}", sanitize_key_token(user))
        }
        [first, second, third, ..]
            if first.eq_ignore_ascii_case("no")
                && !is_secret_keyword(second)
                && !second.contains('=')
                && !is_secret_keyword(third)
                && !third.contains('=') =>
        {
            format!("{first} {second} {third}")
        }
        [first, second, ..]
            if !first.contains('=')
                && !is_secret_keyword(first)
                && !second.contains('=')
                && !is_secret_keyword(second)
                && !second.starts_with('$') =>
        {
            format!("{first} {second}")
        }
        [first, ..] => {
            let clean = sanitize_key_token(first);
            if clean.is_empty() {
                "line".to_string()
            } else {
                clean.to_string()
            }
        }
    }
}
