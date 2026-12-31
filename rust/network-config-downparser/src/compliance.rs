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

/// Evaluate rules against verbatim configuration text and parsed stanzas.
#[must_use]
pub fn evaluate_compliance(
    body: &str,
    stanzas: &[ConfigStanza],
    rules: &[ComplianceRule],
) -> ComplianceEvaluation {
    let mut findings = Vec::with_capacity(rules.len());
    let mut passed_count = 0u32;
    let mut failed_count = 0u32;

    for rule in rules {
        let finding = evaluate_rule(body, stanzas, rule);
        if finding.passed {
            passed_count += 1;
        } else {
            failed_count += 1;
        }
        findings.push(finding);
    }

    ComplianceEvaluation {
        status: if failed_count == 0 {
            "compliant".to_string()
        } else {
            "non_compliant".to_string()
        },
        passed_count,
        failed_count,
        findings,
    }
}

fn evaluate_rule(body: &str, stanzas: &[ConfigStanza], rule: &ComplianceRule) -> ComplianceFinding {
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
            let (passed, hit_line, hit_text) = eval_block(&stanza.body, stanza.line_start, rule);
            if !passed {
                return ComplianceFinding {
                    rule_id: rule.id.clone(),
                    title: rule.title.clone(),
                    severity: rule.severity.clone(),
                    passed: false,
                    stanza_key: Some(stanza.stanza_key.clone()),
                    line_start: hit_line.or(Some(stanza.line_start)),
                    line_end: hit_line.or(Some(stanza.line_end)),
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

    let (passed, hit_line, hit_text) = eval_block(body, 1, rule);
    ComplianceFinding {
        rule_id: rule.id.clone(),
        title: rule.title.clone(),
        severity: rule.severity.clone(),
        passed,
        stanza_key: None,
        line_start: hit_line,
        line_end: hit_line,
        matched_text: hit_text,
        remediation: if passed {
            None
        } else {
            rule.remediation.clone()
        },
    }
}

fn eval_block(
    text: &str,
    base_line: i32,
    rule: &ComplianceRule,
) -> (bool, Option<i32>, Option<String>) {
    let matches: Vec<Option<(i32, String)>> = rule
        .patterns
        .iter()
        .map(|pattern| find_pattern_match(text, base_line, &rule.match_kind, pattern))
        .collect();

    let first_hit = matches.iter().find_map(|m| m.clone());
    let all_matched = matches.iter().all(Option::is_some);
    let any_matched = matches.iter().any(Option::is_some);

    let mode = rule.mode.as_str();
    let passed = match (rule.requirement.as_str(), mode) {
        ("required", "all") => all_matched,
        ("required", "any") => any_matched,
        ("required", "none") => !any_matched,
        ("forbidden", "all") => !all_matched,
        ("forbidden", "any") | ("forbidden", "none") => !any_matched,
        _ => false,
    };

    if passed {
        (true, None, None)
    } else if let Some((line_no, line_text)) = first_hit {
        (false, Some(line_no), Some(line_text))
    } else {
        (false, None, None)
    }
}

fn find_pattern_match(
    text: &str,
    base_line: i32,
    match_kind: &str,
    pattern: &str,
) -> Option<(i32, String)> {
    match match_kind {
        "whole_line" => {
            let expected = pattern.trim();
            for (idx, line) in text.lines().enumerate() {
                if line.trim() == expected {
                    return Some((base_line + idx as i32, line.trim().to_string()));
                }
            }
            None
        }
        "literal" => {
            for (idx, line) in text.lines().enumerate() {
                if line.contains(pattern) {
                    return Some((base_line + idx as i32, line.trim().to_string()));
                }
            }
            None
        }
        "regex" => {
            let re = Regex::new(pattern).ok()?;
            for (idx, line) in text.lines().enumerate() {
                if re.is_match(line) {
                    return Some((base_line + idx as i32, line.trim().to_string()));
                }
            }
            None
        }
        _ => None,
    }
}
