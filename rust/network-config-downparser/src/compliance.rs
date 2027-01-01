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
//! evaluation with `required`/`forbidden`, `all`/`any`/`none`, and
//! `whole_line`/`literal`/`regex` matching.

use crate::stanzas::ConfigStanza;
use regex::Regex;
use serde::{Deserialize, Serialize};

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
}

struct ValidatedRule<'a> {
    rule: &'a ComplianceRule,
    patterns: Vec<CompiledPattern>,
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
        match rule.match_kind.as_str() {
            "whole_line" => compiled.push(CompiledPattern::WholeLine(pattern.trim().to_string())),
            "literal" => compiled.push(CompiledPattern::Literal(pattern.clone())),
            "regex" => {
                let re = Regex::new(pattern).map_err(|err| {
                    format!(
                        "compliance rule '{}' has invalid regex '{}': {err}",
                        rule.id, pattern
                    )
                })?;
                compiled.push(CompiledPattern::Regex(re));
            }
            other => {
                return Err(format!(
                    "compliance rule '{}' has invalid match_kind '{other}'",
                    rule.id
                ));
            }
        }
    }

    Ok(ValidatedRule {
        rule,
        patterns: compiled,
    })
}

/// Evaluate rules against verbatim configuration text and parsed stanzas.
/// Fails with `Err` if any rule has an invalid scope, requirement, mode,
/// match kind, or malformed regex pattern.
pub fn evaluate_compliance(
    body: &str,
    stanzas: &[ConfigStanza],
    rules: &[ComplianceRule],
) -> Result<ComplianceEvaluation, String> {
    let validated: Vec<ValidatedRule<'_>> = rules
        .iter()
        .map(validate_rule)
        .collect::<Result<Vec<_>, _>>()?;

    let mut findings = Vec::with_capacity(validated.len());
    let mut passed_count = 0u32;
    let mut failed_count = 0u32;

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
            "compliant".to_string()
        } else {
            "non_compliant".to_string()
        },
        passed_count,
        failed_count,
        findings,
    })
}

fn evaluate_rule(
    body: &str,
    stanzas: &[ConfigStanza],
    vrule: &ValidatedRule<'_>,
) -> ComplianceFinding {
    let rule = vrule.rule;
    if rule.scope == "stanza" {
        let target_kind = rule.stanza_kind.as_deref().unwrap_or("");
        let matching_stanzas: Vec<&ConfigStanza> = stanzas
            .iter()
            .filter(|s| s.stanza_kind == target_kind)
            .collect();

        if matching_stanzas.is_empty() {
            let passed = rule.requirement == "forbidden";
            return ComplianceFinding {
                rule_id: rule.id.clone(),
                title: rule.title.clone(),
                severity: rule.severity.clone(),
                passed,
                stanza_key: None,
                line_start: None,
                line_end: None,
                matched_text: None,
                remediation: if passed {
                    None
                } else {
                    rule.remediation.clone()
                },
            };
        }

        for stanza in matching_stanzas {
            let join_continuations = is_routeros_stanza(stanza);
            let (passed, hit_start, hit_end, hit_text) =
                eval_block(&stanza.body, stanza.line_start, vrule, join_continuations);
            if !passed {
                return ComplianceFinding {
                    rule_id: rule.id.clone(),
                    title: rule.title.clone(),
                    severity: rule.severity.clone(),
                    passed: false,
                    stanza_key: Some(stanza.stanza_key.clone()),
                    line_start: hit_start.or(Some(stanza.line_start)),
                    line_end: hit_end.or(Some(stanza.line_end)),
                    matched_text: hit_text,
                    remediation: rule.remediation.clone(),
                };
            }
        }

        return ComplianceFinding {
            rule_id: rule.id.clone(),
            title: rule.title.clone(),
            severity: rule.severity.clone(),
            passed: true,
            stanza_key: None,
            line_start: None,
            line_end: None,
            matched_text: None,
            remediation: None,
        };
    }

    let join_continuations = stanzas.iter().any(is_routeros_stanza);
    let (passed, hit_start, hit_end, hit_text) = eval_block(body, 1, vrule, join_continuations);
    ComplianceFinding {
        rule_id: rule.id.clone(),
        title: rule.title.clone(),
        severity: rule.severity.clone(),
        passed,
        stanza_key: None,
        line_start: hit_start,
        line_end: hit_end,
        matched_text: hit_text,
        remediation: if passed {
            None
        } else {
            rule.remediation.clone()
        },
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
) -> (bool, Option<i32>, Option<i32>, Option<String>) {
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

    let first_hit = matches.iter().find_map(|m| m.clone());
    let all_matched = matches.iter().all(Option::is_some);
    let any_matched = matches.iter().any(Option::is_some);

    let passed = match (vrule.rule.requirement.as_str(), vrule.rule.mode.as_str()) {
        ("required", "all") => all_matched,
        ("required", "any") => any_matched,
        ("required", "none") => !any_matched,
        ("forbidden", "all") => !all_matched,
        ("forbidden", "any") | ("forbidden", "none") => !any_matched,
        _ => false,
    };

    if passed {
        (true, None, None, None)
    } else if let Some((line_start, line_end, line_text)) = first_hit {
        (false, Some(line_start), Some(line_end), Some(line_text))
    } else {
        (false, None, None, None)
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
    match pattern {
        CompiledPattern::WholeLine(expected) => {
            for (start, end, line) in lines {
                if line.trim() == expected.as_str() {
                    return Some((*start, *end, line.trim().to_string()));
                }
            }
            None
        }
        CompiledPattern::Literal(needle) => {
            for (start, end, line) in lines {
                if line.contains(needle.as_str()) {
                    return Some((*start, *end, line.trim().to_string()));
                }
            }
            None
        }
        CompiledPattern::Regex(re) => {
            for (start, end, line) in lines {
                if re.is_match(line) {
                    return Some((*start, *end, line.trim().to_string()));
                }
            }
            None
        }
    }
}
