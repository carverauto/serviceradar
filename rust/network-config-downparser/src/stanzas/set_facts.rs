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

use super::facts::{first_unquoted_token, unquote_vendor_value};
use crate::{InterfaceFact, parse_ipv4_prefix, parse_ipv6_prefix, parse_vlan, strip_ignore_case};
use std::net::IpAddr;

#[derive(Default)]
struct ScopeFacts {
    description: Option<String>,
    vlan: Option<i32>,
    disable: bool,
    deactivated: bool,
    ipv4_addrs: Vec<(String, String)>,
    ipv6_addrs: Vec<(String, String)>,
}

#[derive(Default)]
pub(super) struct SetInterfaceState {
    deleted: bool,
    physical: ScopeFacts,
    units: Vec<(String, ScopeFacts)>,
}

impl SetInterfaceState {
    fn scope_mut(&mut self, unit: Option<&str>) -> &mut ScopeFacts {
        match unit {
            None => &mut self.physical,
            Some(unit_id) => {
                if let Some(pos) = self.units.iter().position(|(id, _)| id == unit_id) {
                    &mut self.units[pos].1
                } else {
                    self.units.push((unit_id.to_string(), ScopeFacts::default()));
                    &mut self.units.last_mut().expect("pushed unit").1
                }
            }
        }
    }

    fn existing_scope_mut(&mut self, unit: Option<&str>) -> Option<&mut ScopeFacts> {
        match unit {
            None => Some(&mut self.physical),
            Some(unit_id) => self
                .units
                .iter_mut()
                .find(|(id, _)| id == unit_id)
                .map(|(_, s)| s),
        }
    }

    pub(super) fn apply_block(&mut self, body: &str) {
        for raw in body.lines() {
            let cmd = raw.trim().trim_end_matches(';').trim();
            if cmd.is_empty() || cmd == "!" || cmd.starts_with('#') || cmd.starts_with("//") {
                continue;
            }
            if let Some(rest) = cmd.strip_prefix("set interfaces ") {
                self.apply_set(rest);
            } else if let Some(rest) = cmd.strip_prefix("delete interfaces ") {
                self.apply_delete(rest);
            } else if let Some(rest) = cmd.strip_prefix("deactivate interfaces ") {
                self.apply_activation(rest, true);
            } else if let Some(rest) = cmd.strip_prefix("activate interfaces ") {
                self.apply_activation(rest, false);
            }
        }
    }

    pub(super) fn into_interface_fact(self, if_name: &str) -> Option<InterfaceFact> {
        if self.deleted {
            return None;
        }
        let ipv4_prefix = self
            .physical
            .ipv4_addrs
            .first()
            .or_else(|| self.units.iter().find_map(|(_, u)| u.ipv4_addrs.first()))
            .map(|(_, p)| p.clone());
        let ipv6_prefix = self
            .physical
            .ipv6_addrs
            .first()
            .or_else(|| self.units.iter().find_map(|(_, u)| u.ipv6_addrs.first()))
            .map(|(_, p)| p.clone());
        let vlan = self
            .physical
            .vlan
            .or_else(|| self.units.iter().find_map(|(_, u)| u.vlan));
        let description = self
            .physical
            .description
            .or_else(|| self.units.iter().find_map(|(_, u)| u.description.clone()));
        let shutdown = self.physical.disable
            || self.physical.deactivated
            || self.units.iter().any(|(_, u)| u.disable || u.deactivated);
        Some(InterfaceFact {
            if_name: if_name.trim().to_string(),
            ipv4_prefix,
            ipv6_prefix,
            vlan,
            description,
            shutdown,
            vrf: None,
        })
    }

    fn apply_set(&mut self, rest: &str) {
        let Some(tail) = strip_interface_head(rest) else {
            return;
        };
        self.deleted = false;
        let (unit_opt, sub) = split_unit_scope(tail);
        let scope = self.scope_mut(unit_opt);

        if sub.eq_ignore_ascii_case("disable") {
            scope.disable = true;
        } else if let Some(val) = strip_ignore_case(sub, "description ") {
            let desc = unquote_vendor_value(val);
            if !desc.is_empty() {
                scope.description = Some(desc.to_string());
            }
        } else if let Some(val) = strip_ignore_case(sub, "vlan-id ") {
            scope.vlan = parse_vlan(first_unquoted_token(val));
        } else {
            let tokens: Vec<&str> = sub.split_whitespace().collect();
            if let Some((is_v6, raw_addr)) = extract_set_address(&tokens) {
                let addr = unquote_vendor_value(raw_addr);
                if is_v6 {
                    if let Some(prefix) = parse_ipv6_prefix(addr) {
                        push_unique_addr(&mut scope.ipv6_addrs, addr, prefix);
                    }
                } else if let Some(prefix) = parse_ipv4_prefix(addr) {
                    push_unique_addr(&mut scope.ipv4_addrs, addr, prefix);
                }
            }
        }
    }

    fn apply_activation(&mut self, rest: &str, deactivated: bool) {
        let Some(tail) = strip_interface_head(rest) else {
            return;
        };
        let (unit_opt, sub) = split_unit_scope(tail);
        if !sub.is_empty() || self.deleted {
            return;
        }
        if deactivated {
            self.scope_mut(unit_opt).deactivated = true;
        } else if let Some(scope) = self.existing_scope_mut(unit_opt) {
            scope.deactivated = false;
        }
    }

    fn apply_delete(&mut self, rest: &str) {
        let Some(tail) = strip_interface_head(rest) else {
            return;
        };
        let (unit_opt, sub) = split_unit_scope(tail);
        if unit_opt.is_none() && sub.is_empty() {
            self.physical = ScopeFacts::default();
            self.units.clear();
            self.deleted = true;
            return;
        }
        if let Some(unit_id) = unit_opt
            && sub.is_empty()
        {
            self.units.retain(|(id, _)| id != unit_id);
            return;
        }
        let Some(scope) = self.existing_scope_mut(unit_opt) else {
            return;
        };
        let tokens: Vec<&str> = sub.split_whitespace().collect();
        apply_scope_delete(scope, &tokens);
    }
}

fn apply_scope_delete(scope: &mut ScopeFacts, tokens: &[&str]) {
    match tokens {
        [tok] if tok.eq_ignore_ascii_case("disable") => scope.disable = false,
        [tok, ..] if tok.eq_ignore_ascii_case("description") => scope.description = None,
        [tok, ..] if tok.eq_ignore_ascii_case("vlan-id") => scope.vlan = None,
        [tok] if tok.eq_ignore_ascii_case("family") => {
            scope.ipv4_addrs.clear();
            scope.ipv6_addrs.clear();
        }
        [f, fam] if f.eq_ignore_ascii_case("family") && fam.eq_ignore_ascii_case("inet") => {
            scope.ipv4_addrs.clear();
        }
        [f, fam] if f.eq_ignore_ascii_case("family") && fam.eq_ignore_ascii_case("inet6") => {
            scope.ipv6_addrs.clear();
        }
        [f, fam, a]
            if f.eq_ignore_ascii_case("family")
                && fam.eq_ignore_ascii_case("inet")
                && a.eq_ignore_ascii_case("address") =>
        {
            scope.ipv4_addrs.clear();
        }
        [f, fam, a]
            if f.eq_ignore_ascii_case("family")
                && fam.eq_ignore_ascii_case("inet6")
                && a.eq_ignore_ascii_case("address") =>
        {
            scope.ipv6_addrs.clear();
        }
        [f, fam, a, raw_addr]
            if f.eq_ignore_ascii_case("family")
                && fam.eq_ignore_ascii_case("inet")
                && a.eq_ignore_ascii_case("address") =>
        {
            let target = unquote_vendor_value(raw_addr);
            scope
                .ipv4_addrs
                .retain(|(addr, _)| !same_interface_address(addr, target));
        }
        [f, fam, a, raw_addr]
            if f.eq_ignore_ascii_case("family")
                && fam.eq_ignore_ascii_case("inet6")
                && a.eq_ignore_ascii_case("address") =>
        {
            let target = unquote_vendor_value(raw_addr);
            scope
                .ipv6_addrs
                .retain(|(addr, _)| !same_interface_address(addr, target));
        }
        [a] if a.eq_ignore_ascii_case("address") => {
            scope.ipv4_addrs.clear();
            scope.ipv6_addrs.clear();
        }
        [a, raw_addr] if a.eq_ignore_ascii_case("address") => {
            let target = unquote_vendor_value(raw_addr);
            if target.contains(':') {
                scope
                    .ipv6_addrs
                    .retain(|(addr, _)| !same_interface_address(addr, target));
            } else {
                scope
                    .ipv4_addrs
                    .retain(|(addr, _)| !same_interface_address(addr, target));
            }
        }
        _ => {}
    }
}

fn extract_set_address<'a>(tokens: &[&'a str]) -> Option<(bool, &'a str)> {
    match tokens {
        [a, raw_addr, ..] if a.eq_ignore_ascii_case("address") => {
            Some((unquote_vendor_value(raw_addr).contains(':'), *raw_addr))
        }
        [f, fam, a, raw_addr, ..]
            if f.eq_ignore_ascii_case("family")
                && fam.eq_ignore_ascii_case("inet6")
                && a.eq_ignore_ascii_case("address") =>
        {
            Some((true, *raw_addr))
        }
        [f, fam, a, raw_addr, ..]
            if f.eq_ignore_ascii_case("family")
                && fam.eq_ignore_ascii_case("inet")
                && a.eq_ignore_ascii_case("address") =>
        {
            Some((false, *raw_addr))
        }
        _ => None,
    }
}

fn push_unique_addr(addrs: &mut Vec<(String, String)>, raw_addr: &str, prefix: String) {
    if !addrs
        .iter()
        .any(|(existing, _)| same_interface_address(existing, raw_addr))
    {
        addrs.push((raw_addr.to_string(), prefix));
    }
}

fn same_interface_address(a: &str, b: &str) -> bool {
    if a.eq_ignore_ascii_case(b) {
        return true;
    }
    match (a.split_once('/'), b.split_once('/')) {
        (Some((ip_a, len_a)), Some((ip_b, len_b))) => {
            len_a == len_b
                && matches!(
                    (ip_a.parse::<IpAddr>(), ip_b.parse::<IpAddr>()),
                    (Ok(pa), Ok(pb)) if pa == pb
                )
        }
        _ => false,
    }
}

fn strip_interface_head(rest: &str) -> Option<&str> {
    let trimmed = rest.trim();
    if trimmed.is_empty() {
        return None;
    }
    let (first, after_first) = split_first_token(trimmed);
    if matches!(
        first.to_ascii_lowercase().as_str(),
        "ethernet" | "loopback" | "bonding"
    ) {
        let after_first = after_first.trim_start();
        if after_first.is_empty() {
            return None;
        }
        let (_if_name, tail) = split_first_token(after_first);
        Some(tail.trim_start())
    } else {
        Some(after_first.trim_start())
    }
}

fn split_unit_scope(tail: &str) -> (Option<&str>, &str) {
    let trimmed = tail.trim_start();
    let (first, rest) = split_first_token(trimmed);
    if first.eq_ignore_ascii_case("unit") {
        let rest = rest.trim_start();
        if !rest.is_empty() {
            let (unit_id, sub_tail) = split_first_token(rest);
            return (Some(unit_id), sub_tail.trim_start());
        }
    }
    (None, trimmed)
}

fn split_first_token(input: &str) -> (&str, &str) {
    match input.find(char::is_whitespace) {
        Some(idx) => (&input[..idx], &input[idx..]),
        None => (input, ""),
    }
}
