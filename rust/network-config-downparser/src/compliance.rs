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

//! Declarative compliance rule matcher supporting full-config and stanza-scoped
//! evaluation with `required`/`forbidden`, `all`/`any`/`none`, CLI matching
//! (`whole_line`/`literal`/`regex`), and YANG JSON path assertions.

#[path = "compliance_yang.rs"]
mod compliance_yang;

use crate::stanzas::ConfigStanza;
use compliance_yang::{Cidr, eval_yang_block, is_yang_kind, validate_yang_rule};
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// One declarative compliance rule supplied by a policy pack.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ComplianceRule {
    pub id: String,
    pub title: String,
    pub severity: String,
    pub scope: String,
    pub stanza_kind: Option<String>,
    pub requirement: String,
    pub mode: String,
    pub match_kind: String,
    pub patterns: Vec<String>,
    pub remediation: Option<String>,
    #[serde(default)]
    pub yang_path: Option<String>,
    #[serde(default)]
    pub value: Option<Value>,
    #[serde(default)]
    pub target_stanza_paths: Option<Vec<String>>,
}

/// Evaluation result for a single compliance rule.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ComplianceFinding {
    pub rule_id: String,
    pub title: String,
    pub severity: String,
    pub passed: bool,
    pub stanza_key: Option<String>,
    pub line_start: Option<i32>,
    pub line_end: Option<i32>,
    pub matched_text: Option<String>,
    pub remediation: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub yang_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub actual_value: Option<Value>,
}

/// Aggregate verdict across all rules in a policy pack.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ComplianceEvaluation {
    pub status: String,
    pub passed_count: u32,
    pub failed_count: u32,
    pub findings: Vec<ComplianceFinding>,
}

enum CompiledPattern {
    WholeLine(String),
    Literal(String),
    Regex(Regex),
    Cidr(Cidr),
}

struct ValidatedRule<'a> {
    rule: &'a ComplianceRule,
    patterns: Vec<CompiledPattern>,
    canonical_yang_path: Option<String>,
}

fn validate_rule(rule: &ComplianceRule) -> Result<ValidatedRule<'_>, String> {
    if rule.id.trim().is_empty() {
        return Err("compliance rule is missing id".to_string());
    }
    match rule.scope.as_str() {
        "full" => {}
        "stanza" => {
            if rule
                .stanza_kind
                .as_deref()
                .map(str::trim)
                .is_none_or(str::is_empty)
            {
                return Err(format!(
                    "compliance rule '{}' with scope 'stanza' requires stanza_kind",
                    rule.id
                ));
            }
        }
        other => {
            return Err(format!(
                "compliance rule '{}' has invalid scope '{other}'",
                rule.id
            ));
        }
    }
    if !matches!(rule.requirement.as_str(), "required" | "forbidden") {
        return Err(format!(
            "compliance rule '{}' has invalid requirement '{}'",
            rule.id, rule.requirement
        ));
    }
    if !matches!(rule.mode.as_str(), "all" | "any" | "none") {
        return Err(format!(
            "compliance rule '{}' has invalid mode '{}'",
            rule.id, rule.mode
        ));
    }
    if is_yang_kind(&rule.match_kind) {
        return validate_yang_rule(rule);
    }
    if rule.patterns.is_empty() {
        return Err(format!(
            "compliance rule '{}' must declare at least one pattern",
            rule.id
        ));
    }
    let mut compiled = Vec::with_capacity(rule.patterns.len());
    for pattern in &rule.patterns {
        if pattern.trim().is_empty() {
            return Err(format!(
                "compliance rule '{}' contains an empty pattern",
                rule.id
            ));
        }
        compiled.push(match rule.match_kind.as_str() {
            "whole_line" => CompiledPattern::WholeLine(pattern.trim().to_string()),
            "literal" => CompiledPattern::Literal(pattern.clone()),
            "regex" => CompiledPattern::Regex(compile_regex(&rule.id, pattern)?),
            other => {
                return Err(format!(
                    "compliance rule '{}' has invalid match_kind '{other}'",
                    rule.id
                ));
            }
        });
    }
    Ok(ValidatedRule {
        rule,
        patterns: compiled,
        canonical_yang_path: None,
    })
}

fn compile_regex(rule_id: &str, pattern: &str) -> Result<Regex, String> {
    Regex::new(pattern)
        .map_err(|err| format!("compliance rule '{rule_id}' has invalid regex '{pattern}': {err}"))
}

/// Evaluate rules against verbatim configuration text and parsed stanzas.
/// Fails with `Err` if any rule has an invalid scope, requirement, mode,
/// match kind, or malformed regex/CIDR pattern.
pub fn evaluate_compliance(
    body: &str,
    stanzas: &[ConfigStanza],
    rules: &[ComplianceRule],
) -> Result<ComplianceEvaluation, String> {
    let validated: Vec<ValidatedRule<'_>> =
        rules.iter().map(validate_rule).collect::<Result<_, _>>()?;
    let mut findings = Vec::with_capacity(validated.len());
    let (mut passed_count, mut failed_count) = (0u32, 0u32);
    for vrule in &validated {
        let finding = evaluate_rule(body, stanzas, vrule);
        if finding.passed {
            passed_count += 1;
        } else {
            failed_count += 1;
        }
        findings.push(finding);
    }
    Ok(ComplianceEvaluation {
        status: if failed_count == 0 {
            "compliant"
        } else {
            "non_compliant"
        }
        .to_string(),
        passed_count,
        failed_count,
        findings,
    })
}

fn make_finding(
    vrule: &ValidatedRule<'_>,
    passed: bool,
    stanza_key: Option<String>,
    line_start: Option<i32>,
    line_end: Option<i32>,
    matched_text: Option<String>,
    actual_value: Option<Value>,
) -> ComplianceFinding {
    let rule = vrule.rule;
    ComplianceFinding {
        rule_id: rule.id.clone(),
        title: rule.title.clone(),
        severity: rule.severity.clone(),
        passed,
        stanza_key,
        line_start,
        line_end,
        matched_text,
        remediation: (!passed).then(|| rule.remediation.clone()).flatten(),
        yang_path: vrule.canonical_yang_path.clone(),
        actual_value,
    }
}

fn evaluate_rule(
    body: &str,
    stanzas: &[ConfigStanza],
    vrule: &ValidatedRule<'_>,
) -> ComplianceFinding {
    let rule = vrule.rule;
    if rule.scope == "stanza" {
        let kind = rule.stanza_kind.as_deref().unwrap_or("");
        let matching: Vec<&ConfigStanza> = stanzas
            .iter()
            .filter(|s| {
                s.stanza_kind == kind
                    && rule.target_stanza_paths.as_ref().is_none_or(|allowed| {
                        s.yang_path
                            .as_deref()
                            .is_some_and(|yp| allowed.iter().any(|p| p == yp))
                    })
            })
            .collect();
        if matching.is_empty() {
            return make_finding(
                vrule,
                rule.requirement == "forbidden",
                None,
                None,
                None,
                None,
                None,
            );
        }
        for stanza in matching {
            let join_continuations = is_routeros_stanza(stanza);
            let (passed, hit_start, hit_end, hit_text, actual_val) =
                eval_block(&stanza.body, stanza.line_start, vrule, join_continuations);
            if !passed {
                return make_finding(
                    vrule,
                    false,
                    Some(stanza.stanza_key.clone()),
                    hit_start.or(Some(stanza.line_start)),
                    hit_end.or(Some(stanza.line_end)),
                    hit_text,
                    actual_val,
                );
            }
        }
        return make_finding(vrule, true, None, None, None, None, None);
    }

    let join_continuations = stanzas.iter().any(is_routeros_stanza);
    let (passed, hit_start, hit_end, hit_text, actual_val) =
        eval_block(body, 1, vrule, join_continuations);
    make_finding(
        vrule, passed, None, hit_start, hit_end, hit_text, actual_val,
    )
}

fn evaluate_requirement_mode(requirement: &str, mode: &str, all: bool, any: bool) -> bool {
    match (requirement, mode) {
        ("required", "all") => all,
        ("required", "any") => any,
        ("required", "none") | ("forbidden", "any" | "none") => !any,
        ("forbidden", "all") => !all,
        _ => false,
    }
}

fn is_routeros_stanza(stanza: &ConfigStanza) -> bool {
    stanza.facts_json.contains("\"mikrotik_routeros\"")
}

fn eval_block(
    text: &str,
    base_line: i32,
    vrule: &ValidatedRule<'_>,
    join_continuations: bool,
) -> (
    bool,
    Option<i32>,
    Option<i32>,
    Option<String>,
    Option<Value>,
) {
    if is_yang_kind(&vrule.rule.match_kind) {
        return eval_yang_block(text, base_line, vrule);
    }
    let logical = if join_continuations {
        build_logical_lines(text, base_line)
    } else {
        text.lines()
            .enumerate()
            .map(|(idx, line)| {
                (
                    base_line + idx as i32,
                    base_line + idx as i32,
                    line.to_string(),
                )
            })
            .collect()
    };

    let matches: Vec<Option<(i32, i32, String)>> = vrule
        .patterns
        .iter()
        .map(|pattern| find_pattern_match(&logical, pattern))
        .collect();
    let first_hit = matches.iter().find_map(Clone::clone);
    let all = matches.iter().all(Option::is_some);
    let any = matches.iter().any(Option::is_some);
    let passed = evaluate_requirement_mode(&vrule.rule.requirement, &vrule.rule.mode, all, any);
    if passed {
        (true, None, None, None, None)
    } else if let Some((line_start, line_end, line_text)) = first_hit {
        (
            false,
            Some(line_start),
            Some(line_end),
            Some(line_text),
            None,
        )
    } else {
        (false, None, None, None, None)
    }
}

fn build_logical_lines(text: &str, base_line: i32) -> Vec<(i32, i32, String)> {
    let mut out = Vec::new();
    let mut buf = String::new();
    let mut start_line = base_line;
    let mut in_cont = false;

    for (idx, raw) in text.lines().enumerate() {
        let cur_line = base_line + idx as i32;
        let trimmed_end = raw.trim_end();
        let has_cont = trimmed_end.ends_with('\\');
        let piece = if has_cont {
            trimmed_end[..trimmed_end.len() - 1].trim_end()
        } else {
            trimmed_end
        };

        if in_cont {
            let cont_piece = piece.trim_start();
            if !cont_piece.is_empty() {
                if !buf.is_empty() {
                    buf.push(' ');
                }
                buf.push_str(cont_piece);
            }
        } else {
            start_line = cur_line;
            buf.clear();
            buf.push_str(piece);
        }

        if has_cont {
            in_cont = true;
        } else {
            in_cont = false;
            out.push((start_line, cur_line, std::mem::take(&mut buf)));
        }
    }

    if in_cont {
        let last_line = base_line + text.lines().count().saturating_sub(1) as i32;
        out.push((start_line, last_line, buf));
    }

    out
}

fn find_pattern_match(
    lines: &[(i32, i32, String)],
    pattern: &CompiledPattern,
) -> Option<(i32, i32, String)> {
    for (start, end, line) in lines {
        let hit = match pattern {
            CompiledPattern::WholeLine(exp) => line.trim() == exp.as_str(),
            CompiledPattern::Literal(needle) => line.contains(needle.as_str()),
            CompiledPattern::Regex(re) => re.is_match(line),
            CompiledPattern::Cidr(_) => false,
        };
        if hit {
            return Some((*start, *end, line.trim().to_string()));
        }
    }
    None
}
