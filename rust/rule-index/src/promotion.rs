//! Log-to-OCSF-event promotion matching and alert policy parity with
//! `ServiceRadar.Observability.LogPromotion`.

use crate::Node;
use crate::matcher::{
    CompiledPredicates, get_nested_value, match_attr_regex_uncompiled, match_body_value, match_map,
    match_service_name_value, match_severity_values, match_subject_prefix, match_value,
};
use crate::model::{OCSF_SEVERITY_HIGH, PromotionRule, extract_ingest_subject};
use serde_json::{Map, Value};

/// Returns whether a log record matches a [`PromotionRule`].
///
/// Mirrors `LogPromotion.rule_matches?/2`:
/// `always == true`, or all of `subject_prefix`, `service_name`,
/// `severity_number_min`/`max`/`text`, `body_contains`, `event_type`,
/// `attribute_equals`, and `resource_attribute_equals`, plus the Rust index's
/// `body_regex` and `attribute_regex` extensions.
pub fn rule_matches_promotion(log: &Value, rule: &PromotionRule) -> bool {
    if rule.match_clause.get("always").and_then(Value::as_bool) == Some(true) {
        return true;
    }
    promotion_match_clause_matches_with(log.into(), &rule.match_clause, None)
}

pub(crate) fn promotion_match_clause_matches_with(
    log: Node<'_>,
    match_clause: &Map<String, Value>,
    compiled: Option<&CompiledPredicates>,
) -> bool {
    let Some(obj) = log.as_object() else {
        return false;
    };
    let empty = Node::empty();
    let attrs = obj
        .get("attributes")
        .and_then(Node::as_object)
        .unwrap_or(empty);
    let resource_attrs = obj
        .get("resource_attributes")
        .and_then(Node::as_object)
        .unwrap_or(empty);
    let subject = extract_ingest_subject(attrs);

    let body_ok = match compiled {
        Some(c) => c.matches_body(obj.get("body"), match_clause),
        None => match_body_value(obj.get("body"), match_clause),
    };
    let attr_regex_ok = match compiled {
        Some(c) => c.matches_attr_regex(attrs),
        None => match_attr_regex_uncompiled(attrs, match_clause),
    };

    match_subject_prefix(subject, match_clause)
        && match_service_name_value(obj.get("service_name"), match_clause)
        && match_severity_values(
            obj.get("severity_number"),
            obj.get("severity_text"),
            match_clause,
        )
        && body_ok
        && match_event_type(attrs, match_clause)
        && match_map(attrs, match_clause.get("attribute_equals"))
        && match_map(
            resource_attrs,
            match_clause.get("resource_attribute_equals"),
        )
        && attr_regex_ok
}

fn match_event_type(attrs: Node<'_>, match_clause: &Map<String, Value>) -> bool {
    let Some(expected) = match_clause.get("event_type") else {
        return true;
    };
    if expected.is_null() {
        return true;
    }
    let actual = get_nested_value(attrs, "event_type")
        .or_else(|| get_nested_value(attrs, "event.type"))
        .or_else(|| attrs.get("event_type"))
        .or_else(|| attrs.get("event.type"));
    match_value(actual, expected)
}

/// Resolves the OCSF severity ID for a promoted event.
///
/// Mirrors `LogPromotion.resolve_severity/2`.
pub fn resolve_promotion_severity<'a>(log: impl Into<Node<'a>>, event_overrides: &Map<String, Value>) -> i64 {
    if let Some(id) = event_overrides.get("severity_id").and_then(Value::as_str).and_then(|v| v.parse().ok()) {
        return id;
    }
    if let Some(id) = event_overrides.get("severity_id").and_then(Value::as_f64) {
        return id as i64;
    }
    if let Some(text) = event_overrides.get("severity").and_then(Value::as_str) {
        return severity_from_text(text);
    }
    if let Some(obj) = log.into().as_object() {
        if let Some(number) = obj.get("severity_number").and_then(Node::as_f64) {
            return severity_from_otel_number(number);
        }
        if let Some(text) = obj.get("severity_text").and_then(Node::as_str) {
            return severity_from_text(text);
        }
    }
    0
}

fn severity_from_text(text: &str) -> i64 {
    [
        ("fatal", 6), ("critical", 5), ("high", 4), ("error", 4), ("warn", 3),
        ("warning", 3), ("info", 1), ("debug", 2), ("trace", 2),
    ].into_iter().find_map(|(name, id)| text.eq_ignore_ascii_case(name).then_some(id)).unwrap_or(0)
}

fn severity_from_otel_number(number: f64) -> i64 {
    if number >= 21.0 {
        6
    } else if number >= 17.0 {
        4
    } else if number >= 13.0 {
        3
    } else if number >= 9.0 {
        1
    } else if number >= 1.0 {
        2
    } else {
        0
    }
}

/// Evaluates `LogPromotion.alert_config/2`:
/// - `event.alert == false` -> `(false, None)`
/// - `event.alert == true` -> `(true, Some({}))`
/// - `event.alert == { ... }` -> `(true, Some(config))`
/// - omitted / null / other -> `(true, Some({}))` iff `severity_id >= High (4)`
pub fn should_create_promotion_alert(
    event_overrides: &Map<String, Value>,
    resolved_severity_id: i64,
) -> (bool, Option<Map<String, Value>>) {
    let enabled = promotion_alert_enabled(event_overrides, resolved_severity_id);
    let config = enabled.then(|| {
        event_overrides.get("alert").and_then(Value::as_object).cloned().unwrap_or_default()
    });
    (enabled, config)
}

pub fn promotion_alert_enabled(event: &Map<String, Value>, severity_id: i64) -> bool {
    match event.get("alert") {
        Some(Value::Bool(enabled)) => *enabled,
        Some(Value::Object(_)) => true,
        _ => severity_id >= OCSF_SEVERITY_HIGH,
    }
}
