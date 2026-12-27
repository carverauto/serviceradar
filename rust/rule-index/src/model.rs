//! Data model types for rule snapshots, record views, match outputs, and errors.

use crate::Node;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::sync::Arc;

/// OCSF severity constant for High (4). Matches `OCSF.severity_high/0`.
pub const OCSF_SEVERITY_HIGH: i64 = 4;

/// Signal family targeted by a stateful alert rule.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Signal {
    Log,
    Event,
    Metric,
}

/// Active stateful alert rule definition.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct StatefulRule {
    pub rule_id: String,
    #[serde(default)]
    pub rule_revision: u64,
    #[serde(default)]
    pub name: String,
    #[serde(default = "default_enabled")]
    pub enabled: bool,
    #[serde(default = "default_priority")]
    pub priority: i64,
    pub signal: Signal,
    #[serde(default, rename = "match")]
    pub match_clause: Map<String, Value>,
    #[serde(default)]
    pub group_by: Vec<String>,
    #[serde(default)]
    pub event: Map<String, Value>,
    #[serde(default)]
    pub alert: Map<String, Value>,
}

/// Active log-to-OCSF-event promotion rule definition (`EventRule` with `source_type: :log`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PromotionRule {
    pub rule_id: String,
    #[serde(default)]
    pub rule_revision: u64,
    #[serde(default)]
    pub name: String,
    #[serde(default = "default_enabled")]
    pub enabled: bool,
    #[serde(default = "default_priority")]
    pub priority: i64,
    #[serde(default, rename = "match")]
    pub match_clause: Map<String, Value>,
    #[serde(default)]
    pub event: Map<String, Value>,
}

fn default_enabled() -> bool {
    true
}

fn default_priority() -> i64 {
    100
}

/// Versioned immutable snapshot of all active stateful and promotion rules.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RuleSetSnapshot {
    #[serde(default)]
    pub version: u64,
    #[serde(default)]
    pub digest: Option<String>,
    #[serde(default)]
    pub event_rules: Vec<StatefulRule>,
    #[serde(default)]
    pub metric_rules: Vec<StatefulRule>,
    #[serde(default)]
    pub log_rules: Vec<StatefulRule>,
    #[serde(default)]
    pub promotion_rules: Vec<PromotionRule>,
}

impl RuleSetSnapshot {
    /// Computes the canonical SHA-256 digest (`sha256:<hex>`) of this snapshot's contents.
    pub fn compute_digest(&self) -> String {
        let mut hasher = Sha256::new();
        let part = |h: &mut Sha256, bytes: &[u8]| {
            h.update(bytes.len().to_string().as_bytes());
            h.update(b":");
            h.update(bytes);
        };
        part(&mut hasher, b"serviceradar.rule_index.snapshot.v1");
        part(&mut hasher, self.version.to_string().as_bytes());

        let hash_stateful = |h: &mut Sha256, label: &[u8], rules: &[StatefulRule]| {
            part(h, label);
            part(h, rules.len().to_string().as_bytes());
            for rule in rules {
                if let Ok(encoded) = serde_json::to_vec(rule) {
                    part(h, &encoded);
                }
            }
        };

        hash_stateful(&mut hasher, b"event", &self.event_rules);
        hash_stateful(&mut hasher, b"metric", &self.metric_rules);
        hash_stateful(&mut hasher, b"log", &self.log_rules);

        part(&mut hasher, b"promotion");
        part(
            &mut hasher,
            self.promotion_rules.len().to_string().as_bytes(),
        );
        for rule in &self.promotion_rules {
            if let Ok(encoded) = serde_json::to_vec(rule) {
                part(&mut hasher, &encoded);
            }
        }

        format!("sha256:{}", hex::encode(hasher.finalize()))
    }
}

/// Errors produced when compiling or validating a [`RuleSetSnapshot`].
#[derive(Debug, thiserror::Error)]
pub enum IndexError {
    #[error("rule snapshot declared digest {declared} but computed {computed}")]
    DigestMismatch { declared: String, computed: String },
}

/// Zero-copy view over a log, event, or metric record with pre-extracted hot fields.
#[derive(Debug, Clone)]
pub struct RecordView<'a> {
    pub raw: Node<'a>,
    pub subject: Option<&'a str>,
    pub service_name: Option<&'a str>,
    pub metric_name: Option<&'a str>,
    pub event_type: Option<&'a str>,
    pub class_uid: Option<i64>,
    pub category_uid: Option<i64>,
    pub severity_id: Option<f64>,
    pub severity_text: Option<&'a str>,
    pub device_uid: Option<&'a str>,
    pub body: Option<&'a str>,
}

impl<'a> RecordView<'a> {
    /// Builds a view for an event record (`log_name` -> subject, `log_provider` -> service_name).
    pub fn from_event(raw: impl Into<Node<'a>>) -> Self {
        let raw = raw.into();
        let obj = raw.as_object();
        let subject = obj.and_then(|m| get_str(m, "log_name"));
        let service_name = obj.and_then(|m| get_str(m, "log_provider"));
        let class_uid = obj.and_then(|m| get_i64(m, "class_uid"));
        let category_uid = obj.and_then(|m| get_i64(m, "category_uid"));
        let severity_id = obj.and_then(|m| get_f64(m, "severity_id"));
        let severity_text = obj.and_then(|m| get_str(m, "severity"));
        let body = obj.and_then(|m| get_str(m, "message"));
        let device_uid = obj.and_then(|m| {
            m.get("device")
                .and_then(Node::as_object)
                .and_then(|d| get_str(d, "uid"))
                .or_else(|| get_str(m, "device_uid"))
        });
        let event_type = obj.and_then(|m| extract_event_type_from_event(m));

        Self {
            raw,
            subject,
            service_name,
            metric_name: None,
            event_type,
            class_uid,
            category_uid,
            severity_id,
            severity_text,
            device_uid,
            body,
        }
    }

    /// Builds a view for a log record (`attributes.serviceradar.ingest.subject` -> subject).
    pub fn from_log(raw: impl Into<Node<'a>>) -> Self {
        let raw = raw.into();
        let obj = raw.as_object();
        let attrs = obj
            .and_then(|m| m.get("attributes"))
            .and_then(Node::as_object);
        let subject = attrs.and_then(extract_ingest_subject);
        let service_name = obj.and_then(|m| get_str(m, "service_name"));
        let severity_id = obj.and_then(|m| get_f64(m, "severity_number"));
        let severity_text = obj.and_then(|m| get_str(m, "severity_text"));
        let body = obj.and_then(|m| get_str(m, "body"));
        let event_type = attrs.and_then(extract_event_type_from_attrs);
        let class_uid = obj.and_then(|m| get_i64(m, "class_uid"));
        let category_uid = obj.and_then(|m| get_i64(m, "category_uid"));
        let device_uid = obj.and_then(|m| {
            get_str(m, "device_uid").or_else(|| {
                attrs.and_then(|a| {
                    get_str(a, "device_uid")
                        .or_else(|| {
                            a.get("device")
                                .and_then(Node::as_object)
                                .and_then(|d| get_str(d, "uid"))
                        })
                        .or_else(|| {
                            a.get("device.uid")
                                .and_then(Node::as_str)
                                .or_else(|| get_nested_str(a, "device.uid"))
                        })
                })
            })
        });

        Self {
            raw,
            subject,
            service_name,
            metric_name: None,
            event_type,
            class_uid,
            category_uid,
            severity_id,
            severity_text,
            device_uid,
            body,
        }
    }

    /// Builds a view for a metric record.
    pub fn from_metric(raw: impl Into<Node<'a>>) -> Self {
        let raw = raw.into();
        let obj = raw.as_object();
        let metric_name = obj.and_then(|m| get_str(m, "metric_name"));
        let service_name = obj.and_then(|m| get_str(m, "service_name"));
        let device_uid = obj.and_then(|m| {
            get_str(m, "device_id")
                .or_else(|| get_str(m, "device_uid"))
                .or_else(|| {
                    m.get("device")
                        .and_then(Node::as_object)
                        .and_then(|d| get_str(d, "uid"))
                })
        });
        let severity_id = obj.and_then(|m| get_f64(m, "severity_id"));
        let severity_text = obj.and_then(|m| get_str(m, "severity_text"));
        let subject = obj.and_then(|m| get_str(m, "log_name").or_else(|| get_str(m, "subject")));
        let body = obj.and_then(|m| get_str(m, "body").or_else(|| get_str(m, "message")));

        Self {
            raw,
            subject,
            service_name,
            metric_name,
            event_type: None,
            class_uid: None,
            category_uid: None,
            severity_id,
            severity_text,
            device_uid,
            body,
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct ReadFields {
    pub(crate) names: Arc<[String]>,
    pub(crate) template_start: usize,
}

impl ReadFields {
    pub fn projections(&self) -> impl Iterator<Item = (&str, bool)> {
        self.names
            .iter()
            .enumerate()
            .map(|(i, name)| (name.as_str(), i >= self.template_start))
    }
}

impl From<Vec<String>> for ReadFields {
    fn from(names: Vec<String>) -> Self {
        Self {
            template_start: names.len(),
            names: names.into(),
        }
    }
}

impl std::ops::Deref for ReadFields {
    type Target = [String];

    fn deref(&self) -> &[String] {
        &self.names
    }
}

/// A matched stateful rule candidate emitted by [`crate::CompiledRuleIndex`].
#[derive(Debug, Clone, PartialEq)]
pub struct CandidateMatch {
    pub rule_id: String,
    pub rule_revision: u64,
    pub group_key: String,
    pub group_values: BTreeMap<String, String>,
    /// For metric rules: `Some(1)` when the threshold/baseline condition was violated,
    /// `Some(0)` when it was not violated. For log/event rules: `None`.
    pub metric_violation_increment: Option<u32>,
    /// Optional condition details for metric rules (`value`, `comparison`, `threshold`, ...).
    pub metric_condition_details: Option<Map<String, Value>>,
    pub recovery_match: bool,
    pub requires_seasonal_disposition: bool,
    pub rule_read_fields: ReadFields,
}

/// A matched log-promotion rule emitted by [`crate::CompiledRuleIndex::match_log`].
#[derive(Debug, Clone, PartialEq)]
pub struct PromotionMatch {
    pub rule_id: String,
    pub rule_revision: u64,
    pub rule_name: String,
    pub priority: i64,
    pub event_overrides: Map<String, Value>,
    pub should_create_promotion_alert: bool,
    pub alert_config: Option<Map<String, Value>>,
    pub resolved_severity_id: i64,
    pub rule_read_fields: Arc<[String]>,
}

/// Output of matching a log record against both stateful log rules and promotion rules.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct LogMatchOutput {
    pub candidates: Vec<CandidateMatch>,
    pub promotions: Vec<PromotionMatch>,
}

fn get_str<'a>(map: Node<'a>, key: &str) -> Option<&'a str> {
    map.get(key).and_then(Node::as_str)
}

fn get_i64(map: Node<'_>, key: &str) -> Option<i64> {
    match map.get(key)?.scalar() {
        Some(Value::Number(n)) => n
            .as_i64()
            .or_else(|| n.as_u64().and_then(|u| i64::try_from(u).ok())),
        _ => None,
    }
}

fn get_f64(map: Node<'_>, key: &str) -> Option<f64> {
    map.get(key).and_then(Node::as_f64)
}

fn get_nested_str<'a>(map: Node<'a>, path: &str) -> Option<&'a str> {
    if let Some(direct) = map.get(path)
        && !direct.is_null()
    {
        return direct.as_str();
    }
    let mut cur: Option<Node<'a>> = None;
    let mut first = true;
    for segment in path.split('.') {
        if first {
            cur = map.get(segment);
            first = false;
        } else {
            cur = cur.and_then(Node::as_object).and_then(|m| m.get(segment));
        }
        cur?;
    }
    cur.and_then(Node::as_str)
}

pub(crate) fn extract_ingest_subject(attrs: Node<'_>) -> Option<&str> {
    get_str(attrs.get("serviceradar.ingest")?.as_object()?, "subject")
}

fn extract_event_type_from_attrs(attrs: Node<'_>) -> Option<&str> {
    get_nested_str(attrs, "event_type")
}

fn extract_event_type_from_event(event: Node<'_>) -> Option<&str> {
    if let Some(unmapped) = event.get("unmapped").and_then(Node::as_object) {
        if let Some(log_attrs) = unmapped.get("log_attributes").and_then(Node::as_object)
            && !log_attrs.is_empty()
        {
            return extract_event_type_from_attrs(log_attrs);
        }
        if let Some(et) = extract_event_type_from_attrs(unmapped) {
            return Some(et);
        }
    }
    get_str(event, "event_type")
}
