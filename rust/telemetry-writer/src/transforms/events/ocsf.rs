// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//! OCSF Events (`events.>`) and PowerDNS (`pdns.ocsf`) transform.

use std::borrow::Cow;

use serde::Deserialize;
use sonic_rs::{JsonValueTrait, LazyValue};

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::ids::{deterministic_uuid_v7_bytes, timestamp_ms_from_micros};
use crate::transforms::logs::wire::row_rejected;
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::helpers::{
    EventRowFields, match_row, non_empty_trimmed,
    normalize_raw_utf8, parse_lazy_timestamp_micros, parse_uuid_v7_bytes, severity_name, sink_for,
    write_event_row,
};
use super::horizon::project_horizon_event;
use super::lazy_json::{is_json_object, json_container_or};

const OCSF_CLASS_DNS_ACTIVITY: i32 = 4003;

fn deserialize_opt_i32<'de, D>(deserializer: D) -> Result<Option<i32>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    struct OptI32Visitor;

    impl<'de> serde::de::Visitor<'de> for OptI32Visitor {
        type Value = Option<i32>;

        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("optional integer, numeric string, or null")
        }

        fn visit_none<E>(self) -> Result<Self::Value, E> {
            Ok(None)
        }

        fn visit_unit<E>(self) -> Result<Self::Value, E> {
            Ok(None)
        }

        fn visit_some<D2: serde::Deserializer<'de>>(self, d: D2) -> Result<Self::Value, D2::Error> {
            d.deserialize_any(self)
        }

        fn visit_i64<E>(self, v: i64) -> Result<Self::Value, E> {
            Ok(i32::try_from(v).ok())
        }

        fn visit_u64<E>(self, v: u64) -> Result<Self::Value, E> {
            Ok(i32::try_from(v).ok())
        }

        fn visit_f64<E>(self, v: f64) -> Result<Self::Value, E> {
            let t = v.trunc();
            Ok((t >= f64::from(i32::MIN) && t <= f64::from(i32::MAX)).then_some(t as i32))
        }

        fn visit_str<E>(self, s: &str) -> Result<Self::Value, E> {
            Ok(s.trim().parse::<i32>().ok())
        }

        fn visit_bool<E>(self, _v: bool) -> Result<Self::Value, E> {
            Ok(None)
        }

        fn visit_seq<A: serde::de::SeqAccess<'de>>(
            self,
            mut seq: A,
        ) -> Result<Self::Value, A::Error> {
            while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
            Ok(None)
        }

        fn visit_map<A: serde::de::MapAccess<'de>>(
            self,
            mut map: A,
        ) -> Result<Self::Value, A::Error> {
            while map
                .next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?
                .is_some()
            {}
            Ok(None)
        }
    }

    deserializer.deserialize_option(OptI32Visitor)
}

fn deserialize_double_option<'de, D>(
    deserializer: D,
) -> Result<Option<Option<Cow<'de, str>>>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    super::lazy_json::optional_text(deserializer).map(Some)
}

fn deserialize_double_option_lazy<'de, D>(
    deserializer: D,
) -> Result<Option<Option<LazyValue<'de>>>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    Option::<LazyValue<'de>>::deserialize(deserializer).map(Some)
}

fn as_str_opt<'a>(opt: &'a Option<Cow<'a, str>>) -> Option<&'a str> {
    opt.as_deref()
}

#[derive(Deserialize)]
struct OcsfEventPayload<'a> {
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    schema: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    temporality: Option<LazyValue<'a>>,
    #[serde(borrow, default)]
    points: Option<LazyValue<'a>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    id: Option<Cow<'a, str>>,
    #[serde(default, deserialize_with = "deserialize_opt_i32")]
    class_uid: Option<i32>,
    #[serde(default, deserialize_with = "deserialize_opt_i32")]
    category_uid: Option<i32>,
    #[serde(default, deserialize_with = "deserialize_opt_i32")]
    type_uid: Option<i32>,
    #[serde(default, deserialize_with = "deserialize_opt_i32")]
    activity_id: Option<i32>,
    #[serde(default, deserialize_with = "deserialize_opt_i32")]
    severity_id: Option<i32>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    severity: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    source: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    src_endpoint_ip: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    firewall_rule_name: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    source_type: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    message: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    activity_name: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    status: Option<Cow<'a, str>>,
    #[serde(default, deserialize_with = "deserialize_opt_i32")]
    status_id: Option<i32>,
    #[serde(borrow, default, deserialize_with = "deserialize_double_option")]
    log_name: Option<Option<Cow<'a, str>>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    log_provider: Option<Cow<'a, str>>,
    #[serde(borrow, default, alias = "traceId")]
    trace_id: Option<Cow<'a, str>>,
    #[serde(borrow, default, alias = "spanId")]
    span_id: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    log_level: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    status_code: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    status_detail: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    log_version: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "deserialize_double_option_lazy")]
    raw_data: Option<Option<LazyValue<'a>>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    event_type: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    time: Option<LazyValue<'a>>,
    #[serde(borrow, default)]
    metadata: Option<LazyValue<'a>>,
    #[serde(borrow, default)]
    unmapped: Option<LazyValue<'a>>,
    #[serde(borrow, default)]
    device: Option<LazyValue<'a>>,
    #[serde(borrow, default)]
    observables: Option<LazyValue<'a>>,
    #[serde(borrow, default)]
    actor: Option<LazyValue<'a>>,
    #[serde(borrow, default)]
    src_endpoint: Option<LazyValue<'a>>,
    #[serde(borrow, default)]
    dst_endpoint: Option<LazyValue<'a>>,
}

/// Transforms `events.>` and `pdns.ocsf` payloads into `TableId::Events`,
/// fail-open Horizon projections, and stateful alert `Candidate`s.
pub fn transform_events(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    _arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    if !is_json_object(msg.payload) {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_json".to_owned(),
            detail: "OCSF event payload must be a JSON object".to_owned(),
        });
    }
    let payload: OcsfEventPayload<'_> = match sonic_rs::from_slice(msg.payload) {
        Ok(p) => p,
        Err(err) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: err.to_string(),
            });
        }
    };

    // Reject mis-bucketed metric payloads on the OCSF events stream.
    if payload
        .schema
        .as_deref()
        .is_some_and(|s| s.starts_with("serviceradar.metric"))
        || payload.temporality.is_some()
        || payload.points.is_some()
    {
        return Ok(TransformOutcome::DeadLetter {
            reason: "metric_on_events_stream".to_owned(),
            detail: format!("schema={:?}", payload.schema),
        });
    }

    let Some(raw_id) = non_empty_trimmed(payload.id.as_deref()) else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "missing_id".to_owned(),
            detail: "OCSF event missing non-empty id".to_owned(),
        });
    };

    let (Some(class_uid), Some(category_uid), Some(type_uid), Some(activity_id)) = (
        payload.class_uid.filter(|&v| v != 0),
        payload.category_uid.filter(|&v| v != 0),
        payload.type_uid.filter(|&v| v != 0),
        payload.activity_id.filter(|&v| v != 0),
    ) else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "missing_required_ocsf_fields".to_owned(),
            detail: "class_uid, category_uid, type_uid, and activity_id must be non-zero"
                .to_owned(),
        });
    };

    // `pdns.ocsf` accepts DNS Activity (class_uid == 4003) exclusively.
    if msg.subject == "pdns.ocsf" && class_uid != OCSF_CLASS_DNS_ACTIVITY {
        return Ok(TransformOutcome::DeadLetter {
            reason: "non_dns_event_on_pdns".to_owned(),
            detail: format!("expected class_uid=4003, got {class_uid}"),
        });
    }

    let time_us = payload
        .time
        .as_ref()
        .and_then(parse_lazy_timestamp_micros)
        .unwrap_or(msg.received_at_us);
    let id_bytes = parse_uuid_v7_bytes(raw_id).unwrap_or_else(|| {
        deterministic_uuid_v7_bytes(timestamp_ms_from_micros(time_us), raw_id.as_bytes())
    });
    let mut id_buf = [0u8; 36];
    crate::transforms::ids::format_uuid_bytes_lower(&id_bytes, &mut id_buf);
    let id_str = std::str::from_utf8(&id_buf).unwrap_or("");
    let severity_id = payload.severity_id.unwrap_or(1);
    let severity = non_empty_trimmed(payload.severity.as_deref())
        .unwrap_or_else(|| severity_name(severity_id));

    // Absent key defaults to subject / raw payload; explicit JSON null stays null.
    let log_name = match payload.log_name.as_ref() {
        Some(v) => v.as_deref(),
        None => non_empty_trimmed(Some(msg.subject)),
    };
    let raw_payload_utf8 = normalize_raw_utf8(msg.payload);
    let raw_data = match payload.raw_data.as_ref() {
        Some(Some(lv)) => lv.as_str(),
        Some(None) => None,
        None => Some(raw_payload_utf8.as_ref()),
    };

    let metadata_json = json_container_or(payload.metadata.as_ref(), "{}");
    let unmapped_json = json_container_or(payload.unmapped.as_ref(), "{}");
    let device_json = json_container_or(payload.device.as_ref(), "{}");
    let observables_json = json_container_or(payload.observables.as_ref(), "[]");
    let actor_json = json_container_or(payload.actor.as_ref(), "{}");
    let src_endpoint_json = json_container_or(payload.src_endpoint.as_ref(), "{}");
    let dst_endpoint_json = json_container_or(payload.dst_endpoint.as_ref(), "{}");

    let src_endpoint_ip_lv = match payload.src_endpoint.as_ref() {
        Some(v) => v.get("ip"),
        None => None,
    };
    let src_endpoint_ip = payload
        .src_endpoint_ip
        .as_deref()
        .or_else(|| src_endpoint_ip_lv.as_ref().and_then(|v| v.as_str()));

    let event_type_lv = match payload.metadata.as_ref() {
        Some(m) => m.get("event_type"),
        None => None,
    };
    let event_type = payload
        .event_type
        .as_deref()
        .or_else(|| event_type_lv.as_ref().and_then(|v| v.as_str()));

    let row = EventRowFields {
        id: id_bytes,
        time_us,
        class_uid,
        category_uid,
        type_uid,
        activity_id,
        severity_id,
        severity: Some(severity),
        source: as_str_opt(&payload.source),
        src_endpoint_ip,
        firewall_rule_name: as_str_opt(&payload.firewall_rule_name),
        source_type: as_str_opt(&payload.source_type),
        message: as_str_opt(&payload.message),
        activity_name: as_str_opt(&payload.activity_name),
        status: as_str_opt(&payload.status),
        status_id: payload.status_id,
        log_name,
        log_provider: as_str_opt(&payload.log_provider),
        trace_id: as_str_opt(&payload.trace_id),
        span_id: as_str_opt(&payload.span_id),
        log_level: as_str_opt(&payload.log_level),
        metadata_json,
        unmapped_json,
        device_json,
        observables_json,
        status_code: as_str_opt(&payload.status_code),
        status_detail: as_str_opt(&payload.status_detail),
        log_version: as_str_opt(&payload.log_version),
        actor_json,
        src_endpoint_json,
        dst_endpoint_json,
        raw_data,
        created_at_us: msg.received_at_us,
        event_type,
    };

    if let Some(sink) = sink_for(sinks, TableId::Events)
        && let Err(err) = write_event_row(sink, ctx.msg_idx, &row)
    {
        return Ok(row_rejected(&err));
    }

    // Fail-open Horizon projection when `log_name` starts with `"horizon."`.
    if let Some(ln) = log_name
        && payload.unmapped.is_some()
        && ln.starts_with("horizon.")
        && let Ok(unmapped_val) = serde_json::from_str::<serde_json::Value>(unmapped_json)
        && let Err(err) = project_horizon_event(
            ln,
            time_us,
            &unmapped_val,
            unmapped_json,
            msg.received_at_us,
            ctx,
            sinks,
            outputs,
        )
    {
        return Ok(row_rejected(&err));
    }

    // Stateful alert rule evaluation (fast-path skip when no rule set loaded).
    if ctx
        .snapshots
        .rule_set
        .load()
        .is_some_and(|s| s.value.index.stats().event_rules > 0)
    {
        match_row(ctx, &row, id_str, outputs);
    }

    Ok(TransformOutcome::Stored)
}
