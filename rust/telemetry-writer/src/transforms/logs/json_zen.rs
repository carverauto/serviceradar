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

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::ids::timestamp_ms_from_micros;
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};
use serde_json::Value;

use super::COLLECTOR_COLUMN_PREFIX;
use super::helpers::{
    derive_log_row_uuid, json_extract_body, json_int_field, json_object_field, json_observed_time,
    json_scalar_text, json_scope, json_sender_time, json_service_field, json_severity,
    normalize_hex_span_id, normalize_hex_trace_id, source_kind,
};
use super::rules_promo::evaluate_log_rules;
use super::wire;

pub(super) fn transform_json_log(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    _arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    let mut value: Value = match serde_json::from_slice(msg.payload) {
        Ok(v) => v,
        Err(err) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json_log".to_owned(),
                detail: err.to_string(),
            });
        }
    };
    if !value.is_object() {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_json_log_shape".to_owned(),
            detail: "expected JSON object".to_owned(),
        });
    }
    super::nul::replace_nul_in_value(&mut value);

    if let Some(bundle) = ctx.snapshots.zen_bundle.load()
        && let Some(entry) = bundle.value.bundle_for(msg.stream, msg.subject)
    {
        if let Err(err) = entry.rules.normalize_value(&mut value) {
            return Ok(TransformOutcome::DeadLetter {
                reason: "zen_normalization_failed".into(),
                detail: err.to_string(),
            });
        }
        super::nul::replace_nul_in_value(&mut value);
    }

    let Some(obj) = value.as_object() else {
        return Ok(TransformOutcome::AckUnstored);
    };

    let received_ns = msg.received_at_us.saturating_mul(1_000);
    let resource_attrs = json_object_field(
        obj.get("resource_attributes")
            .or_else(|| obj.get("resourceAttributes"))
            .or_else(|| obj.get("resource")),
    );

    let (timestamp_ns, time_fallback_attrs) = json_sender_time(obj, received_ns);
    let observed_ns = json_observed_time(obj, received_ns);
    let timestamp_us = timestamp_ns / 1_000;
    let observed_us = observed_ns / 1_000;

    let trace_id = obj
        .get("trace_id")
        .or_else(|| obj.get("traceId"))
        .and_then(Value::as_str)
        .and_then(normalize_hex_trace_id);
    let span_id = obj
        .get("span_id")
        .or_else(|| obj.get("spanId"))
        .and_then(Value::as_str)
        .and_then(normalize_hex_span_id);
    let trace_flags = trace_id.as_deref().and_then(|_| {
        let raw = json_int_field(
            obj.get("trace_flags")
                .or_else(|| obj.get("traceFlags"))
                .or_else(|| obj.get("flags")),
        )?;
        if raw > 0 && raw <= i64::from(u32::MAX) {
            let low = (raw & 0xff) as i32;
            (low != 0).then_some(low)
        } else {
            None
        }
    });

    let (severity_text, severity_number) = json_severity(obj);
    let body = json_extract_body(obj);
    let event_name = obj
        .get("event_name")
        .or_else(|| obj.get("eventName"))
        .and_then(json_scalar_text)
        .filter(|s| !s.is_empty());
    let source = obj
        .get("source")
        .and_then(json_scalar_text)
        .filter(|s| !s.is_empty())
        .or_else(|| source_kind(msg.subject).map(str::to_owned));
    let source_ip = [
        obj.get("source_ip").or_else(|| obj.get("sourceIp")),
        obj.get("_remote_addr"),
        obj.get("source"),
    ]
    .into_iter()
    .flatten()
    .filter_map(Value::as_str)
    .find_map(|s| wire::extract_ip_address(s).map(|(addr, _)| addr.to_owned()));

    let service_name = json_service_field(
        obj,
        &resource_attrs,
        "service_name",
        "serviceName",
        "service.name",
    )
    .or_else(|| {
        obj.get("application_name")
            .or_else(|| obj.get("applicationName"))
            .or_else(|| obj.get("app_name"))
            .or_else(|| obj.get("appName"))
            .or_else(|| obj.get("host"))
            .or_else(|| obj.get("hostname"))
            .and_then(json_scalar_text)
    })
    .or_else(|| {
        resource_attrs
            .get("host.name")
            .or_else(|| resource_attrs.get("host_name"))
            .and_then(json_scalar_text)
    })
    .filter(|s| !s.is_empty());
    let service_version = json_service_field(
        obj,
        &resource_attrs,
        "service_version",
        "serviceVersion",
        "service.version",
    )
    .filter(|s| !s.is_empty());
    let service_instance = json_service_field(
        obj,
        &resource_attrs,
        "service_instance",
        "serviceInstance",
        "service.instance.id",
    )
    .filter(|s| !s.is_empty());

    let (scope_name, scope_version, scope_attrs) = json_scope(obj);

    let mut attrs = json_object_field(obj.get("attributes"));
    attrs.retain(|k, v| !k.is_empty() && !k.starts_with(COLLECTOR_COLUMN_PREFIX) && !v.is_null());
    for key in ["_remote_addr", "_syslog_format", "_syslog_parse_fallback"] {
        if let Some(v) = obj.get(key)
            && !v.is_null()
        {
            attrs.insert(key.to_owned(), v.clone());
        }
    }
    for (k, v) in time_fallback_attrs {
        attrs.insert(k, v);
    }

    let is_snmp_trap = source.as_deref() == Some("snmp")
        || msg.subject == "logs.snmp"
        || msg.subject.starts_with("logs.snmp.");
    if is_snmp_trap && !attrs.contains_key("device_uid") && !attrs.contains_key("device_id") {
        let partition = (!msg.ingest_partition.is_empty())
            .then_some(msg.ingest_partition)
            .or_else(|| {
                attrs
                    .get("snmp")
                    .and_then(|s| s.get("partition"))
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
            })
            .unwrap_or("default");
        let ip_str = source_ip.as_deref().filter(|s| !s.is_empty()).or_else(|| {
            attrs
                .get("snmp")
                .and_then(|s| s.get("agent_address"))
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
        });
        if let Some(raw_ip) = ip_str
            && let Some((_, parsed_ip)) = wire::extract_ip_address(raw_ip)
            && let Some(snap) = ctx.snapshots.device_attribution.load()
            && let Some(uid) = snap.value.device_by_confirmed_ip(partition, parsed_ip)
        {
            attrs.insert("device_uid".to_owned(), Value::String(uid.to_owned()));
        }
    }

    let mut id_buf = wire::StackStr::<256>::new();
    let msg_identity = wire::format_msg_identity(msg, &mut id_buf);
    let row_uuid = derive_log_row_uuid(
        timestamp_ms_from_micros(timestamp_us),
        msg_identity,
        0,
        msg.payload,
    );

    let mut attrs_json = serde_json::to_string(&attrs).unwrap();
    if super::helpers::put_ingest(&mut attrs_json, 0, msg, &mut outputs.rule_records[1].value)
        .is_err()
    {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_json_log".into(),
            detail: "invalid log attributes".into(),
        });
    }
    let res_json = serde_json::to_string(&Value::Object(resource_attrs.clone()))
        .unwrap_or_else(|_| "{}".to_owned());
    let scope_json =
        serde_json::to_string(&Value::Object(scope_attrs)).unwrap_or_else(|_| "{}".to_owned());

    if let Some(sink) = wire::find_sink(sinks, TableId::Logs) {
        sink.begin_row(ctx.msg_idx);
        sink.push_uuid(&row_uuid); // 0: id
        sink.push_timestamp_micros(timestamp_us); // 1: timestamp
        sink.push_str(msg.ingest_identity); // 2: ingest_identity
        sink.push_opt_str(severity_text.as_deref()); // 3: severity_text
        sink.push_opt_i32(severity_number); // 4: severity_number
        sink.push_opt_str(body.as_deref()); // 5: body
        sink.push_opt_str(service_name.as_deref()); // 6: service_name
        sink.push_opt_str(source.as_deref()); // 7: source
        sink.push_str(msg.ingest_agent_id); // 8: ingest_agent_id
        sink.push_str(msg.ingest_partition); // 9: ingest_partition
        sink.push_opt_str(trace_id.as_deref()); // 10: trace_id
        sink.push_opt_str(span_id.as_deref()); // 11: span_id
        sink.push_opt_str(event_name.as_deref()); // 12: event_name
        sink.push_opt_str(source_ip.as_deref()); // 13: source_ip
        sink.push_opt_str(service_version.as_deref()); // 14: service_version
        sink.push_opt_timestamp_micros(Some(observed_us)); // 15: observed_timestamp
        sink.push_opt_i32(trace_flags); // 16: trace_flags
        sink.push_opt_str(service_instance.as_deref()); // 17: service_instance
        sink.push_opt_str(scope_name.as_deref()); // 18: scope_name
        sink.push_opt_str(scope_version.as_deref()); // 19: scope_version
        sink.push_json_raw(&scope_json); // 20: scope_attributes
        sink.push_json_raw(&attrs_json); // 21: attributes
        sink.push_json_raw(&res_json); // 22: resource_attributes
        sink.push_timestamp_micros(msg.received_at_us); // 23: created_at
        if let Err(err) = sink.end_row() {
            return Ok(wire::row_rejected(&err));
        }
    }

    if let Some(svc) = service_name.as_deref()
        && !svc.is_empty()
    {
        wire::emit_service_catalog_observation(msg, "logs", svc, outputs);
    }

    if let Some(snap) = ctx.snapshots.rule_set.load()
        && let Err(err) = evaluate_log_rules(
            &snap.value,
            msg,
            ctx,
            sinks,
            outputs,
            &row_uuid,
            timestamp_us,
            severity_number,
            severity_text.as_deref(),
            body.as_deref(),
            service_name.as_deref(),
            source.as_deref(),
            source_ip.as_deref(),
            trace_id.as_deref(),
            span_id.as_deref(),
            None,
            (&attrs_json, &res_json),
            serde_json::from_str(&attrs_json).unwrap(),
            Value::Object(resource_attrs),
        )
    {
        return Ok(wire::row_rejected(&err));
    }

    Ok(TransformOutcome::Stored)
}
