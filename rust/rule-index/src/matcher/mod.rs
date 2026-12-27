//! Exact predicate, group-key, and metric-condition parity with
//! `ServiceRadar.Observability.StatefulAlertEngine.{RuleMatcher,Record,MetricCondition}`.

pub(crate) mod metric;
mod predicates;

use crate::Node;
use std::collections::BTreeMap;

use serde_json::{Map, Value};

pub use self::metric::{metric_condition_result, metric_matches};
pub use self::predicates::unknown_match_keys;
pub(crate) use self::predicates::{
    CompiledPredicates, collect_read_fields, get_nested_value, match_body_value, match_map,
    match_service_name_value, match_severity_values, match_subject_prefix, match_value,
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
        Some(Node::from(&Value::String("anomaly".to_owned()))),
        attrs.get("event_type").unwrap_or(&Value::Null),
    ) && match_value(
        Some(Node::from(&Value::String("anomaly_open".to_owned()))),
        attrs.get("anomaly.state").unwrap_or(&Value::Null),
    )
}

/// Exact parity with `RuleMatcher.event_candidate?/2`.
impl RecordView<'_> {
    pub(crate) fn engine_generated(&self) -> bool {
        (self.subject == Some("alert.rule.threshold")
            && self.service_name == Some("serviceradar.core"))
            || self
                .raw
                .get("metadata")
                .and_then(|m| m.get("serviceradar"))
                .and_then(|m| m.get("stateful_rule"))
                .and_then(Node::scalar)
                .and_then(Value::as_bool)
                == Some(true)
    }
}

pub fn event_candidate(event: &Value, rule: &StatefulRule) -> bool {
    if RecordView::from_event(event).engine_generated() {
        return false;
    }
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
    log_matches_with(log.into(), match_clause, None)
}

pub(crate) fn log_matches_with(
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

    let body_ok = match_body_value(obj.get("body"), match_clause, compiled);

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
}

pub fn event_matches<'a>(event: impl Into<Node<'a>>, match_clause: &Map<String, Value>) -> bool {
    event_matches_with(event.into(), match_clause, None)
}

pub(crate) fn event_matches_with(
    event: Node<'_>,
    match_clause: &Map<String, Value>,
    compiled: Option<&CompiledPredicates>,
) -> bool {
    let Some(obj) = event.as_object() else {
        return false;
    };
    let empty = Node::empty();
    let (attrs, resource_attrs) = event_match_sources(obj, empty);
    let subject = obj.get("log_name").and_then(Node::as_str);

    let body_ok = match_body_value(obj.get("message"), match_clause, compiled);

    match_subject_prefix(subject, match_clause)
        && match_service_name_value(obj.get("log_provider"), match_clause)
        && match_severity_values(obj.get("severity_id"), obj.get("severity"), match_clause)
        && body_ok
        && match_map(attrs, match_clause.get("attribute_equals"))
        && match_map(
            resource_attrs,
            match_clause.get("resource_attribute_equals"),
        )
}

pub(crate) fn is_always_true(match_clause: &Map<String, Value>) -> bool {
    match_clause.get("always").and_then(Value::as_bool) == Some(true)
}

fn event_match_sources<'a>(event: Node<'a>, empty: Node<'a>) -> (Node<'a>, Node<'a>) {
    let unmapped = event
        .get("unmapped")
        .and_then(Node::as_object)
        .unwrap_or(empty);
    let log_attrs = unmapped
        .get("log_attributes")
        .and_then(Node::as_object)
        .filter(|m| !m.is_empty());
    let log_res_attrs = unmapped
        .get("log_resource_attributes")
        .and_then(Node::as_object)
        .filter(|m| !m.is_empty());

    let attrs = log_attrs.unwrap_or(unmapped);
    let res_attrs = log_res_attrs.unwrap_or_else(|| {
        event
            .get("metadata")
            .and_then(Node::as_object)
            .unwrap_or(empty)
    });

    (attrs, res_attrs)
}

impl<'a> RecordView<'a> {
    pub fn borrowed_group_value(&self, key: &str) -> Option<GroupValue<'a>> {
        group_value(self.raw, key)
    }

    pub fn projected_field(&self, signal: Signal, key: &str) -> Option<Node<'a>> {
        let obj = self.raw.as_object()?;
        if let Some((source, name)) = key.split_once('.') {
            match source {
                "attributes" | "resource_attributes" => {
                    let resource = source == "resource_attributes";
                    let map = match signal {
                        Signal::Log => obj.get(source)?.as_object()?,
                        Signal::Event => {
                            let (attrs, res) = event_match_sources(obj, Node::empty());
                            if resource { res } else { attrs }
                        }
                        Signal::Metric => {
                            return if resource {
                                metric::resource_field(obj, name)
                            } else {
                                metric::metric_field(obj, name)
                            };
                        }
                    };
                    return get_nested_value(map, name);
                }
                "tags" | "metadata" => {
                    return get_nested_value(obj.get(source)?.as_object()?, name);
                }
                _ => {}
            }
        }
        if MATCH_KEYS.contains(&key) || matches!(key, "body" | "severity_number" | "value") {
            return obj.get(key);
        }
        get_nested_value(obj, key).or_else(|| group_scalar(self.raw, key))
    }
}

pub(crate) fn group_scalar<'a>(record: Node<'a>, key: &str) -> Option<Node<'a>> {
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
    ]
    .into_iter()
    .flatten()
    .find_map(|source| {
        get_nested_value(source.as_object()?, key).filter(|v| {
            v.scalar()
                .is_some_and(|s| s.is_string() || s.is_boolean() || s.is_number())
        })
    })
}

/// Builds a group key and map of resolved group values matching `Record.build_group/2`.
pub fn build_group<'a>(
    keys: &[String],
    record: impl Into<Node<'a>>,
) -> Option<(String, BTreeMap<String, String>)> {
    if keys.is_empty() {
        return Some(("global".to_owned(), BTreeMap::new()));
    }
    let record = record.into();
    let mut values = BTreeMap::new();
    let mut parts = Vec::with_capacity(keys.len());
    for key in keys {
        let value = group_value(record, key)?.to_string();
        parts.push(format!("{key}={value}"));
        if values.insert(key.clone(), value).is_some() {
            return None;
        }
    }
    let mut key = parts.join("|");
    canonicalize_group_key(&mut key);
    Some((key, values))
}

/// Fixed canonical byte cap for a candidate `group_key`.
///
/// Independent of `candidate_inline_max_bytes` so incident identity stays
/// stable and bounded even when grouping on large fields such as `body`.
pub const MAX_GROUP_KEY_BYTES: usize = 512;

pub fn canonicalize_group_key(key: &mut String) {
    use sha2::{Digest, Sha256};
    if key.len() > MAX_GROUP_KEY_BYTES {
        *key = format!("grp-sha256:{}", hex::encode(Sha256::digest(key.as_bytes())));
    }
}

/// Incrementally builds a canonical `group_key` without growing `buf` past
/// [`MAX_GROUP_KEY_BYTES`].
pub struct GroupKeyBuilder<'a> {
    buf: &'a mut String,
    hasher: Option<sha2::Sha256>,
}

impl<'a> GroupKeyBuilder<'a> {
    pub fn new(buf: &'a mut String) -> Self {
        buf.clear();
        Self { buf, hasher: None }
    }

    pub fn push_str(&mut self, text: &str) {
        use sha2::Digest;
        if let Some(hasher) = &mut self.hasher {
            hasher.update(text.as_bytes());
            return;
        }
        if self.buf.len().saturating_add(text.len()) > MAX_GROUP_KEY_BYTES {
            let mut hasher = sha2::Sha256::new();
            hasher.update(self.buf.as_bytes());
            hasher.update(text.as_bytes());
            self.buf.clear();
            self.hasher = Some(hasher);
        } else {
            self.buf.push_str(text);
        }
    }

    pub fn finish(self) {
        use sha2::Digest;
        if let Some(hasher) = self.hasher {
            use std::fmt::Write;
            self.buf.clear();
            self.buf.push_str("grp-sha256:");
            for byte in hasher.finalize() {
                let _ = write!(self.buf, "{byte:02x}");
            }
        } else if self.buf.is_empty() {
            self.buf.push_str("global");
        }
    }
}

impl std::fmt::Write for GroupKeyBuilder<'_> {
    fn write_str(&mut self, s: &str) -> std::fmt::Result {
        self.push_str(s);
        Ok(())
    }
}

pub enum GroupValue<'a> {
    Text(&'a str),
    Number(&'a serde_json::Number),
    Bool(bool),
}

impl std::fmt::Display for GroupValue<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Text(s) => f.write_str(s),
            Self::Number(n) => write!(f, "{n}"),
            Self::Bool(b) => write!(f, "{b}"),
        }
    }
}

fn scalar(val: Node<'_>) -> Option<GroupValue<'_>> {
    match val.scalar()? {
        Value::String(s) => Some(GroupValue::Text(s)),
        Value::Number(n) => Some(GroupValue::Number(n)),
        Value::Bool(b) => Some(GroupValue::Bool(*b)),
        _ => None,
    }
}

fn first_scalar<'a>(obj: Node<'a>, keys: &[&str]) -> Option<GroupValue<'a>> {
    keys.iter().find_map(|key| obj.get(*key).and_then(scalar))
}

fn non_empty_str(val: Option<Node<'_>>) -> Option<&str> {
    val.and_then(Node::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

fn record_device_uid(obj: Node<'_>) -> Option<GroupValue<'_>> {
    obj.get("device")
        .and_then(Node::as_object)
        .and_then(|d| d.get("uid"))
        .and_then(scalar)
}

fn record_agent_id<'a>(
    log_attributes: Node<'a>,
    unmapped: Node<'a>,
    metadata: Node<'a>,
) -> Option<&'a str> {
    if let Some(s) = non_empty_str(log_attributes.get("agent_id")) {
        return Some(s);
    }
    if let Some(health) = log_attributes.get("health").and_then(Node::as_object)
        && health.get("entity_type").and_then(Node::as_str) == Some("agent")
        && let Some(s) = non_empty_str(health.get("entity_id"))
    {
        return Some(s);
    }
    if let Some(s) = non_empty_str(unmapped.get("agent_id")) {
        return Some(s);
    }
    let sr = metadata
        .get("service_radar")
        .or_else(|| metadata.get("serviceradar"))
        .and_then(Node::as_object)?;
    non_empty_str(sr.get("agent_id"))
}

fn group_value<'a>(record: Node<'a>, key: &str) -> Option<GroupValue<'a>> {
    if let Some(value) = group_scalar(record, key) {
        return scalar(value);
    }
    let obj = record.as_object()?;
    match key {
        "service_name" => first_scalar(obj, &["service_name", "log_provider"]),
        "severity_text" => first_scalar(obj, &["severity_text", "severity"]),
        "severity_number" => first_scalar(obj, &["severity_number", "severity_id"]),
        "body" => first_scalar(obj, &["body", "message"]),
        "log_name" | "log_provider" | "metric_name" | "metric_type" | "unit" | "gateway_id"
        | "partition" | "series_key" => obj.get(key).and_then(scalar),
        "device" | "device.uid" => record_device_uid(obj),
        "device_uid" | "serviceradar.device_uid" => obj
            .get("device_uid")
            .and_then(scalar)
            .or_else(|| record_device_uid(obj)),
        "device_id" | "serviceradar.device_id" => obj
            .get("device_id")
            .and_then(scalar)
            .or_else(|| record_device_uid(obj)),
        "agent_id" | "serviceradar.agent_id" => {
            let empty = Node::empty();
            let unmapped = obj
                .get("unmapped")
                .and_then(Node::as_object)
                .unwrap_or(empty);
            let log_attributes = unmapped
                .get("log_attributes")
                .and_then(Node::as_object)
                .unwrap_or(empty);
            let metadata = obj
                .get("metadata")
                .and_then(Node::as_object)
                .unwrap_or(empty);
            non_empty_str(obj.get("agent_id"))
                .or_else(|| record_agent_id(log_attributes, unmapped, metadata))
                .map(GroupValue::Text)
        }
        "serviceradar.metric" | "serviceradar.metric_name" => {
            obj.get("metric_name").and_then(scalar)
        }
        "serviceradar.metric_type" => obj.get("metric_type").and_then(scalar),
        "serviceradar.gateway_id" => obj.get("gateway_id").and_then(scalar),
        _ => None,
    }
}
