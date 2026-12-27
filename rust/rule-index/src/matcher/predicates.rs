//! Compiled and uncompiled predicate matching helpers and field collection.

use crate::Node;
use std::collections::BTreeSet;

use regex::{Regex, RegexBuilder};
use serde_json::{Map, Value};

use super::MATCH_KEYS;

/// Pre-compiled regex predicates extracted from a rule's `match` or `recovery` clause.
#[derive(Debug, Default)]
pub(crate) struct CompiledPredicates {
    pub(crate) body_contains: Option<CompiledContains>,
    pub(crate) body_regex: Option<Regex>,
    pub(crate) attribute_regex: Vec<(String, Regex)>,
}

/// Fast ASCII case-insensitive substring check with Unicode regex fallback.
#[derive(Debug)]
pub(crate) enum CompiledContains {
    AsciiLower(String),
    UnicodeRegex(Regex),
}

impl CompiledContains {
    pub(crate) fn compile(needle: &str) -> Result<Self, regex::Error> {
        if needle.is_ascii() {
            Ok(Self::AsciiLower(needle.to_ascii_lowercase()))
        } else {
            let re = RegexBuilder::new(&regex::escape(needle))
                .case_insensitive(true)
                .build()?;
            Ok(Self::UnicodeRegex(re))
        }
    }

    pub(crate) fn is_match(&self, haystack: &str) -> bool {
        match self {
            Self::AsciiLower(needle_lower) => {
                contains_ascii_case_insensitive(haystack, needle_lower)
            }
            Self::UnicodeRegex(re) => re.is_match(haystack),
        }
    }
}

fn contains_ascii_case_insensitive(haystack: &str, needle_lower: &str) -> bool {
    let n = needle_lower.as_bytes();
    if n.is_empty() {
        return true;
    }
    let h = haystack.as_bytes();
    if n.len() > h.len() {
        return false;
    }
    h.windows(n.len())
        .any(|w| w.iter().zip(n).all(|(a, b)| a.to_ascii_lowercase() == *b))
}

impl CompiledPredicates {
    pub(crate) fn compile(
        rule_id: &str,
        match_clause: &Map<String, Value>,
    ) -> Result<Self, crate::model::IndexError> {
        let mut out = Self::default();

        if let Some(needle) = match_clause.get("body_contains").and_then(Value::as_str) {
            out.body_contains = Some(CompiledContains::compile(needle).map_err(|source| {
                crate::model::IndexError::InvalidRegex {
                    rule_id: rule_id.to_owned(),
                    field: "body_contains".to_owned(),
                    pattern: needle.to_owned(),
                    source,
                }
            })?);
        }

        match match_clause.get("body_regex") {
            None | Some(Value::Null) => {}
            Some(Value::String(pattern)) => {
                let re = Regex::new(pattern).map_err(|source| {
                    crate::model::IndexError::InvalidRegex {
                        rule_id: rule_id.to_owned(),
                        field: "body_regex".to_owned(),
                        pattern: pattern.to_owned(),
                        source,
                    }
                })?;
                out.body_regex = Some(re);
            }
            Some(_) => {
                return Err(crate::model::IndexError::InvalidMatchClause {
                    rule_id: rule_id.to_owned(),
                    reason: "body_regex must be a string".to_owned(),
                });
            }
        }

        let attribute_regex = match match_clause.get("attribute_regex") {
            None | Some(Value::Null) => None,
            Some(Value::Object(map)) => Some(map),
            Some(_) => {
                return Err(crate::model::IndexError::InvalidMatchClause {
                    rule_id: rule_id.to_owned(),
                    reason: "attribute_regex must be an object".to_owned(),
                });
            }
        };
        if let Some(map) = attribute_regex {
            for (key, value) in map {
                let pattern =
                    value
                        .as_str()
                        .ok_or_else(|| crate::model::IndexError::InvalidMatchClause {
                            rule_id: rule_id.to_owned(),
                            reason: format!("attribute_regex.{key} must be a string"),
                        })?;
                let re = Regex::new(pattern).map_err(|source| {
                    crate::model::IndexError::InvalidRegex {
                        rule_id: rule_id.to_owned(),
                        field: format!("attribute_regex.{key}"),
                        pattern: pattern.to_owned(),
                        source,
                    }
                })?;
                out.attribute_regex.push((key.clone(), re));
            }
        }

        Ok(out)
    }

    pub(crate) fn matches_body(
        &self,
        body: Option<Node<'_>>,
        match_clause: &Map<String, Value>,
    ) -> bool {
        if let Some(expected) = match_clause.get("body_contains")
            && !expected.is_null()
        {
            if !expected.is_string() {
                return false;
            }
            let text = body.and_then(Node::as_str).unwrap_or("");
            if let Some(compiled) = &self.body_contains {
                if !compiled.is_match(text) {
                    return false;
                }
            } else {
                return false;
            }
        }

        if let Some(re) = &self.body_regex {
            let text = body.and_then(Node::as_str).unwrap_or("");
            if !re.is_match(text) {
                return false;
            }
        }

        true
    }

    pub(crate) fn matches_attr_regex(&self, attrs: Node<'_>) -> bool {
        for (key, re) in &self.attribute_regex {
            let Some(val) = get_nested_value(attrs, key).and_then(Node::as_str) else {
                return false;
            };
            if !re.is_match(val) {
                return false;
            }
        }
        true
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

pub(crate) fn match_attr_regex_uncompiled(
    attrs: Node<'_>,
    match_clause: &Map<String, Value>,
) -> bool {
    match_regex_fields(match_clause, |key| get_nested_value(attrs, key))
}

pub(super) fn match_regex_fields<'a>(
    match_clause: &Map<String, Value>,
    get: impl Fn(&str) -> Option<Node<'a>>,
) -> bool {
    let map = match match_clause.get("attribute_regex") {
        None | Some(Value::Null) => return true,
        Some(Value::Object(map)) => map,
        Some(_) => return false,
    };
    for (key, value) in map {
        let Some(pattern) = value.as_str() else {
            return false;
        };
        let Ok(re) = Regex::new(pattern) else {
            return false;
        };
        let Some(actual) = get(key).and_then(Node::as_str) else {
            return false;
        };
        if !re.is_match(actual) {
            return false;
        }
    }
    true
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

pub(crate) fn match_body_value(body: Option<Node<'_>>, match_clause: &Map<String, Value>) -> bool {
    let contains_ok = match match_clause.get("body_contains") {
        None | Some(Value::Null) => true,
        Some(Value::String(needle)) => {
            let text = body.and_then(Node::as_str).unwrap_or("");
            if needle.is_ascii() {
                contains_ascii_case_insensitive(text, &needle.to_ascii_lowercase())
            } else {
                text.to_lowercase().contains(&needle.to_lowercase())
            }
        }
        Some(_) => false,
    };

    if !contains_ok {
        return false;
    }

    match match_clause.get("body_regex") {
        None | Some(Value::Null) => true,
        Some(Value::String(pattern)) => Regex::new(pattern)
            .ok()
            .is_some_and(|re| re.is_match(body.and_then(Node::as_str).unwrap_or(""))),
        Some(_) => false,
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

    if let Some(value) = actual && value.scalar().is_none() {
        return value.eq(expected);
    }
    match (actual.and_then(Node::scalar), expected) {
        (Some(Value::String(a)), Value::String(e)) => {
            if a.is_ascii() && e.is_ascii() {
                a.eq_ignore_ascii_case(e)
            } else {
                a.chars().flat_map(char::to_lowercase).eq(e.chars().flat_map(char::to_lowercase))
            }
        }
        (Some(Value::Number(a)), Value::Number(e)) => a.as_f64() == e.as_f64(),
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
) -> Vec<String> {
    let mut fields = BTreeSet::new();
    collect_match_fields(match_clause, &mut fields);
    if let Some(recovery) = match_clause.get("recovery").and_then(Value::as_object) {
        collect_match_fields(recovery, &mut fields);
    }
    for key in group_by {
        fields.insert(format!("group.{key}"));
    }
    collect_template_placeholders(event, &mut fields);
    collect_template_placeholders(alert, &mut fields);
    fields.into_iter().collect()
}

fn collect_match_fields(match_clause: &Map<String, Value>, out: &mut BTreeSet<String>) {
    for (k, v) in match_clause {
        if v.is_null() || k == "always" || k == "recovery" {
            continue;
        }
        match k.as_str() {
            "attribute_equals"
            | "resource_attribute_equals"
            | "tag_equals"
            | "metadata_equals"
            | "attribute_regex" => {
                if let Some(map) = v.as_object() {
                    for attr_key in map.keys() {
                        out.insert(match k.as_str() {
                            "tag_equals" => format!("tags.{attr_key}"),
                            "metadata_equals" => format!("metadata.{attr_key}"),
                            "resource_attribute_equals" => format!("resource_attributes.{attr_key}"),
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
            "body_contains" | "body_regex" => {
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
