//! Compiled and uncompiled predicate matching helpers and field collection.

use crate::Node;
use std::collections::BTreeSet;

use serde_json::{Map, Value};

use super::MATCH_KEYS;

#[derive(Debug)]
pub(crate) struct CompiledPredicates {
    body_contains: Option<String>,
}

impl CompiledPredicates {
    pub(crate) fn compile(clause: &Map<String, Value>) -> Self {
        let body_contains = clause
            .get("body_contains")
            .and_then(Value::as_str)
            .map(|text| text.chars().flat_map(char::to_lowercase).collect());
        Self { body_contains }
    }
}

fn contains_lowercase(text: &str, needle: impl Iterator<Item = char> + Clone) -> bool {
    let mut chars = text.chars().flat_map(char::to_lowercase);
    loop {
        let mut suffix = chars.clone();
        if needle.clone().all(|c| suffix.next() == Some(c)) {
            return true;
        }
        if chars.next().is_none() {
            return false;
        }
    }
}

/// Returns sorted paths of unknown keys in `match_clause` (including `recovery.*`).
pub fn unknown_match_keys(match_clause: &Map<String, Value>) -> Vec<String> {
    let mut out: Vec<String> = match_clause
        .keys()
        .filter(|k| !MATCH_KEYS.contains(&k.as_str()))
        .cloned()
        .collect();

    if let Some(recovery) = match_clause.get("recovery").and_then(Value::as_object) {
        for key in recovery.keys() {
            if key == "recovery" || !MATCH_KEYS.contains(&key.as_str()) {
                out.push(format!("recovery.{key}"));
            }
        }
    }

    out.sort();
    out
}

pub(crate) fn match_subject_prefix(
    subject: Option<&str>,
    match_clause: &Map<String, Value>,
) -> bool {
    if match_clause.is_empty() {
        return false;
    }
    match match_clause.get("subject_prefix") {
        None | Some(Value::Null) => true,
        Some(Value::String(prefix)) => subject.is_some_and(|s| s.starts_with(prefix.as_str())),
        Some(_) => false,
    }
}

pub(crate) fn match_service_name_value(
    value: Option<Node<'_>>,
    match_clause: &Map<String, Value>,
) -> bool {
    match match_clause.get("service_name") {
        None | Some(Value::Null) => true,
        Some(expected) => match_value(value, expected),
    }
}

pub(crate) fn match_severity_values(
    severity_number: Option<Node<'_>>,
    severity_text: Option<Node<'_>>,
    match_clause: &Map<String, Value>,
) -> bool {
    let min = match_clause
        .get("severity_number_min")
        .and_then(Value::as_f64);
    let max = match_clause
        .get("severity_number_max")
        .and_then(Value::as_f64);
    let actual_num = severity_number.and_then(Node::as_f64);

    // Exact Elixir parity: absent/non-numeric severity_number passes min/max bounds.
    let matches_min = match (min, actual_num) {
        (Some(m), Some(n)) => n >= m,
        _ => true,
    };
    let matches_max = match (max, actual_num) {
        (Some(m), Some(n)) => n <= m,
        _ => true,
    };
    let matches_text = match match_clause.get("severity_text") {
        None | Some(Value::Null) => true,
        Some(expected) => match_value(severity_text, expected),
    };

    matches_min && matches_max && matches_text
}

pub(crate) fn match_body_value(
    body: Option<Node<'_>>,
    clause: &Map<String, Value>,
    compiled: Option<&CompiledPredicates>,
) -> bool {
    let needle = match clause.get("body_contains") {
        None | Some(Value::Null) => return true,
        Some(Value::String(s)) if s.is_empty() => return true,
        Some(Value::String(s)) => s,
        Some(_) => return false,
    };
    let text = body.and_then(Node::as_str).unwrap_or("");
    if needle.is_ascii() && text.is_ascii() {
        return text
            .as_bytes()
            .windows(needle.len())
            .any(|window| window.eq_ignore_ascii_case(needle.as_bytes()));
    }
    match compiled.and_then(|p| p.body_contains.as_deref()) {
        Some(lower) => contains_lowercase(text, lower.chars()),
        None => contains_lowercase(text, needle.chars().flat_map(char::to_lowercase)),
    }
}

pub(crate) fn match_map(source: Node<'_>, expected: Option<&Value>) -> bool {
    match expected {
        None | Some(Value::Null) => true,
        Some(Value::Object(map)) if map.is_empty() => true,
        Some(Value::Object(map)) => map
            .iter()
            .all(|(key, exp)| match_value(get_nested_value(source, key), exp)),
        Some(_) => false,
    }
}

pub(crate) fn match_value(actual: Option<Node<'_>>, expected: &Value) -> bool {
    if let Value::Array(items) = expected {
        return items.iter().any(|item| match_value(actual, item));
    }

    if let Some(value) = actual
        && value.scalar().is_none()
    {
        return value.eq(expected);
    }
    match (actual.and_then(Node::scalar), expected) {
        (Some(Value::String(a)), Value::String(e)) => {
            if a.is_ascii() && e.is_ascii() {
                a.eq_ignore_ascii_case(e)
            } else {
                a.chars()
                    .flat_map(char::to_lowercase)
                    .eq(e.chars().flat_map(char::to_lowercase))
            }
        }
        (Some(Value::Number(a)), Value::Number(e)) => {
            let integer = |n: &serde_json::Number| {
                n.as_i64()
                    .map(i128::from)
                    .or_else(|| n.as_u64().map(i128::from))
            };
            match (integer(a), integer(e)) {
                (Some(x), Some(y)) => x == y,
                (None, None) => a == e,
                (Some(n), None) | (None, Some(n)) => {
                    let f = if a.is_f64() { a } else { e };
                    f.as_f64()
                        .is_some_and(|v| v.fract() == 0.0 && v as i128 == n)
                }
            }
        }
        (Some(Value::Bool(a)), Value::Bool(e)) => a == e,
        (None | Some(Value::Null), Value::Null) => true,
        (Some(a), e) => a == e,
        (None, _) => false,
    }
}

/// Resolves a possibly dotted key path within nested maps (matches `Helpers.get_nested_value/2`).
pub(crate) fn get_nested_value<'a>(map: Node<'a>, key: &str) -> Option<Node<'a>> {
    if let Some(direct) = map.get(key)
        && !direct.is_null()
    {
        return Some(direct);
    }
    let mut cur: Option<Node<'a>> = None;
    let mut first = true;
    for segment in key.split('.') {
        if first {
            cur = map.get(segment);
            first = false;
        } else {
            cur = cur.and_then(Node::as_object).and_then(|m| m.get(segment));
        }
        cur?;
    }
    cur
}

/// Computes the union of field names read by a rule for matching, grouping, and templates.
pub(crate) fn collect_read_fields(
    match_clause: &Map<String, Value>,
    group_by: &[String],
    event: &Map<String, Value>,
    alert: &Map<String, Value>,
) -> crate::ReadFields {
    let mut fields = BTreeSet::new();
    collect_match_fields(match_clause, &mut fields);
    if let Some(recovery) = match_clause.get("recovery").and_then(Value::as_object) {
        collect_match_fields(recovery, &mut fields);
    }
    for key in group_by {
        fields.insert(format!("group.{key}"));
    }
    let mut templates = BTreeSet::new();
    collect_template_placeholders(event, &mut templates);
    collect_template_placeholders(alert, &mut templates);
    templates.retain(|key| {
        if fields.contains(key) {
            fields.insert(format!("group.{key}"));
            false
        } else {
            true
        }
    });
    crate::ReadFields {
        template_start: fields.len(),
        names: fields.into_iter().chain(templates).collect(),
    }
}

fn collect_match_fields(match_clause: &Map<String, Value>, out: &mut BTreeSet<String>) {
    for (k, v) in match_clause {
        if v.is_null() || k == "always" || k == "recovery" {
            continue;
        }
        match k.as_str() {
            "attribute_equals" | "resource_attribute_equals" | "tag_equals" | "metadata_equals" => {
                if let Some(map) = v.as_object() {
                    for attr_key in map.keys() {
                        out.insert(match k.as_str() {
                            "tag_equals" => format!("tags.{attr_key}"),
                            "metadata_equals" => format!("metadata.{attr_key}"),
                            "resource_attribute_equals" => {
                                format!("resource_attributes.{attr_key}")
                            }
                            _ => format!("attributes.{attr_key}"),
                        });
                    }
                }
            }
            "condition" | "metric_condition" | "threshold_condition" => {
                out.insert("value".to_owned());
                if let Some(cond) = v.as_object()
                    && let Some(path) = cond.get("baseline_path").and_then(Value::as_str)
                {
                    out.insert(format!("attributes.{path}"));
                }
            }
            "severity_number_min" | "severity_number_max" => {
                out.insert("severity_number".to_owned());
            }
            "body_contains" => {
                out.insert("body".to_owned());
            }
            _ => {
                out.insert(k.clone());
            }
        }
    }
}

fn collect_template_placeholders(map: &Map<String, Value>, out: &mut BTreeSet<String>) {
    for value in map.values() {
        match value {
            Value::String(s) => {
                let mut rest = s.as_str();
                while let Some(open) = rest.find('{') {
                    let after = &rest[open + 1..];
                    let Some(close) = after.find('}') else {
                        break;
                    };
                    let key = &after[..close];
                    if !key.is_empty()
                        && key
                            .bytes()
                            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
                    {
                        out.insert(key.to_owned());
                    }
                    rest = &after[close + 1..];
                }
            }
            Value::Object(nested) => collect_template_placeholders(nested, out),
            Value::Array(items) => {
                for item in items {
                    if let Value::Object(nested) = item {
                        collect_template_placeholders(nested, out);
                    }
                }
            }
            _ => {}
        }
    }
}
