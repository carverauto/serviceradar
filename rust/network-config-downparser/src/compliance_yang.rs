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

//! YANG/JSON path compliance helpers for `crate::compliance`.

use crate::exact_json::parse_exact_json;
use crate::yang::canonicalize_json_value;
use crate::yang_path::{format_segments, parse_yang_path};
use crate::yang_snapshot::{PathLookup, resolve_yang_path_in_doc, split_optional_origin};
use serde_json::Value;
use std::net::IpAddr;

use super::{
    CompiledPattern, ComplianceRule, ValidatedRule, compile_regex, evaluate_requirement_mode,
};

#[derive(Clone, Copy)]
pub(super) enum Cidr {
    V4(u32, u8),
    V6(u128, u8),
}

impl Cidr {
    pub(super) fn parse(raw: &str) -> Option<Self> {
        let (addr, len_s) = raw.trim().split_once('/')?;
        let p: u8 = len_s.parse().ok()?;
        match addr.parse::<IpAddr>().ok()? {
            IpAddr::V4(ip) if p <= 32 => {
                let m = if p == 0 { 0 } else { u32::MAX << (32 - p) };
                Some(Self::V4(u32::from(ip) & m, p))
            }
            IpAddr::V6(ip) if p <= 128 => {
                let m = if p == 0 { 0 } else { u128::MAX << (128 - p) };
                Some(Self::V6(u128::from(ip) & m, p))
            }
            _ => None,
        }
    }

    pub(super) fn matches(self, candidate: &str) -> bool {
        match (self, Self::parse(candidate)) {
            (Self::V4(en, el), Some(Self::V4(an, al))) => {
                let m = if el == 0 { 0 } else { u32::MAX << (32 - el) };
                al >= el && (an & m) == en
            }
            (Self::V6(en, el), Some(Self::V6(an, al))) => {
                let m = if el == 0 { 0 } else { u128::MAX << (128 - el) };
                al >= el && (an & m) == en
            }
            _ => false,
        }
    }
}

pub(super) fn is_yang_kind(kind: &str) -> bool {
    matches!(
        kind,
        "yang_path_exists"
            | "yang_path_absent"
            | "yang_path_equals"
            | "yang_path_regex"
            | "yang_path_cidr"
    )
}

pub(super) fn validate_yang_rule(rule: &ComplianceRule) -> Result<ValidatedRule<'_>, String> {
    let raw_path = rule
        .yang_path
        .as_deref()
        .map(str::trim)
        .filter(|p| !p.is_empty())
        .ok_or_else(|| {
            format!(
                "compliance rule '{}' with match_kind '{}' requires a valid yang_path",
                rule.id, rule.match_kind
            )
        })?;
    let (opt_origin, rel_path) = split_optional_origin(raw_path);
    let parsed_segs = parse_yang_path(rel_path).map_err(|err| {
        format!(
            "compliance rule '{}' has invalid yang_path '{}': {err}",
            rule.id, raw_path
        )
    })?;
    let canonical_rel = format_segments(&parsed_segs);
    let canonical_yang_path = Some(match opt_origin {
        Some(o) => format!("{o}:{canonical_rel}"),
        None => canonical_rel,
    });
    let mut patterns = Vec::new();
    match rule.match_kind.as_str() {
        "yang_path_exists" | "yang_path_absent" => {}
        "yang_path_equals" if rule.value.is_some() => {}
        "yang_path_equals" => return Err(format!("compliance rule '{}' requires value", rule.id)),
        "yang_path_regex" => {
            if rule.patterns.is_empty() {
                return Err(format!(
                    "compliance rule '{}' must declare at least one pattern",
                    rule.id
                ));
            }
            for pat in &rule.patterns {
                if pat.trim().is_empty() {
                    return Err(format!(
                        "compliance rule '{}' contains an empty pattern",
                        rule.id
                    ));
                }
                patterns.push(CompiledPattern::Regex(compile_regex(&rule.id, pat)?));
            }
        }
        "yang_path_cidr" => {
            let sources: Vec<&str> = if !rule.patterns.is_empty() {
                rule.patterns.iter().map(String::as_str).collect()
            } else if let Some(s) = rule.value.as_ref().and_then(Value::as_str) {
                vec![s]
            } else {
                return Err(format!(
                    "compliance rule '{}' requires a CIDR pattern or string value",
                    rule.id
                ));
            };
            for raw in sources {
                patterns.push(CompiledPattern::Cidr(Cidr::parse(raw).ok_or_else(
                    || format!("compliance rule '{}' has invalid CIDR '{raw}'", rule.id),
                )?));
            }
        }
        _ => unreachable!(),
    }
    Ok(ValidatedRule {
        rule,
        patterns,
        canonical_yang_path,
    })
}

pub(super) fn eval_yang_block(
    text: &str,
    base_line: i32,
    vrule: &ValidatedRule<'_>,
) -> (
    bool,
    Option<i32>,
    Option<i32>,
    Option<String>,
    Option<Value>,
) {
    let Ok(exact_root) = parse_exact_json(text) else {
        return (
            false,
            Some(base_line),
            Some(base_line),
            Some("invalid JSON body".to_string()),
            None,
        );
    };
    let root = exact_root.to_serde_value();
    let resolved =
        match resolve_yang_path_in_doc(&root, vrule.canonical_yang_path.as_deref().unwrap_or("")) {
            PathLookup::Found(v) => Some(v),
            PathLookup::Absent => None,
            PathLookup::Ambiguous(msg) => {
                return (false, Some(base_line), Some(base_line), Some(msg), None);
            }
        };
    let passed = match vrule.rule.match_kind.as_str() {
        "yang_path_exists" => {
            let matched = resolved.as_ref().is_some_and(|v| !v.is_null());
            evaluate_requirement_mode(&vrule.rule.requirement, &vrule.rule.mode, matched, matched)
        }
        "yang_path_absent" => {
            let matched = resolved.as_ref().is_none_or(Value::is_null);
            evaluate_requirement_mode(&vrule.rule.requirement, &vrule.rule.mode, matched, matched)
        }
        "yang_path_equals" => {
            let matched = matches!(
                (resolved.as_ref(), vrule.rule.value.as_ref()),
                (Some(a), Some(e)) if canonicalize_json_value(a) == canonicalize_json_value(e)
            );
            evaluate_requirement_mode(&vrule.rule.requirement, &vrule.rule.mode, matched, matched)
        }
        "yang_path_regex" | "yang_path_cidr" => {
            let Some(s) = resolved.as_ref().and_then(Value::as_str) else {
                let p = evaluate_requirement_mode(
                    &vrule.rule.requirement,
                    &vrule.rule.mode,
                    false,
                    false,
                );
                return if p {
                    (true, None, None, None, resolved)
                } else {
                    (
                        false,
                        Some(base_line),
                        Some(base_line),
                        resolved.as_ref().map(Value::to_string),
                        resolved,
                    )
                };
            };
            let flags: Vec<bool> = vrule
                .patterns
                .iter()
                .map(|p| match p {
                    CompiledPattern::Regex(re) => re.is_match(s),
                    CompiledPattern::Cidr(c) => c.matches(s),
                    _ => false,
                })
                .collect();
            evaluate_requirement_mode(
                &vrule.rule.requirement,
                &vrule.rule.mode,
                flags.iter().all(|f| *f),
                flags.iter().any(|f| *f),
            )
        }
        _ => false,
    };
    if passed {
        (true, None, None, None, resolved)
    } else {
        (
            false,
            Some(base_line),
            Some(base_line),
            resolved.as_ref().map(Value::to_string),
            resolved,
        )
    }
}
