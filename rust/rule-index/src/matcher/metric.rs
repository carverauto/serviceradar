//! Metric predicate matching and threshold/baseline condition evaluation.

use serde_json::{Map, Value};

use super::CompiledPredicates;
use super::predicates::{get_nested_value, match_attr_regex_uncompiled, match_map, match_value};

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

    let needs_attr_map = match_clause
        .get("attribute_equals")
        .is_some_and(|v| !v.is_null() && v.as_object().is_none_or(|m| !m.is_empty()));
    let needs_attr_regex = compiled
        .map(|c| !c.attribute_regex.is_empty())
        .unwrap_or_else(|| match_clause.contains_key("attribute_regex"));
    if needs_attr_map || needs_attr_regex {
        let attrs = metric_match_map(obj);
        if needs_attr_map && !match_map(&attrs, match_clause.get("attribute_equals")) {
            return false;
        }
        let attr_regex_ok = match compiled {
            Some(c) => c.matches_attr_regex(&attrs),
            None => match_attr_regex_uncompiled(&attrs, match_clause),
        };
        if !attr_regex_ok {
            return false;
        }
    }

    let needs_res_map = match_clause
        .get("resource_attribute_equals")
        .is_some_and(|v| !v.is_null() && v.as_object().is_none_or(|m| !m.is_empty()));
    if needs_res_map {
        let resource_attrs = metric_resource_attributes(obj);
        if !match_map(
            &resource_attrs,
            match_clause.get("resource_attribute_equals"),
        ) {
            return false;
        }
    }

    true
}

fn match_metric_field(obj: &Map<String, Value>, field: &str, expected: Option<&Value>) -> bool {
    match expected {
        None | Some(Value::Null) => true,
        Some(exp) => match_value(obj.get(field), exp),
    }
}

fn metric_match_map(metric: &Map<String, Value>) -> Map<String, Value> {
    let mut map = Map::new();
    for key in [
        "metric_name",
        "metric_type",
        "unit",
        "value",
        "device_id",
        "agent_id",
        "gateway_id",
        "partition",
        "series_key",
    ] {
        map.insert(
            key.to_owned(),
            metric.get(key).cloned().unwrap_or(Value::Null),
        );
    }
    map.insert(
        "tags".to_owned(),
        metric
            .get("tags")
            .cloned()
            .filter(Value::is_object)
            .unwrap_or_else(|| Value::Object(Map::new())),
    );
    map.insert(
        "metadata".to_owned(),
        metric
            .get("metadata")
            .cloned()
            .filter(Value::is_object)
            .unwrap_or_else(|| Value::Object(Map::new())),
    );
    map
}

fn metric_resource_attributes(metric: &Map<String, Value>) -> Map<String, Value> {
    let mut map = Map::new();
    let get = |k: &str| metric.get(k).cloned().unwrap_or(Value::Null);
    map.insert("serviceradar.metric".to_owned(), get("metric_name"));
    map.insert("serviceradar.metric_name".to_owned(), get("metric_name"));
    map.insert("serviceradar.metric_type".to_owned(), get("metric_type"));
    map.insert("serviceradar.device_id".to_owned(), get("device_id"));
    map.insert("serviceradar.agent_id".to_owned(), get("agent_id"));
    map.insert("serviceradar.gateway_id".to_owned(), get("gateway_id"));
    map.insert("serviceradar.partition".to_owned(), get("partition"));
    map
}

/// Evaluates a metric rule's threshold/baseline condition.
///
/// Exact parity with `MetricCondition.metric_condition_result/2`.
pub fn metric_condition_result(
    metric: &Value,
    match_clause: &Map<String, Value>,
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
        .map(|s| s.to_ascii_lowercase())
        .unwrap_or_else(|| "gt".to_owned());

    let violated = compare_metric_value(value, threshold, &comparison);

    let mut details = Map::new();
    if let Some(v) = value.and_then(serde_json::Number::from_f64) {
        details.insert("value".to_owned(), Value::Number(v));
    }
    if !comparison.is_empty() {
        details.insert("comparison".to_owned(), Value::String(comparison));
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
            let match_map = metric_match_map(obj);
            get_nested_value(&match_map, path).and_then(metric_number)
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

pub(crate) fn compare_metric_value(value: Option<f64>, threshold: Option<f64>, comparison: &str) -> bool {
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
