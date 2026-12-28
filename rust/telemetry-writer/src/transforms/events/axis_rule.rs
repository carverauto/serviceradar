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

//! Zero-allocation port of `ServiceRadar.EventWriter.AxisEventRule`.

use serde_json::Value;
use serviceradar_rule_index::Node;

use super::helpers::severity_name;

pub(super) const LOG_PROVIDER: &str = "axis-camera";
const MESSAGE_PREFIX: &str = "AXIS event: ";

const STATE_KEYS: &[&str] = &[
    "active",
    "tampering",
    "state",
    "logical_state",
    "triggered",
    "alarm",
    "detected",
    "disruption",
    "is_moving",
];

const HIGH_SEVERITY_TOPIC_PATTERNS: &[&str] = &[
    "tampering",
    "sabotage",
    "videoloss",
    "video_loss",
    "storagedisruption",
    "storagefailure",
    "hardwarefailure",
    "fanfailure",
    "temperatureabove",
    "casingopen",
    "shockdetected",
];

const LOW_SEVERITY_TOPIC_PATTERNS: &[&str] = &[
    "motion",
    "vmd",
    "objectanalytics",
    "fenceguard",
    "loiteringguard",
    "crossline",
    "audio",
    "digitalinput",
    "trigger",
    "pir",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum AxisState {
    Active,
    Cleared,
}

impl AxisState {
    fn as_str(self) -> &'static str {
        match self {
            Self::Active => "active",
            Self::Cleared => "cleared",
        }
    }
}

pub(super) struct AxisClassification<'a> {
    pub(super) topic: &'a str,
    pub(super) state: Option<AxisState>,
    pub(super) severity_id: i32,
    pub(super) severity: &'static str,
    pub(super) log_level: &'static str,
}

/// Applies `AxisEventRule.put_classification/1` when an incoming OCSF event
/// comes from `axis-camera` and carries `unmapped.axis_ws_payload.params.notification.topic`.
pub(super) fn classify<'a>(
    log_provider: Option<&str>,
    unmapped: Option<Node<'a>>,
) -> Option<AxisClassification<'a>> {
    if log_provider != Some(LOG_PROVIDER) {
        return None;
    }
    let notification = unmapped?
        .get("axis_ws_payload")?
        .get("params")?
        .get("notification")?;
    let topic = notification.get("topic")?.as_str()?;
    if topic.is_empty() {
        return None;
    }
    let data = notification.get("message").and_then(|m| m.get("data"));
    let state = data.and_then(event_state);
    let severity_id = classify_severity(topic, state);
    Some(AxisClassification {
        topic,
        state,
        severity_id,
        severity: severity_name(severity_id),
        log_level: severity_level(severity_id),
    })
}

/// Formats `AxisEventRule.message/2` directly into `out` without allocating
/// when `out` has capacity.
pub(super) fn format_message<'a>(
    out: &'a mut String,
    topic: &str,
    state: Option<AxisState>,
) -> &'a str {
    out.clear();
    out.push_str(MESSAGE_PREFIX);
    out.push_str(topic);
    if let Some(st) = state {
        out.push_str(" (");
        out.push_str(st.as_str());
        out.push(')');
    }
    out.as_str()
}

fn event_state(data: Node<'_>) -> Option<AxisState> {
    if !data.is_object() {
        return None;
    }
    for &key in STATE_KEYS {
        if let Some(val) = data.get(key)
            && !val.is_null()
        {
            return Some(if is_cleared(val) {
                AxisState::Cleared
            } else {
                AxisState::Active
            });
        }
    }
    None
}

fn is_cleared(node: Node<'_>) -> bool {
    match node.scalar() {
        Some(Value::Bool(false)) => true,
        Some(Value::Number(n)) => n.as_i64() == Some(0) || n.as_u64() == Some(0),
        Some(Value::String(s)) => matches!(
            s.as_str(),
            "0" | "false" | "False" | "FALSE" | "inactive" | "clear"
        ),
        _ => false,
    }
}

fn classify_severity(topic: &str, state: Option<AxisState>) -> i32 {
    if state == Some(AxisState::Cleared) {
        return 1;
    }
    if HIGH_SEVERITY_TOPIC_PATTERNS
        .iter()
        .any(|p| contains_ascii_ignore_case(topic, p))
    {
        return 4;
    }
    if LOW_SEVERITY_TOPIC_PATTERNS
        .iter()
        .any(|p| contains_ascii_ignore_case(topic, p))
    {
        return 2;
    }
    1
}

fn severity_level(severity_id: i32) -> &'static str {
    match severity_id {
        0 => "unknown",
        1 => "informational",
        2 => "low",
        3 => "medium",
        4 => "high",
        5 => "critical",
        6 => "fatal",
        _ => "unknown",
    }
}

#[inline]
fn contains_ascii_ignore_case(haystack: &str, needle: &str) -> bool {
    let h = haystack.as_bytes();
    let n = needle.as_bytes();
    if n.len() > h.len() {
        return false;
    }
    h.windows(n.len()).any(|w| w.eq_ignore_ascii_case(n))
}
