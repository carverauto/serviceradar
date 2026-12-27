//! Metric predicate matching and threshold/baseline condition evaluation.

use serde_json::{Map, Value};

use super::CompiledPredicates;
use super::predicates::{match_regex_fields, match_map, match_value};

pub fn metric_matches(metric: &Value, match_clause: &Map<String, Value>) -> bool {
    metric_matches_with(metric, match_clause, None)
}

pub(crate) fn metric_matches_with(
    metric: &Value,
    match_clause: &Map<String, Value>,
    compiled: Option<&CompiledPredicates>,
) -> bool {
    let Some(obj) = metric.as_object() else {
        return false;
    };

    if !(match_metric_field(obj, "metric_name", match_clause.get("metric_name"))
        && match_metric_field(obj, "metric_type", match_clause.get("metric_type"))
        && match_metric_field(obj, "unit", match_clause.get("unit"))
        && match_metric_field(obj, "device_id", match_clause.get("device_id"))
        && match_metric_field(obj, "agent_id", match_clause.get("agent_id"))
        && match_metric_field(obj, "gateway_id", match_clause.get("gateway_id"))
        && match_metric_field(obj, "partition", match_clause.get("partition"))
        && match_metric_field(obj, "series_key", match_clause.get("series_key")))
    {
        return false;
    }

    let empty = Map::new();
    if let Some(expected_tags) = match_clause.get("tag_equals") {
        let tags = obj.get("tags").and_then(Value::as_object).unwrap_or(&empty);
        if !match_map(tags, Some(expected_tags)) {
            return false;
        }
    }
    if let Some(expected_meta) = match_clause.get("metadata_equals") {
        let metadata = obj
            .get("metadata")
            .and_then(Value::as_object)
            .unwrap_or(&empty);
        if !match_map(metadata, Some(expected_meta)) {
            return false;
        }
    }

    if let Some(expected) = match_clause.get("attribute_equals").filter(|v| !v.is_null()) {
        let Some(fields) = expected.as_object() else { return false };
        if !fields.iter().all(|(key, value)| match_value(metric_field(obj, key), value)) {
            return false;
        }
    }
    if let Some(predicates) = compiled {
        if !predicates.attribute_regex.iter().all(|(key, re)| {
            metric_field(obj, key).and_then(Value::as_str).is_some_and(|s| re.is_match(s))
        }) {
            return false;
        }
    } else if !match_regex_fields(match_clause, |key| metric_field(obj, key)) {
        return false;
    }
    if let Some(expected) = match_clause.get("resource_attribute_equals").filter(|v| !v.is_null()) {
        let Some(fields) = expected.as_object() else { return false };
        for (key, value) in fields {
            if !match_value(resource_field(obj, key), value) {
                return false;
            }
        }
    }
    true
}

pub(super) fn resource_field<'a>(obj: &'a Map<String, Value>, key: &str) -> Option<&'a Value> {
    let field = match key {
        "serviceradar.metric" | "serviceradar.metric_name" => Some("metric_name"),
        "serviceradar.metric_type" | "serviceradar.device_id" | "serviceradar.agent_id"
        | "serviceradar.gateway_id" | "serviceradar.partition" => key.strip_prefix("serviceradar."),
        _ => None,
    };
    field.and_then(|name| obj.get(name))
}

pub(super) fn metric_field<'a>(obj: &'a Map<String, Value>, key: &str) -> Option<&'a Value> {
    match key {
        "metric_name" | "metric_type" | "unit" | "value" | "device_id" | "agent_id"
        | "gateway_id" | "partition" | "series_key" => obj.get(key),
        "tags" | "metadata" => {
            static EMPTY: std::sync::LazyLock<Value> = std::sync::LazyLock::new(|| Value::Object(Map::new()));
            Some(obj.get(key).filter(|v| v.is_object()).unwrap_or(&EMPTY))
        }
        _ => {
            let (root, path) = key.split_once('.')?;
            if !matches!(root, "tags" | "metadata") {
                return None;
            }
            let mut value = obj.get(root)?;
            for segment in path.split('.') {
                value = value.as_object()?.get(segment)?;
            }
            Some(value)
        }
    }
}

fn match_metric_field(obj: &Map<String, Value>, field: &str, expected: Option<&Value>) -> bool {
    match expected {
        None | Some(Value::Null) => true,
        Some(exp) => match_value(obj.get(field), exp),
    }
}

/// Evaluates a metric rule's threshold/baseline condition.
///
/// Exact parity with `MetricCondition.metric_condition_result/2`.
pub fn metric_condition_result(
    metric: &Value,
    match_clause: &Map<String, Value>,
) -> (bool, Map<String, Value>) {
    evaluate_condition(metric, match_clause, true)
}

pub(crate) fn evaluate_condition(
    metric: &Value,
    match_clause: &Map<String, Value>,
    include_details: bool,
) -> (bool, Map<String, Value>) {
    let condition = match_clause
        .get("condition")
        .and_then(Value::as_object)
        .or_else(|| {
            match_clause
                .get("metric_condition")
                .and_then(Value::as_object)
        })
        .or_else(|| {
            match_clause
                .get("threshold_condition")
                .and_then(Value::as_object)
        });

    let Some(condition) = condition else {
        return (true, Map::new());
    };
    if condition.is_empty() {
        return (true, Map::new());
    }

    let obj = metric.as_object();
    let value = obj.and_then(|m| m.get("value")).and_then(metric_number);
    let baseline = metric_baseline(obj, condition);
    let multiplier = condition_number(condition, "baseline_multiplier").unwrap_or(1.0);
    let offset = condition_number(condition, "baseline_offset").unwrap_or(0.0);
    let threshold = condition_number(condition, "threshold")
        .or_else(|| condition_number(condition, "value"))
        .or_else(|| baseline.map(|b| b * multiplier + offset));
    let comparison = condition
        .get("comparison")
        .and_then(Value::as_str)
        .unwrap_or("gt");
    let comparison = if comparison.bytes().any(|b| b.is_ascii_uppercase()) {
        std::borrow::Cow::Owned(comparison.to_ascii_lowercase())
    } else {
        std::borrow::Cow::Borrowed(comparison)
    };

    let violated = compare_metric_value(value, threshold, &comparison);

    if !include_details {
        return (violated, Map::new());
    }
    let mut details = Map::new();
    if let Some(v) = value.and_then(serde_json::Number::from_f64) {
        details.insert("value".to_owned(), Value::Number(v));
    }
    if !comparison.is_empty() {
        details.insert("comparison".to_owned(), Value::String(comparison.into_owned()));
    }
    if let Some(t) = threshold.and_then(serde_json::Number::from_f64) {
        details.insert("threshold".to_owned(), Value::Number(t));
    }
    if let Some(b) = baseline.and_then(serde_json::Number::from_f64) {
        details.insert("baseline_value".to_owned(), Value::Number(b));
    }
    if let Some(m) = serde_json::Number::from_f64(multiplier) {
        details.insert("baseline_multiplier".to_owned(), Value::Number(m));
    }
    if let Some(o) = serde_json::Number::from_f64(offset) {
        details.insert("baseline_offset".to_owned(), Value::Number(o));
    }

    (violated, details)
}

fn metric_baseline(
    metric: Option<&Map<String, Value>>,
    condition: &Map<String, Value>,
) -> Option<f64> {
    condition_number(condition, "baseline_value")
        .or_else(|| condition_number(condition, "baseline"))
        .or_else(|| {
            let path = condition.get("baseline_path").and_then(Value::as_str)?;
            let obj = metric?;
            metric_field(obj, path).and_then(metric_number)
        })
}

fn condition_number(condition: &Map<String, Value>, key: &str) -> Option<f64> {
    condition.get(key).and_then(metric_number)
}

fn metric_number(value: &Value) -> Option<f64> {
    match value {
        Value::Number(n) => n.as_f64(),
        Value::String(s) => parse_leading_float(s),
        _ => None,
    }
}

/// Mirrors Elixir `Float.parse/1` prefix parsing (e.g. `"42.5ms"` -> `Some(42.5)`).
fn parse_leading_float(s: &str) -> Option<f64> {
    let bytes = s.as_bytes();
    let mut end = 0;
    if end < bytes.len() && (bytes[end] == b'-' || bytes[end] == b'+') {
        end += 1;
    }
    let start_digits = end;
    while end < bytes.len() && bytes[end].is_ascii_digit() {
        end += 1;
    }
    if end < bytes.len() && bytes[end] == b'.' {
        let dot = end;
        end += 1;
        while end < bytes.len() && bytes[end].is_ascii_digit() {
            end += 1;
        }
        if end == dot + 1 {
            end = dot;
        }
    }
    if end == start_digits {
        return None;
    }
    if end < bytes.len() && (bytes[end] == b'e' || bytes[end] == b'E') {
        let exp_start = end;
        end += 1;
        if end < bytes.len() && (bytes[end] == b'-' || bytes[end] == b'+') {
            end += 1;
        }
        let exp_digits = end;
        while end < bytes.len() && bytes[end].is_ascii_digit() {
            end += 1;
        }
        if end == exp_digits {
            end = exp_start;
        }
    }
    s[..end].parse::<f64>().ok()
}

fn compare_metric_value(value: Option<f64>, threshold: Option<f64>, comparison: &str) -> bool {
    let (Some(v), Some(t)) = (value, threshold) else {
        return false;
    };
    match comparison {
        "gt" | ">" => v > t,
        "gte" | "ge" | ">=" => v >= t,
        "lt" | "<" => v < t,
        "lte" | "le" | "<=" => v <= t,
        "eq" | "==" => v == t,
        "neq" | "!=" => v != t,
        _ => false,
    }
}
