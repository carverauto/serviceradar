//! Exact predicate, group-key, and metric-condition parity with
//! `ServiceRadar.Observability.StatefulAlertEngine.{RuleMatcher,Record,MetricCondition}`.

pub(crate) mod metric;
mod predicates;

use std::collections::BTreeMap;

use serde_json::{Map, Value};

pub(crate) use self::metric::metric_matches_with;
pub use self::metric::{metric_condition_result, metric_matches};
pub use self::predicates::unknown_match_keys;
pub(crate) use self::predicates::{
    CompiledPredicates, collect_read_fields, get_nested_value, match_attr_regex_uncompiled,
    match_body_value, match_map, match_service_name_value, match_severity_values,
    match_subject_prefix, match_value,
};
use crate::model::{RecordView, Signal, StatefulRule, extract_ingest_subject};

/// Every key a rule's `match` clause may carry (matches `RuleMatcher.@match_keys`).
const MATCH_KEYS: &[&str] = &[
    "always",
    "recovery",
    "subject_prefix",
    "service_name",
    "body_contains",
    "severity_number_min",
    "severity_number_max",
    "severity_text",
    "attribute_equals",
    "resource_attribute_equals",
    "metric_name",
    "metric_type",
    "unit",
    "device_id",
    "agent_id",
    "gateway_id",
    "partition",
    "series_key",
    "tag_equals",
    "metadata_equals",
    "condition",
    "metric_condition",
    "threshold_condition",
    // Compiled regex extensions supported by the Rust index.
    "body_regex",
    "attribute_regex",
];

pub fn rule_matches_log(log: &Value, rule: &StatefulRule) -> bool {
    if is_always_true(&rule.match_clause) {
        true
    } else {
        log_matches(log, &rule.match_clause)
    }
}

pub fn rule_matches_event(event: &Value, rule: &StatefulRule) -> bool {
    if is_always_true(&rule.match_clause) {
        true
    } else {
        event_matches(event, &rule.match_clause)
    }
}

pub fn rule_recovers_event(event: &Value, rule: &StatefulRule) -> bool {
    match rule.match_clause.get("recovery").and_then(Value::as_object) {
        Some(recovery) => event_matches(event, recovery),
        None => false,
    }
}

pub fn rule_matches_metric(metric: &Value, rule: &StatefulRule) -> bool {
    if is_always_true(&rule.match_clause) {
        true
    } else {
        metric_matches(metric, &rule.match_clause)
    }
}

/// Exact parity with `RuleMatcher.anomaly_open_rule?/1`.
pub fn anomaly_open_rule(rule: &StatefulRule) -> bool {
    if rule.signal != Signal::Event {
        return false;
    }
    let Some(prefix) = rule
        .match_clause
        .get("subject_prefix")
        .and_then(Value::as_str)
    else {
        return false;
    };
    if !"signals.analytics.predictions".starts_with(prefix) {
        return false;
    }
    let attrs = rule
        .match_clause
        .get("attribute_equals")
        .and_then(Value::as_object);
    let Some(attrs) = attrs else {
        return false;
    };
    match_value(
        Some(&Value::String("anomaly".to_owned())),
        attrs.get("event_type").unwrap_or(&Value::Null),
    ) && match_value(
        Some(&Value::String("anomaly_open".to_owned())),
        attrs.get("anomaly.state").unwrap_or(&Value::Null),
    )
}

/// Exact parity with `RuleMatcher.event_candidate?/2`.
pub fn event_candidate(event: &Value, rule: &StatefulRule) -> bool {
    rule_matches_event(event, rule)
        || rule_recovers_event(event, rule)
        || (anomaly_open_rule(rule)
            && match_subject_prefix(
                event
                    .as_object()
                    .and_then(|o| o.get("log_name"))
                    .and_then(Value::as_str),
                &rule.match_clause,
            ))
}

pub fn log_matches(log: &Value, match_clause: &Map<String, Value>) -> bool {
    log_matches_with(log, match_clause, None)
}

pub(crate) fn log_matches_with(
    log: &Value,
    match_clause: &Map<String, Value>,
    compiled: Option<&CompiledPredicates>,
) -> bool {
    let Some(obj) = log.as_object() else {
        return false;
    };
    let empty = Map::new();
    let attrs = obj
        .get("attributes")
        .and_then(Value::as_object)
        .unwrap_or(&empty);
    let resource_attrs = obj
        .get("resource_attributes")
        .and_then(Value::as_object)
        .unwrap_or(&empty);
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
        && match_map(attrs, match_clause.get("attribute_equals"))
        && match_map(
            resource_attrs,
            match_clause.get("resource_attribute_equals"),
        )
        && attr_regex_ok
}

pub fn event_matches(event: &Value, match_clause: &Map<String, Value>) -> bool {
    event_matches_with(event, match_clause, None)
}

pub(crate) fn event_matches_with(
    event: &Value,
    match_clause: &Map<String, Value>,
    compiled: Option<&CompiledPredicates>,
) -> bool {
    let Some(obj) = event.as_object() else {
        return false;
    };
    let empty = Map::new();
    let (attrs, resource_attrs) = event_match_sources(obj, &empty);
    let subject = obj.get("log_name").and_then(Value::as_str);

    let body_ok = match compiled {
        Some(c) => c.matches_body(obj.get("message"), match_clause),
        None => match_body_value(obj.get("message"), match_clause),
    };
    let attr_regex_ok = match compiled {
        Some(c) => c.matches_attr_regex(attrs),
        None => match_attr_regex_uncompiled(attrs, match_clause),
    };

    match_subject_prefix(subject, match_clause)
        && match_service_name_value(obj.get("log_provider"), match_clause)
        && match_severity_values(obj.get("severity_id"), obj.get("severity"), match_clause)
        && body_ok
        && match_map(attrs, match_clause.get("attribute_equals"))
        && match_map(
            resource_attrs,
            match_clause.get("resource_attribute_equals"),
        )
        && attr_regex_ok
}

pub(crate) fn is_always_true(match_clause: &Map<String, Value>) -> bool {
    match_clause.get("always").and_then(Value::as_bool) == Some(true)
}

fn event_match_sources<'a>(
    event: &'a Map<String, Value>,
    empty: &'a Map<String, Value>,
) -> (&'a Map<String, Value>, &'a Map<String, Value>) {
    let unmapped = event
        .get("unmapped")
        .and_then(Value::as_object)
        .unwrap_or(empty);
    let log_attrs = unmapped
        .get("log_attributes")
        .and_then(Value::as_object)
        .filter(|m| !m.is_empty());
    let log_res_attrs = unmapped
        .get("log_resource_attributes")
        .and_then(Value::as_object)
        .filter(|m| !m.is_empty());

    let attrs = log_attrs.unwrap_or(unmapped);
    let res_attrs = log_res_attrs.unwrap_or_else(|| {
        event
            .get("metadata")
            .and_then(Value::as_object)
            .unwrap_or(empty)
    });

    (attrs, res_attrs)
}

impl<'a> RecordView<'a> {
    pub fn borrowed_group_value(&self, signal: Signal, key: &str) -> Option<&'a str> {
        group_scalar(self.raw, key).or_else(|| match (signal, key) {
            (Signal::Log, "service_name") | (Signal::Metric, "metric_name" | "device_id") => self.raw.get(key),
            _ => None,
        }).and_then(Value::as_str)
    }

    pub fn projected_field(&self, signal: Signal, key: &str) -> Option<&'a Value> {
        let obj = self.raw.as_object()?;
        if let Some((source, name)) = key.split_once('.') {
            match source {
                "attributes" | "resource_attributes" => {
                    let resource = source == "resource_attributes";
                    let map = match signal {
                        Signal::Log => obj.get(source)?.as_object()?,
                        Signal::Event => {
                            static EMPTY: std::sync::LazyLock<Map<String, Value>> =
                                std::sync::LazyLock::new(Map::new);
                            let (attrs, res) = event_match_sources(obj, &EMPTY);
                            if resource { res } else { attrs }
                        }
                        Signal::Metric => return if resource {
                            metric::resource_field(obj, name)
                        } else {
                            metric::metric_field(obj, name)
                        },
                    };
                    return get_nested_value(map, name);
                }
                "tags" | "metadata" => return get_nested_value(obj.get(source)?.as_object()?, name),
                _ => {}
            }
        }
        if MATCH_KEYS.contains(&key) || matches!(key, "body" | "severity_number" | "value") {
            return obj.get(key);
        }
        get_nested_value(obj, key).or_else(|| group_scalar(self.raw, key))
    }
}

pub(crate) fn group_scalar<'a>(record: &'a Value, key: &str) -> Option<&'a Value> {
    let unmapped = record.get("unmapped");
    [
        record.get("attributes"),
        record.get("resource_attributes"),
        unmapped.and_then(|m| m.get("log_attributes")),
        unmapped.and_then(|m| m.get("log_resource_attributes")),
        record.get("device"),
        unmapped,
        record.get("tags"),
        record.get("metadata"),
    ].into_iter().flatten().find_map(|source| {
        get_nested_value(source.as_object()?, key)
            .filter(|v| v.is_string() || v.is_boolean() || v.is_number())
    })
}

/// Builds a group key and map of resolved group values matching `Record.build_group/2`.
pub fn build_group(keys: &[String], record: &Value) -> Option<(String, BTreeMap<String, String>)> {
    if keys.is_empty() {
        return Some(("global".to_owned(), BTreeMap::new()));
    }
    let obj = record.as_object()?;
    let empty = Map::new();
    let unmapped = obj
        .get("unmapped")
        .and_then(Value::as_object)
        .unwrap_or(&empty);
    let log_attributes = unmapped
        .get("log_attributes")
        .and_then(Value::as_object)
        .unwrap_or(&empty);
    let metadata = obj.get("metadata").and_then(Value::as_object).unwrap_or(&empty);
    let mut values = BTreeMap::new();
    if keys.len() == 1 {
        let key = &keys[0];
        let val_str = group_scalar(record, key).and_then(scalar_to_string)
            .or_else(|| record_field_value(obj, key, log_attributes, unmapped, metadata))?;
        let group_key = format!("{key}={val_str}");
        values.insert(key.clone(), val_str);
        return Some((group_key, values));
    }

    let mut parts = Vec::with_capacity(keys.len());

    for key in keys {
        let resolved = group_scalar(record, key).and_then(scalar_to_string)
            .or_else(|| record_field_value(obj, key, log_attributes, unmapped, metadata));

        let val_str = resolved?;
        parts.push(format!("{key}={val_str}"));
        values.insert(key.clone(), val_str);
    }

    Some((parts.join("|"), values))
}

fn scalar_to_string(val: &Value) -> Option<String> {
    match val {
        Value::String(s) => Some(s.clone()),
        Value::Number(n) => Some(n.to_string()),
        Value::Bool(b) => Some(b.to_string()),
        _ => None,
    }
}

/// The first of `keys` whose value is a scalar; a null or structured value
/// does not shadow the keys after it.
fn first_scalar(obj: &Map<String, Value>, keys: &[&str]) -> Option<String> {
    keys.iter()
        .find_map(|key| obj.get(*key).and_then(scalar_to_string))
}

fn non_empty_str(val: Option<&Value>) -> Option<&str> {
    val.and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

fn record_device_uid(obj: &Map<String, Value>) -> Option<String> {
    obj.get("device")
        .and_then(Value::as_object)
        .and_then(|d| d.get("uid"))
        .and_then(scalar_to_string)
}

fn record_agent_id(
    log_attributes: &Map<String, Value>,
    unmapped: &Map<String, Value>,
    metadata: &Map<String, Value>,
) -> Option<String> {
    if let Some(s) = non_empty_str(log_attributes.get("agent_id")) {
        return Some(s.to_owned());
    }
    if let Some(health) = log_attributes.get("health").and_then(Value::as_object)
        && health.get("entity_type").and_then(Value::as_str) == Some("agent")
        && let Some(s) = non_empty_str(health.get("entity_id"))
    {
        return Some(s.to_owned());
    }
    if let Some(s) = non_empty_str(unmapped.get("agent_id")) {
        return Some(s.to_owned());
    }
    let sr = metadata
        .get("service_radar")
        .or_else(|| metadata.get("serviceradar"))
        .and_then(Value::as_object)?;
    non_empty_str(sr.get("agent_id")).map(str::to_owned)
}

fn record_field_value(
    obj: &Map<String, Value>,
    key: &str,
    log_attributes: &Map<String, Value>,
    unmapped: &Map<String, Value>,
    metadata: &Map<String, Value>,
) -> Option<String> {
    match key {
        "service_name" => first_scalar(obj, &["service_name", "log_provider"]),
        "severity_text" => first_scalar(obj, &["severity_text", "severity"]),
        "severity_number" => first_scalar(obj, &["severity_number", "severity_id"]),
        "body" => first_scalar(obj, &["body", "message"]),
        "log_name" | "log_provider" | "metric_name" | "metric_type" | "unit" | "gateway_id"
        | "partition" | "series_key" => obj.get(key).and_then(scalar_to_string),
        "device" | "device.uid" => record_device_uid(obj),
        "device_uid" | "serviceradar.device_uid" => obj
            .get("device_uid")
            .and_then(scalar_to_string)
            .or_else(|| record_device_uid(obj)),
        "device_id" | "serviceradar.device_id" => obj
            .get("device_id")
            .and_then(scalar_to_string)
            .or_else(|| record_device_uid(obj)),
        "agent_id" | "serviceradar.agent_id" => non_empty_str(obj.get("agent_id"))
            .map(str::to_owned)
            .or_else(|| record_agent_id(log_attributes, unmapped, metadata)),
        "serviceradar.metric" | "serviceradar.metric_name" => {
            obj.get("metric_name").and_then(scalar_to_string)
        }
        "serviceradar.metric_type" => obj.get("metric_type").and_then(scalar_to_string),
        "serviceradar.gateway_id" => obj.get("gateway_id").and_then(scalar_to_string),
        _ => None,
    }
}
