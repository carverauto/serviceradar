// Licensed under the Apache License, Version 2.0

//! Direct OTLP scalar fields and ranges into the storage projection share
//! one set of OCSF validation rules with indexed internal events.
use serde_json::Value;
use serviceradar_rule_index::{Node, RecordArena};
use sonic_rs::{JsonValueTrait, LazyValue};

use crate::transforms::TransformOutcome;
use crate::transforms::events::{
    axis_rule, collector, epoch_i64_to_micros, non_empty_trimmed, parse_timestamp_micros,
    parse_value_timestamp_micros,
};
use crate::transforms::logs::wire::{self, AnyValueField as Kv};

#[derive(Clone, Copy)]
pub(super) enum Field<'a> {
    Indexed(Node<'a>),
    Text(&'a str),
    Int(i64),
    Container(usize, usize),
    Null,
    Other,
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
        if let Self::Int(v) = self {
            return v.try_into().ok();
        }
        if let Some(Value::Number(n)) = self.node().and_then(Node::scalar) {
            let t = n.as_f64()?.trunc();
            return (t >= f64::from(i32::MIN) && t <= f64::from(i32::MAX)).then_some(t as i32);
        }
        self.as_str()?.trim().parse().ok()
    }

    fn time(self) -> Option<i64> {
        match self {
            Self::Indexed(n) => parse_value_timestamp_micros(n.scalar()?),
            Self::Text(s) => parse_timestamp_micros(s),
            Self::Int(i) => epoch_i64_to_micros(i),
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

// The writer has already validated all nested values and their key order.
// Only two nested strings can supply columns in the absence of root fields.
fn nested_text<'a>(bytes: &'a [u8], key: &str) -> Result<Option<&'a str>, wire::WireError> {
    let mut r = wire::WireReader::new(bytes);
    while let Some((tag, wt)) = r.next_tag()? {
        if (tag, wt) != (1, wire::WIRE_LEN_DELIM) {
            r.skip(wt)?;
            continue;
        }
        let (name, value) = wire::read_otlp_kv(r.read_len_delimited()?)?;
        if name == key {
            return match wire::last_any_value(value.unwrap_or_default())? {
                Some(Kv::Str(text)) => Ok(Some(text)),
                // The projected string is base64, not the wire bytes.
                Some(Kv::Bytes(_)) => Err(wire::WireError::new("encoded text")),
                _ => Ok(None),
            };
        }
    }
    Ok(None)
}

#[derive(Default)]
pub(super) struct OcsfEventPayload<'a> {
    invalid: bool,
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
        binary: bool,
        dst: &'a mut String,
        record: &'a mut RecordArena,
    ) -> Result<(Self, &'a str), TransformOutcome> {
        let initial = || Self {
            log_name: non_empty_trimmed(Some(subject)),
            ..Self::default()
        };
        let mut event = initial();
        let mut index = !binary;
        let json = if binary {
            if bytes.first() != Some(&0x0a) {
                return Err(collector::invalid());
            }
            dst.clear();
            let count = wire::project_collector_fields(bytes, dst, |key, value, span| {
                if index {
                    return;
                }
                let field = match value {
                    None => Field::Null,
                    Some(Kv::Int(v)) => Field::Int(v),
                    Some(Kv::Str(v)) => Field::Text(v),
                    Some(Kv::Bool(_)) => Field::Other,
                    Some(Kv::KvList(map)) => {
                        let nested = match key {
                            "metadata" => {
                                nested_text(map, "event_type").map(|v| event.metadata_type = v)
                            }
                            "src_endpoint" => nested_text(map, "ip").map(|v| event.endpoint_ip = v),
                            _ => Ok(()),
                        };
                        index = nested.is_err();
                        Field::Container(span.start, span.end)
                    }
                    Some(Kv::Array(_)) => Field::Container(span.start, span.end),
                    // Match the storage representation of base64 and floats,
                    // including non-finite values mapped to null.
                    Some(Kv::Bytes(_) | Kv::Double(_)) => {
                        index = true;
                        return;
                    }
                };
                event.set(key, field);
            })
            .map_err(|_| collector::invalid())?;
            if count == 0 {
                return Err(collector::invalid());
            }
            // The Axis classifier walks arbitrary fields inside unmapped.
            index |= event.log_provider == Some(axis_rule::LOG_PROVIDER);
            dst.as_str()
        } else {
            if !super::super::lazy_json::is_json_object(bytes) {
                return Err(invalid("OCSF event payload must be a JSON object"));
            }
            simdutf8::basic::from_utf8(bytes).map_err(|_| invalid("Invalid UTF-8"))?
        };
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

    fn set(&mut self, key: &str, value: Field<'a>) {
        match key {
            "class_uid" => self.class_uid = value.integer(),
            "category_uid" => self.category_uid = value.integer(),
            "type_uid" => self.type_uid = value.integer(),
            "activity_id" => self.activity_id = value.integer(),
            "severity_id" => self.severity_id = value.integer(),
            "status_id" => self.status_id = value.integer(),
            "time" => self.time = value.time(),
            "metadata" => self.metadata = Some(value),
            "unmapped" => self.unmapped = Some(value),
            "device" => self.device = Some(value),
            "observables" => self.observables = Some(value),
            "actor" => self.actor = Some(value),
            "src_endpoint" => self.src_endpoint = Some(value),
            "dst_endpoint" => self.dst_endpoint = Some(value),
            "raw_data" => {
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
