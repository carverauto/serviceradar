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

use serde_json::Value;
use serviceradar_rule_index::Node;
use sonic_rs::{JsonValueTrait, LazyValue};

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::ids::{deterministic_uuid_v7_bytes, timestamp_ms_from_micros};
use crate::transforms::logs::wire::row_rejected;
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::axis_rule;
use super::helpers::{
    EventRowFields, non_empty_trimmed, parse_uuid_v7_bytes, parse_value_timestamp_micros,
    severity_name, sink_for, write_event_row,
};
use super::horizon::project_horizon_event;
use super::lazy_json::is_json_object;
use super::match_row;

const OCSF_CLASS_DNS_ACTIVITY: i32 = 4003;

fn integer(value: Node<'_>) -> Option<i32> {
    match value.scalar()? {
        Value::Number(n) => {
            let t = n.as_f64()?.trunc();
            (t >= f64::from(i32::MIN) && t <= f64::from(i32::MAX)).then_some(t as i32)
        }
        Value::String(s) => s.trim().parse().ok(),
        _ => None,
    }
}

fn container<'a>(node: Node<'a>, json: &'a str) -> Option<&'a str> {
    if let Some(raw) = node.raw_container(json) {
        return Some(raw);
    }
    let text = node.as_str()?;
    let inner = sonic_rs::from_str::<LazyValue<'_>>(text).ok()?;
    (inner.is_object() || inner.is_array()).then_some(text)
}

#[derive(Default)]
struct OcsfEventPayload<'a> {
    class_uid: Option<i32>,
    category_uid: Option<i32>,
    type_uid: Option<i32>,
    activity_id: Option<i32>,
    severity_id: Option<i32>,
    status_id: Option<i32>,
    time: Option<Node<'a>>,
    metadata: Option<Node<'a>>,
    unmapped: Option<Node<'a>>,
    device: Option<Node<'a>>,
    observables: Option<Node<'a>>,
    actor: Option<Node<'a>>,
    src_endpoint: Option<Node<'a>>,
    dst_endpoint: Option<Node<'a>>,
    raw_data: Option<&'a str>,
    metric: bool,
    schema: Option<&'a str>,
    id: Option<&'a str>,
    severity: Option<&'a str>,
    source: Option<&'a str>,
    src_endpoint_ip: Option<&'a str>,
    firewall_rule_name: Option<&'a str>,
    source_type: Option<&'a str>,
    message: Option<&'a str>,
    activity_name: Option<&'a str>,
    status: Option<&'a str>,
    log_name: Option<&'a str>,
    log_provider: Option<&'a str>,
    trace_id: Option<&'a str>,
    span_id: Option<&'a str>,
    log_level: Option<&'a str>,
    status_code: Option<&'a str>,
    status_detail: Option<&'a str>,
    log_version: Option<&'a str>,
    event_type: Option<&'a str>,
}

/// Transforms `events.>` and `pdns.ocsf` payloads into `TableId::Events`,
/// fail-open Horizon projections, and stateful alert `Candidate`s.
pub fn transform_events(
    dataset: crate::tables::DatasetId,
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let json = if super::collector::binary_event(dataset, msg.subject) {
        let Some(fields) = super::collector::project(msg.payload, &mut arena.collector_fields)
        else {
            return Ok(super::collector::invalid());
        };
        fields
    } else {
        if !is_json_object(msg.payload) {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: "OCSF event payload must be a JSON object".to_owned(),
            });
        }
        let Ok(json) = simdutf8::basic::from_utf8(msg.payload) else {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: "Invalid UTF-8".to_owned(),
            });
        };
        json
    };
    if !arena.event_record.decode(json) {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_json".to_owned(),
            detail: "Invalid OCSF JSON".to_owned(),
        });
    }
    let mut payload = OcsfEventPayload::default();
    let mut invalid = arena.event_record.duplicate_root_keys;
    let mut trace_seen = false;
    let mut span_seen = false;
    let mut explicit_raw_data = false;
    payload.log_name = non_empty_trimmed(Some(msg.subject));
    payload.raw_data = Some(json);
    arena
        .event_record
        .root()
        .for_each_field(|key, value| match key {
            "class_uid" => payload.class_uid = integer(value),
            "category_uid" => payload.category_uid = integer(value),
            "type_uid" => payload.type_uid = integer(value),
            "activity_id" => payload.activity_id = integer(value),
            "severity_id" => payload.severity_id = integer(value),
            "status_id" => payload.status_id = integer(value),
            "time" => payload.time = Some(value),
            "metadata" => payload.metadata = Some(value),
            "unmapped" => payload.unmapped = Some(value),
            "device" => payload.device = Some(value),
            "observables" => payload.observables = Some(value),
            "actor" => payload.actor = Some(value),
            "src_endpoint" => payload.src_endpoint = Some(value),
            "dst_endpoint" => payload.dst_endpoint = Some(value),
            "raw_data" => {
                explicit_raw_data = true;
                payload.raw_data = value.as_str();
            }
            "temporality" | "points" => payload.metric |= !value.is_null(),
            _ => {
                let target = match key {
                    "schema" => &mut payload.schema,
                    "id" => &mut payload.id,
                    "severity" => &mut payload.severity,
                    "source" => &mut payload.source,
                    "src_endpoint_ip" => &mut payload.src_endpoint_ip,
                    "firewall_rule_name" => &mut payload.firewall_rule_name,
                    "source_type" => &mut payload.source_type,
                    "message" => &mut payload.message,
                    "activity_name" => &mut payload.activity_name,
                    "status" => &mut payload.status,
                    "log_name" => &mut payload.log_name,
                    "log_provider" => &mut payload.log_provider,
                    "trace_id" | "traceId" => {
                        invalid |= trace_seen;
                        trace_seen = true;
                        &mut payload.trace_id
                    }
                    "span_id" | "spanId" => {
                        invalid |= span_seen;
                        span_seen = true;
                        &mut payload.span_id
                    }
                    "log_level" => &mut payload.log_level,
                    "status_code" => &mut payload.status_code,
                    "status_detail" => &mut payload.status_detail,
                    "log_version" => &mut payload.log_version,
                    "event_type" => &mut payload.event_type,
                    _ => return,
                };
                *target = value.as_str();
                invalid |= target.is_none() && !value.is_null();
            }
        });
    if invalid {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_json".to_owned(),
            detail: "Duplicate or invalid OCSF field".to_owned(),
        });
    }

    // Reject mis-bucketed metric payloads on the OCSF events stream.
    if payload
        .schema
        .is_some_and(|s| s.starts_with("serviceradar.metric"))
        || payload.metric
    {
        return Ok(TransformOutcome::DeadLetter {
            reason: "metric_on_events_stream".to_owned(),
            detail: format!("schema={:?}", payload.schema),
        });
    }

    let Some(raw_id) = non_empty_trimmed(payload.id) else {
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
    if dataset == crate::tables::DatasetId::PowerDns && class_uid != OCSF_CLASS_DNS_ACTIVITY {
        return Ok(TransformOutcome::DeadLetter {
            reason: "non_dns_event_on_pdns".to_owned(),
            detail: format!("expected class_uid=4003, got {class_uid}"),
        });
    }

    let time_us = payload
        .time
        .and_then(Node::scalar)
        .and_then(parse_value_timestamp_micros)
        .unwrap_or(msg.received_at_us);
    let id_bytes = parse_uuid_v7_bytes(raw_id).unwrap_or_else(|| {
        deterministic_uuid_v7_bytes(timestamp_ms_from_micros(time_us), raw_id.as_bytes())
    });
    let mut id_buf = [0u8; 36];
    crate::transforms::ids::format_uuid_bytes_lower(&id_bytes, &mut id_buf);
    let id_str = std::str::from_utf8(&id_buf).unwrap_or("");
    let axis = axis_rule::classify(payload.log_provider, payload.unmapped);
    let severity_id = axis
        .as_ref()
        .map_or_else(|| payload.severity_id.unwrap_or(1), |c| c.severity_id);
    use crate::transforms::logs::nul;
    let severity = nul::replace_nul_cow(axis.as_ref().map_or_else(
        || non_empty_trimmed(payload.severity).unwrap_or_else(|| severity_name(severity_id)),
        |c| c.severity,
    ));
    let source = nul::replace_nul_opt(payload.source);
    let src_endpoint_ip = nul::replace_nul_opt(
        payload
            .src_endpoint_ip
            .or_else(|| payload.src_endpoint?.get("ip")?.as_str()),
    );
    let firewall_rule_name = nul::replace_nul_opt(payload.firewall_rule_name);
    let source_type = nul::replace_nul_opt(payload.source_type);
    let message = match axis.as_ref() {
        Some(c) => Some(nul::replace_nul_cow(axis_rule::format_message(
            &mut arena.scratch_str,
            c.topic,
            c.state,
        ))),
        None => nul::replace_nul_opt(payload.message),
    };
    let activity_name = nul::replace_nul_opt(payload.activity_name);
    let status = nul::replace_nul_opt(payload.status);
    let log_name = nul::replace_nul_opt(payload.log_name);
    let log_provider = nul::replace_nul_opt(payload.log_provider);
    let trace_id = nul::replace_nul_opt(payload.trace_id);
    let span_id = nul::replace_nul_opt(payload.span_id);
    let log_level = nul::replace_nul_opt(
        axis.as_ref()
            .map_or(payload.log_level, |c| Some(c.log_level)),
    );
    let status_code = nul::replace_nul_opt(payload.status_code);
    let status_detail = nul::replace_nul_opt(payload.status_detail);
    let log_version = nul::replace_nul_opt(payload.log_version);
    let event_type = nul::replace_nul_opt(
        payload
            .event_type
            .or_else(|| payload.metadata?.get("event_type")?.as_str()),
    );
    let raw_data = payload.raw_data.map(|r| {
        if explicit_raw_data {
            nul::replace_nul_cow(r)
        } else {
            nul::replace_json_nul_cow(r)
        }
    });
    use std::borrow::Cow;
    let metadata_json = payload
        .metadata
        .and_then(|v| container(v, json))
        .map(nul::replace_json_nul_cow)
        .unwrap_or(Cow::Borrowed("{}"));
    let unmapped_json = payload
        .unmapped
        .and_then(|v| container(v, json))
        .map(nul::replace_json_nul_cow)
        .unwrap_or(Cow::Borrowed("{}"));
    let device_json = payload
        .device
        .and_then(|v| container(v, json))
        .map(nul::replace_json_nul_cow)
        .unwrap_or(Cow::Borrowed("{}"));
    let observables_json = payload
        .observables
        .and_then(|v| container(v, json))
        .map(nul::replace_json_nul_cow)
        .unwrap_or(Cow::Borrowed("[]"));
    let actor_json = payload
        .actor
        .and_then(|v| container(v, json))
        .map(nul::replace_json_nul_cow)
        .unwrap_or(Cow::Borrowed("{}"));
    let src_endpoint_json = payload
        .src_endpoint
        .and_then(|v| container(v, json))
        .map(nul::replace_json_nul_cow)
        .unwrap_or(Cow::Borrowed("{}"));
    let dst_endpoint_json = payload
        .dst_endpoint
        .and_then(|v| container(v, json))
        .map(nul::replace_json_nul_cow)
        .unwrap_or(Cow::Borrowed("{}"));

    let row = EventRowFields {
        id: id_bytes,
        time_us,
        class_uid,
        category_uid,
        type_uid,
        activity_id,
        severity_id,
        severity: Some(severity.as_ref()),
        source: source.as_deref(),
        src_endpoint_ip: src_endpoint_ip.as_deref(),
        firewall_rule_name: firewall_rule_name.as_deref(),
        source_type: source_type.as_deref(),
        message: message.as_deref(),
        activity_name: activity_name.as_deref(),
        status: status.as_deref(),
        status_id: payload.status_id,
        log_name: log_name.as_deref(),
        log_provider: log_provider.as_deref(),
        trace_id: trace_id.as_deref(),
        span_id: span_id.as_deref(),
        log_level: log_level.as_deref(),
        metadata_json: metadata_json.as_ref(),
        unmapped_json: unmapped_json.as_ref(),
        device_json: device_json.as_ref(),
        observables_json: observables_json.as_ref(),
        status_code: status_code.as_deref(),
        status_detail: status_detail.as_deref(),
        log_version: log_version.as_deref(),
        actor_json: actor_json.as_ref(),
        src_endpoint_json: src_endpoint_json.as_ref(),
        dst_endpoint_json: dst_endpoint_json.as_ref(),
        raw_data: raw_data.as_deref(),
        created_at_us: msg.received_at_us,
        event_type: event_type.as_deref(),
    };

    if let Some(sink) = sink_for(sinks, TableId::Events)
        && let Err(err) = write_event_row(sink, ctx.msg_idx, &row)
    {
        return Ok(row_rejected(&err));
    }

    // Fail-open Horizon projection when `log_name` starts with `"horizon."`.
    if let Some(ln) = log_name.as_deref()
        && payload.unmapped.is_some_and(|v| !v.is_null())
        && ln.starts_with("horizon.")
        && let Ok(unmapped_val) = serde_json::from_str::<serde_json::Value>(unmapped_json.as_ref())
        && let Err(err) = project_horizon_event(
            ln,
            time_us,
            &unmapped_val,
            unmapped_json.as_ref(),
            outputs
                .processing_time_us
                .unwrap_or_else(|| chrono::Utc::now().timestamp_micros()),
            ctx,
            sinks,
            outputs,
        )
    {
        return Ok(row_rejected(&err));
    }

    match_row(ctx, &row, id_str, outputs);

    Ok(TransformOutcome::Stored)
}
