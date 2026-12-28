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

use crate::transforms::logs::wire::{
    AnyValueField as Value, WIRE_LEN_DELIM, WireReader, last_any_value, read_otlp_kv,
};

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

// This view never materializes the report document. Skipping a nested value
// advances by its protobuf length, including for large evidence arrays.
#[derive(Clone, Copy, Default)]
pub(super) struct Fields<'a>(pub(super) &'a [u8]);

impl<'a> Fields<'a> {
    fn get(self, name: &str) -> Option<Value<'a>> {
        let mut r = WireReader::new(self.0);
        while let Some((1, WIRE_LEN_DELIM)) = r.next_tag().ok()? {
            let (key, value) = read_otlp_kv(r.read_len_delimited().ok()?).ok()?;
            if key == name {
                return last_any_value(value?).ok()?;
            }
        }
        None
    }

    pub(super) fn text(self, name: &str) -> Option<&'a str> {
        match self.get(name) {
            Some(Value::Str(s)) => Some(s),
            _ => None,
        }
    }

    pub(super) fn fields(self, name: &str) -> Self {
        match self.get(name) {
            Some(Value::KvList(bytes)) => Self(bytes),
            _ => Self::default(),
        }
    }

    pub(super) fn valid_report(self) -> bool {
        matches!(self.get("report"), Some(Value::KvList(_)))
            && self
                .text("report_kind")
                .is_some_and(|kind| !kind.trim().is_empty())
    }
}

fn parse_count(v: Option<Value<'_>>) -> u64 {
    match v {
        Some(Value::Int(i)) => i.max(0) as u64,
        Some(Value::Double(v)) => v as u64,
        Some(Value::Str(s)) => {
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

fn summary_counts(payload: Fields<'_>) -> Counts {
    let mut summary = payload.fields("summary");
    if summary.0.is_empty() {
        summary = payload.fields("report").fields("report").fields("summary");
    }
    let mut counts = [0; 6];
    for (slot, keys) in counts.iter_mut().zip(&SUMMARY_KEYS) {
        *slot = keys
            .iter()
            .map(|key| parse_count(summary.get(key)))
            .find(|&n| n > 0)
            .unwrap_or(0);
    }
    counts
}

fn severity_level(s: &str) -> usize {
    let s = s.trim();
    [
        "critical",
        "high",
        "medium",
        "low",
        "none",
        "info",
        "informational",
    ]
    .iter()
    .position(|level| s.eq_ignore_ascii_case(level))
    .map_or(UNKNOWN, |i| i.min(INFORMATIONAL))
}

fn finding_counts(payload: Fields<'_>) -> Counts {
    let mut counts = [0u64; 6];
    let report = payload.fields("report").fields("report");
    for kind in ["checks", "vulnerabilities", "secrets"] {
        let Some(Value::Array(rows)) = report.get(kind) else {
            continue;
        };
        let mut r = WireReader::new(rows);
        // The log projection validates all nested fields before dispatch.
        while let Ok(Some((1, WIRE_LEN_DELIM))) = r.next_tag() {
            let Ok(raw) = r.read_len_delimited() else {
                break;
            };
            let Ok(Some(Value::KvList(bytes))) = last_any_value(raw) else {
                continue;
            };
            let row = Fields(bytes);
            if kind == "checks"
                && !matches!(
                    row.get("success"),
                    Some(Value::Bool(false) | Value::Int(0) | Value::Str("false"))
                )
            {
                continue;
            }
            let slot = &mut counts[severity_level(row.text("severity").unwrap_or_default())];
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
pub(super) fn trivy_severity(payload: Fields<'_>) -> (i32, u32) {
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
