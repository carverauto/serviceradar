// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! Trivy report severity derivation: summary counts first, then the nested
//! report summary, then counts of individual findings.

use serde_json::{Map, Value};

const SUMMARY_KEYS: [[&str; 3]; 6] = [
    ["criticalCount", "critical", "critical_count"],
    ["highCount", "high", "high_count"],
    ["mediumCount", "medium", "medium_count"],
    ["lowCount", "low", "low_count"],
    ["noneCount", "none", "none_count"],
    ["unknownCount", "unknown", "unknown_count"],
];

const CRITICAL: usize = 0;
const HIGH: usize = 1;
const MEDIUM: usize = 2;
const LOW: usize = 3;
const INFORMATIONAL: usize = 4;
const UNKNOWN: usize = 5;

type Counts = [u64; 6];

fn parse_count(v: Option<&Value>) -> u64 {
    match v {
        Some(Value::Number(n)) => n
            .as_u64()
            .or_else(|| n.as_f64().filter(|f| *f > 0.0).map(|f| f as u64))
            .unwrap_or(0),
        Some(Value::String(s)) => {
            let digits = s.strip_prefix('+').unwrap_or(s);
            let end = digits
                .find(|c: char| !c.is_ascii_digit())
                .unwrap_or(digits.len());
            match digits[..end].parse::<u64>() {
                Ok(n) => n,
                Err(_) if end > 0 => u64::MAX,
                Err(_) => 0,
            }
        }
        _ => 0,
    }
}

fn non_empty_object(v: Option<&Value>) -> Option<&Map<String, Value>> {
    v.and_then(Value::as_object).filter(|m| !m.is_empty())
}

fn summary_counts(payload: &Value) -> Counts {
    let summary = non_empty_object(payload.get("summary")).or_else(|| {
        payload
            .pointer("/report/report/summary")
            .and_then(Value::as_object)
    });
    let mut counts = [0u64; 6];
    if let Some(summary) = summary {
        for (slot, keys) in counts.iter_mut().zip(SUMMARY_KEYS.iter()) {
            *slot = keys
                .iter()
                .map(|k| parse_count(summary.get(*k)))
                .find(|&c| c > 0)
                .unwrap_or(0);
        }
    }
    counts
}

fn severity_level(v: Option<&Value>) -> usize {
    let level = v
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_ascii_lowercase);
    match level.as_deref() {
        Some("critical") => CRITICAL,
        Some("high") => HIGH,
        Some("medium") => MEDIUM,
        Some("low") => LOW,
        Some("none" | "info" | "informational") => INFORMATIONAL,
        _ => UNKNOWN,
    }
}

fn check_failed(success: Option<&Value>) -> bool {
    match success {
        Some(Value::Bool(b)) => !b,
        Some(Value::String(s)) => s == "false",
        Some(Value::Number(n)) => n.as_i64() == Some(0),
        _ => false,
    }
}

fn finding_counts(payload: &Value) -> Counts {
    let mut counts = [0u64; 6];
    let Some(report) = payload.pointer("/report/report").and_then(Value::as_object) else {
        return counts;
    };
    for kind in ["checks", "vulnerabilities", "secrets"] {
        let Some(findings) = report.get(kind).and_then(Value::as_array) else {
            continue;
        };
        for finding in findings.iter().filter_map(Value::as_object) {
            if kind == "checks" && !check_failed(finding.get("success")) {
                continue;
            }
            let slot = &mut counts[severity_level(finding.get("severity"))];
            *slot = slot.saturating_add(1);
        }
    }
    counts
}

fn total(counts: &Counts) -> u64 {
    counts.iter().fold(0u64, |acc, &c| acc.saturating_add(c))
}

/// Returns the OCSF severity id and the finding total (saturated to `u32`).
/// A report without findings is informational (1); unknown (0) is reported
/// only when every counted finding has an unknown severity.
pub(super) fn trivy_severity(payload: &Value) -> (i32, u32) {
    let summary = summary_counts(payload);
    let counts = if total(&summary) > 0 {
        summary
    } else {
        finding_counts(payload)
    };
    let sum = total(&counts);
    let severity_id = if sum == 0 {
        1
    } else if counts[CRITICAL] > 0 {
        5
    } else if counts[HIGH] > 0 {
        4
    } else if counts[MEDIUM] > 0 {
        3
    } else if counts[LOW] > 0 {
        2
    } else if counts[INFORMATIONAL] > 0 {
        1
    } else {
        0
    };
    (severity_id, u32::try_from(sum).unwrap_or(u32::MAX))
}
