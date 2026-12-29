// Licensed under the Apache License, Version 2.0

//! Direct OTLP scalar fields and ranges into the storage projection share
//! one set of OCSF validation rules with indexed internal events.
use serde_json::Value;
use serviceradar_rule_index::{Node, RecordArena};
use sonic_rs::{JsonValueTrait, LazyValue};

use crate::transforms::TransformOutcome;
use crate::transforms::events::collector::EventCodec;
use crate::transforms::events::{
    axis_rule, collector, epoch_i64_to_micros, non_empty_trimmed, parse_timestamp_micros,
    parse_value_timestamp_micros,
};
use crate::transforms::logs::wire::AnyValueField as Kv;

#[derive(Clone, Copy)]
pub(super) enum Field<'a> {
    Indexed(Node<'a>),
    Text(&'a str),
    Int(i64),
    Float(f64),
    Container(usize, usize),
    Bytes,
    Null,
    Other,
}

fn float_to_i32(f: f64) -> Option<i32> {
    let t = f.trunc();
    (t >= f64::from(i32::MIN) && t <= f64::from(i32::MAX)).then_some(t as i32)
}

impl<'a> Field<'a> {
    fn as_str(self) -> Option<&'a str> {
        match self {
            Self::Indexed(n) => n.as_str(),
            Self::Text(s) => Some(s),
            _ => None,
        }
    }

    pub(super) fn node(self) -> Option<Node<'a>> {
        match self {
            Self::Indexed(n) => Some(n),
            _ => None,
        }
    }

    pub(super) fn is_null(self) -> bool {
        matches!(self, Self::Null) || self.node().is_some_and(Node::is_null)
    }

    fn integer(self) -> Option<i32> {
        match self {
            Self::Int(v) => v.try_into().ok(),
            Self::Float(f) => float_to_i32(f),
            Self::Indexed(n) => match n.scalar()? {
                Value::Number(num) => float_to_i32(num.as_f64()?),
                Value::String(s) => s.trim().parse().ok(),
                _ => None,
            },
            Self::Text(s) => s.trim().parse().ok(),
            _ => None,
        }
    }

    fn time(self) -> Option<i64> {
        match self {
            Self::Indexed(n) => parse_value_timestamp_micros(n.scalar()?),
            Self::Text(s) => parse_timestamp_micros(s),
            Self::Int(i) => epoch_i64_to_micros(i),
            Self::Float(f) => epoch_i64_to_micros(f as i64),
            _ => None,
        }
    }

    pub(super) fn container(self, json: &'a str) -> Option<&'a str> {
        if let Self::Container(start, end) = self {
            return json.get(start..end);
        }
        if let Some(raw) = self.node().and_then(|n| n.raw_container(json)) {
            return Some(raw);
        }
        let text = self.as_str()?;
        let inner = sonic_rs::from_str::<LazyValue<'_>>(text).ok()?;
        (inner.is_object() || inner.is_array()).then_some(text)
    }
}

#[derive(Default)]
pub(super) struct OcsfEventPayload<'a> {
    invalid: bool,
    needs_index: bool,
    trace_seen: bool,
    span_seen: bool,
    pub(super) explicit_raw_data: bool,
    pub(super) metadata_type: Option<&'a str>,
    pub(super) endpoint_ip: Option<&'a str>,
    pub(super) class_uid: Option<i32>,
    pub(super) category_uid: Option<i32>,
    pub(super) type_uid: Option<i32>,
    pub(super) activity_id: Option<i32>,
    pub(super) severity_id: Option<i32>,
    pub(super) status_id: Option<i32>,
    pub(super) time: Option<i64>,
    pub(super) metadata: Option<Field<'a>>,
    pub(super) unmapped: Option<Field<'a>>,
    pub(super) device: Option<Field<'a>>,
    pub(super) observables: Option<Field<'a>>,
    pub(super) actor: Option<Field<'a>>,
    pub(super) src_endpoint: Option<Field<'a>>,
    pub(super) dst_endpoint: Option<Field<'a>>,
    pub(super) raw_data: Option<&'a str>,
    pub(super) metric: bool,
    pub(super) schema: Option<&'a str>,
    pub(super) id: Option<&'a str>,
    pub(super) severity: Option<&'a str>,
    pub(super) source: Option<&'a str>,
    pub(super) src_endpoint_ip: Option<&'a str>,
    pub(super) firewall_rule_name: Option<&'a str>,
    pub(super) source_type: Option<&'a str>,
    pub(super) message: Option<&'a str>,
    pub(super) activity_name: Option<&'a str>,
    pub(super) status: Option<&'a str>,
    pub(super) log_name: Option<&'a str>,
    pub(super) log_provider: Option<&'a str>,
    pub(super) trace_id: Option<&'a str>,
    pub(super) span_id: Option<&'a str>,
    pub(super) log_level: Option<&'a str>,
    pub(super) status_code: Option<&'a str>,
    pub(super) status_detail: Option<&'a str>,
    pub(super) log_version: Option<&'a str>,
    pub(super) event_type: Option<&'a str>,
}

impl<'a> OcsfEventPayload<'a> {
    pub(super) fn read(
        bytes: &'a [u8],
        subject: &'a str,
        codec: EventCodec,
        dst: &'a mut String,
        record: &'a mut RecordArena,
    ) -> Result<(Self, &'a str), TransformOutcome> {
        let gnmi = codec == EventCodec::Gnmi;
        let binary = codec != EventCodec::Json;
        let initial = || Self {
            log_name: if gnmi {
                None
            } else {
                non_empty_trimmed(Some(subject))
            },
            ..Self::default()
        };
        let mut event = initial();
        let mut gnmi_version = false;
        let json = if binary {
            collector::project_with(bytes, dst, |parent, key, value, span| {
                if event.needs_index {
                    return;
                }
                if let Some(parent) = parent {
                    match (parent, key) {
                        ("metadata", "version") if gnmi => {
                            gnmi_version = matches!(value, Some(Kv::Str("1.7.0")));
                        }
                        ("metadata", "event_type") => match value {
                            Some(Kv::Str(text)) => event.metadata_type = Some(text),
                            Some(Kv::Bytes(_)) => event.needs_index = true,
                            _ => {}
                        },
                        ("src_endpoint", "ip") => match value {
                            Some(Kv::Str(text)) => event.endpoint_ip = Some(text),
                            Some(Kv::Bytes(_)) => event.needs_index = true,
                            _ => {}
                        },
                        _ => {}
                    }
                    return;
                }
                if gnmi {
                    // OCSF timestamps on this wire are integer milliseconds, even
                    // for device timestamps too small for epoch-unit inference.
                    if key == "time" {
                        if let Some(Kv::Int(ms)) = value
                            && ms > 0
                        {
                            event.time = ms.checked_mul(1_000);
                        }
                        return;
                    }
                    event.invalid |= match key {
                        "class_uid" | "category_uid" | "type_uid" | "activity_id"
                        | "severity_id" | "status_id" => !matches!(value, Some(Kv::Int(_))),
                        "metadata" | "device" => !matches!(value, Some(Kv::KvList(_))),
                        "observables" => !matches!(value, Some(Kv::Array(_))),
                        "actor" | "src_endpoint" | "dst_endpoint" | "unmapped" => {
                            !matches!(value, None | Some(Kv::KvList(_)))
                        }
                        _ => false,
                    };
                }
                let field = match value {
                    None => Field::Null,
                    Some(Kv::Int(v)) => Field::Int(v),
                    Some(Kv::Double(f)) if f.is_finite() => Field::Float(f),
                    Some(Kv::Double(_)) => Field::Null,
                    Some(Kv::Str(v)) => Field::Text(v),
                    Some(Kv::Bool(_)) => Field::Other,
                    Some(Kv::KvList(_) | Kv::Array(_)) => Field::Container(span.start, span.end),
                    Some(Kv::Bytes(_)) => Field::Bytes,
                };
                event.set(key, field);
            })
            .ok_or_else(collector::invalid)?
        } else {
            if !super::super::lazy_json::is_json_object(bytes) {
                return Err(invalid("OCSF event payload must be a JSON object"));
            }
            simdutf8::basic::from_utf8(bytes).map_err(|_| invalid("Invalid UTF-8"))?
        };
        // Reject before the general event decoder can coerce values, index
        // the storage projection, or synthesize defaults for internal events.
        if gnmi && (!gnmi_version || !event.valid_gnmi()) {
            return Err(super::invalid_gnmi());
        }
        let index =
            !binary || event.needs_index || event.log_provider == Some(axis_rule::LOG_PROVIDER);
        if index {
            if !record.decode(json) {
                return Err(invalid("Invalid OCSF JSON"));
            }
            event = initial();
            event.invalid = record.duplicate_root_keys;
            record
                .root()
                .for_each_field(|key, value| event.set(key, Field::Indexed(value)));
            event.metadata_type = event
                .metadata
                .and_then(Field::node)
                .and_then(|n| n.get("event_type")?.as_str());
            event.endpoint_ip = event
                .src_endpoint
                .and_then(Field::node)
                .and_then(|n| n.get("ip")?.as_str());
        }
        if event.invalid {
            return Err(invalid("Duplicate or invalid OCSF field"));
        }
        if !event.explicit_raw_data {
            event.raw_data = Some(json);
        }
        Ok((event, json))
    }

    fn valid_gnmi(&self) -> bool {
        let (Some(class), Some(activity)) = (self.class_uid, self.activity_id) else {
            return false;
        };
        !self.invalid
            && !self.needs_index
            && matches!(
                (class, self.category_uid, activity, self.log_provider),
                (1008, Some(1), 1..=3, Some("gnmi-collector"))
                    | (4001, Some(4), 2 | 3 | 4 | 6, Some("gnmi-collector"))
                    | (6007, Some(6), 1 | 2 | 6, Some("gnmi-capabilities"))
            )
            && self.type_uid == Some(class * 100 + activity)
            && self.time.is_some()
            && self.device.is_some()
            && self.observables.is_some()
            && self.status_id.is_some_and(|v| v >= 0)
            && self.severity_id.is_some_and(|v| v >= 0)
            && non_empty_trimmed(self.status).is_some()
            && non_empty_trimmed(self.severity).is_some()
            && non_empty_trimmed(self.log_name).is_some()
    }

    fn set(&mut self, key: &str, value: Field<'a>) {
        let is_bytes = matches!(value, Field::Bytes);
        match key {
            "class_uid" => {
                self.needs_index |= is_bytes;
                self.class_uid = value.integer();
            }
            "category_uid" => {
                self.needs_index |= is_bytes;
                self.category_uid = value.integer();
            }
            "type_uid" => {
                self.needs_index |= is_bytes;
                self.type_uid = value.integer();
            }
            "activity_id" => {
                self.needs_index |= is_bytes;
                self.activity_id = value.integer();
            }
            "severity_id" => {
                self.needs_index |= is_bytes;
                self.severity_id = value.integer();
            }
            "status_id" => {
                self.needs_index |= is_bytes;
                self.status_id = value.integer();
            }
            "time" => {
                self.needs_index |= is_bytes;
                self.time = value.time();
            }
            "metadata" => self.metadata = Some(value),
            "unmapped" => self.unmapped = Some(value),
            "device" => self.device = Some(value),
            "observables" => self.observables = Some(value),
            "actor" => self.actor = Some(value),
            "src_endpoint" => self.src_endpoint = Some(value),
            "dst_endpoint" => self.dst_endpoint = Some(value),
            "raw_data" => {
                self.needs_index |= is_bytes;
                self.explicit_raw_data = true;
                self.raw_data = value.as_str();
            }
            "temporality" | "points" => self.metric |= !value.is_null(),
            _ => {
                let target = match key {
                    "schema" => &mut self.schema,
                    "id" => &mut self.id,
                    "severity" => &mut self.severity,
                    "source" => &mut self.source,
                    "src_endpoint_ip" => &mut self.src_endpoint_ip,
                    "firewall_rule_name" => &mut self.firewall_rule_name,
                    "source_type" => &mut self.source_type,
                    "message" => &mut self.message,
                    "activity_name" => &mut self.activity_name,
                    "status" => &mut self.status,
                    "log_name" => &mut self.log_name,
                    "log_provider" => &mut self.log_provider,
                    "trace_id" | "traceId" => {
                        self.invalid |= self.trace_seen;
                        self.trace_seen = true;
                        &mut self.trace_id
                    }
                    "span_id" | "spanId" => {
                        self.invalid |= self.span_seen;
                        self.span_seen = true;
                        &mut self.span_id
                    }
                    "log_level" => &mut self.log_level,
                    "status_code" => &mut self.status_code,
                    "status_detail" => &mut self.status_detail,
                    "log_version" => &mut self.log_version,
                    "event_type" => &mut self.event_type,
                    _ => return,
                };
                self.needs_index |= is_bytes;
                *target = value.as_str();
                self.invalid |= target.is_none() && !value.is_null();
            }
        }
    }
}

fn invalid(detail: &str) -> TransformOutcome {
    TransformOutcome::DeadLetter {
        reason: "invalid_json".into(),
        detail: detail.into(),
    }
}
