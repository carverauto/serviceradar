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

//! Falco runtime security events (`falco.logs`) transform.

use std::borrow::Cow;
use std::fmt::Write as _;

use serde::Deserialize;
use sonic_rs::{JsonValueTrait, LazyValue};

use crate::arena::{ScratchArena, TableRowSink};
use crate::tables::TableId;
use crate::transforms::ids::{deterministic_uuid_v7_bytes, timestamp_ms_from_micros};
use crate::transforms::logs::wire::{push_json_str, row_rejected};
use crate::transforms::{
    MessageView, TransformContext, TransformError, TransformOutcome, TransformOutputs,
};

use super::helpers::{
    EventRowFields, LogRowFields, OCSF_ACTIVITY_CREATE, non_empty_trimmed, normalize_raw_utf8,
    parse_lazy_timestamp_micros, parse_uuid_v7_bytes, severity_name, sha256_hex, sink_for,
    status_name, write_event_row, write_log_row,
};
use super::lazy_json::{is_json_object, lazy_non_empty_str, push_kv_str};
use super::match_row;

const OCSF_CATEGORY_FINDINGS: i32 = 2;
const OCSF_STATUS_FAILURE: i32 = 2;
const OCSF_STATUS_SUCCESS: i32 = 1;
const OCSF_STATUS_OTHER: i32 = 99;

fn severity_to_otel_number(severity_id: i32) -> i32 {
    match severity_id {
        6 => 24,
        5 => 20,
        4 => 17,
        3 => 13,
        2 => 9,
        1 => 5,
        _ => 1,
    }
}

#[derive(Deserialize)]
struct FalcoPayload<'a> {
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    uuid: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    rule: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    priority: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    output: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    output_fields: Option<LazyValue<'a>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    hostname: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    source: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    agent_id: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    source_ip: Option<Cow<'a, str>>,
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    device_ip: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    tags: Option<Vec<Cow<'a, str>>>,
    #[serde(borrow, default)]
    time: Option<LazyValue<'a>>,
}

#[inline]
fn push_json_opt_str(out: &mut String, val: Option<&str>) {
    match val {
        Some(s) => push_json_str(out, s),
        None => out.push_str("null"),
    }
}

fn falco_priority_to_ocsf(priority: Option<&str>) -> (i32, i32) {
    let Some(p) = non_empty_trimmed(priority) else {
        return (0, OCSF_STATUS_OTHER);
    };
    match p.to_ascii_lowercase().as_str() {
        "emergency" | "alert" => (6, OCSF_STATUS_FAILURE),
        "critical" => (5, OCSF_STATUS_FAILURE),
        "error" | "err" => (4, OCSF_STATUS_FAILURE),
        "warning" | "warn" => (3, OCSF_STATUS_FAILURE),
        "notice" => (2, OCSF_STATUS_SUCCESS),
        "informational" | "info" | "debug" => (1, OCSF_STATUS_SUCCESS),
        _ => (0, OCSF_STATUS_OTHER),
    }
}

/// Transforms `falco.logs` JSON payloads into BOTH `TableId::Logs` and
/// `TableId::Events` (auto-promotes all!), emits `ServiceCatalogObservation`,
/// and routes promoted events through stateful alert rules.
pub fn transform_falco(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    if !is_json_object(msg.payload) {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_json".to_owned(),
            detail: "Falco payload must be a JSON object".to_owned(),
        });
    }
    let payload: FalcoPayload<'_> = match sonic_rs::from_slice(msg.payload) {
        Ok(p) => p,
        Err(err) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: err.to_string(),
            });
        }
    };

    let output_fields_lv = match payload.output_fields.as_ref() {
        None => None,
        Some(lv) if lv.is_object() => Some(lv),
        Some(_) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: "output_fields must be an object or null".to_owned(),
            });
        }
    };

    let subject = non_empty_trimmed(Some(msg.subject)).unwrap_or("falco.unknown");
    let raw_hash = sha256_hex(msg.payload);
    let raw_hash_str = std::str::from_utf8(&raw_hash).unwrap_or("");

    let output_fields_raw = output_fields_lv.map(LazyValue::as_raw_str).unwrap_or("{}");
    let mut evt_time_lv = None;
    let mut k8s_node_lv = None;
    let mut host_name_lv = None;
    let mut evt_hostname_lv = None;
    let mut k8s_ns_lv = None;
    let mut k8s_pod_lv = None;
    let mut container_id_lv = None;
    let mut container_name_lv = None;
    let mut proc_name_lv = None;
    let mut user_name_lv = None;
    let mut sr_agent_id_lv = None;
    let mut srr_agent_id_lv = None;
    let mut agent_id_lv = None;
    let mut fd_sip_lv = None;
    let mut evt_arg_sip_lv = None;
    let mut sr_device_ip_lv = None;
    let mut sr_source_ip_lv = None;
    let mut srr_device_ip_lv = None;
    let mut srr_source_ip_lv = None;
    let mut host_ip_lv = None;
    let mut evt_host_ip_lv = None;
    let mut out_source_ip_lv = None;
    if output_fields_lv.is_some() {
        for entry in sonic_rs::to_object_iter(output_fields_raw) {
            let Ok((k, v)) = entry else { break };
            match k.as_ref() {
                "evt.time" => evt_time_lv = Some(v),
                "k8s.node.name" => k8s_node_lv = Some(v),
                "host.name" => host_name_lv = Some(v),
                "evt.hostname" => evt_hostname_lv = Some(v),
                "k8s.ns.name" => k8s_ns_lv = Some(v),
                "k8s.pod.name" => k8s_pod_lv = Some(v),
                "container.id" => container_id_lv = Some(v),
                "container.name" => container_name_lv = Some(v),
                "proc.name" => proc_name_lv = Some(v),
                "user.name" => user_name_lv = Some(v),
                "service_radar.agent_id" => sr_agent_id_lv = Some(v),
                "serviceradar.agent_id" => srr_agent_id_lv = Some(v),
                "agent_id" => agent_id_lv = Some(v),
                "fd.sip" => fd_sip_lv = Some(v),
                "evt.arg.sip" => evt_arg_sip_lv = Some(v),
                "service_radar.device_ip" => sr_device_ip_lv = Some(v),
                "service_radar.source_ip" => sr_source_ip_lv = Some(v),
                "serviceradar.device_ip" => srr_device_ip_lv = Some(v),
                "serviceradar.source_ip" => srr_source_ip_lv = Some(v),
                "host.ip" => host_ip_lv = Some(v),
                "evt.host.ip" => evt_host_ip_lv = Some(v),
                "source_ip" => out_source_ip_lv = Some(v),
                _ => {}
            }
        }
    }

    let event_time_us = payload
        .time
        .as_ref()
        .and_then(parse_lazy_timestamp_micros)
        .or_else(|| evt_time_lv.as_ref().and_then(parse_lazy_timestamp_micros))
        .unwrap_or(msg.received_at_us);
    let event_ts_ms = timestamp_ms_from_micros(event_time_us);

    arena.reset_scratch();
    let event_uuid_bytes = if let Some(u) = non_empty_trimmed(payload.uuid.as_deref()) {
        parse_uuid_v7_bytes(u).unwrap_or_else(|| {
            let _ = write!(
                arena.scratch_str,
                "{subject}:uuid:{}",
                u.to_ascii_lowercase()
            );
            deterministic_uuid_v7_bytes(event_ts_ms, arena.scratch_str.as_bytes())
        })
    } else {
        let _ = write!(arena.scratch_str, "{subject}:sha256:{raw_hash_str}");
        deterministic_uuid_v7_bytes(event_ts_ms, arena.scratch_str.as_bytes())
    };
    let mut event_uuid_buf = [0u8; 36];
    crate::transforms::ids::format_uuid_bytes_lower(&event_uuid_bytes, &mut event_uuid_buf);
    let event_uuid_str = std::str::from_utf8(&event_uuid_buf).unwrap_or("");

    arena.reset_scratch();
    let _ = write!(arena.scratch_str, "{event_uuid_str}:log");
    let log_uuid_bytes = deterministic_uuid_v7_bytes(event_ts_ms, arena.scratch_str.as_bytes());
    let mut log_uuid_buf = [0u8; 36];
    crate::transforms::ids::format_uuid_bytes_lower(&log_uuid_bytes, &mut log_uuid_buf);
    let log_uuid_str = std::str::from_utf8(&log_uuid_buf).unwrap_or("");

    let (severity_id, status_id) = falco_priority_to_ocsf(payload.priority.as_deref());
    let priority = non_empty_trimmed(payload.priority.as_deref());
    let rule_name = non_empty_trimmed(payload.rule.as_deref());
    let payload_uuid = non_empty_trimmed(payload.uuid.as_deref());
    let payload_output = non_empty_trimmed(payload.output.as_deref());
    let payload_source = non_empty_trimmed(payload.source.as_deref());
    let payload_hostname = non_empty_trimmed(payload.hostname.as_deref());
    let k8s_node_name = lazy_non_empty_str(k8s_node_lv.as_ref());
    let host_name = lazy_non_empty_str(host_name_lv.as_ref());
    let evt_hostname = lazy_non_empty_str(evt_hostname_lv.as_ref());
    let k8s_ns = lazy_non_empty_str(k8s_ns_lv.as_ref());
    let k8s_pod = lazy_non_empty_str(k8s_pod_lv.as_ref());
    let container_id = lazy_non_empty_str(container_id_lv.as_ref());
    let container_name = lazy_non_empty_str(container_name_lv.as_ref());
    let proc_name = lazy_non_empty_str(proc_name_lv.as_ref());
    let user_name = lazy_non_empty_str(user_name_lv.as_ref());
    let falco_agent_id = non_empty_trimmed(payload.agent_id.as_deref())
        .or_else(|| lazy_non_empty_str(sr_agent_id_lv.as_ref()))
        .or_else(|| lazy_non_empty_str(srr_agent_id_lv.as_ref()))
        .or_else(|| lazy_non_empty_str(agent_id_lv.as_ref()));
    let src_endpoint_ip = lazy_non_empty_str(fd_sip_lv.as_ref())
        .or_else(|| lazy_non_empty_str(evt_arg_sip_lv.as_ref()))
        .or_else(|| non_empty_trimmed(payload.source_ip.as_deref()))
        .or_else(|| lazy_non_empty_str(out_source_ip_lv.as_ref()))
        .or_else(|| lazy_non_empty_str(sr_source_ip_lv.as_ref()))
        .or_else(|| lazy_non_empty_str(srr_source_ip_lv.as_ref()))
        .or_else(|| non_empty_trimmed(payload.device_ip.as_deref()))
        .or_else(|| lazy_non_empty_str(sr_device_ip_lv.as_ref()))
        .or_else(|| lazy_non_empty_str(srr_device_ip_lv.as_ref()))
        .or_else(|| lazy_non_empty_str(host_ip_lv.as_ref()))
        .or_else(|| lazy_non_empty_str(evt_host_ip_lv.as_ref()));

    let hostname = payload_hostname
        .or(k8s_node_name)
        .or(host_name)
        .or(evt_hostname);

    let message = payload_output.or(rule_name).unwrap_or(subject);

    let tags = payload.tags.as_deref().unwrap_or(&[]);
    let tags_json = sonic_rs::to_string(tags).unwrap_or_else(|_| "[]".to_owned());

    // Build log attributes / resource attributes with zero-DOM output_fields passthrough.
    let mut scope_attrs_json = String::with_capacity(subject.len() + 16);
    scope_attrs_json.push_str(r#"{"subject":"#);
    push_json_str(&mut scope_attrs_json, subject);
    scope_attrs_json.push('}');

    let mut log_attrs_json = String::with_capacity(256 + output_fields_raw.len() + tags_json.len());
    log_attrs_json.push_str(r#"{"falco":{"uuid":"#);
    push_json_opt_str(&mut log_attrs_json, payload_uuid);
    log_attrs_json.push_str(r#","rule":"#);
    push_json_opt_str(&mut log_attrs_json, rule_name);
    log_attrs_json.push_str(r#","priority":"#);
    push_json_opt_str(&mut log_attrs_json, priority);
    log_attrs_json.push_str(r#","output":"#);
    push_json_opt_str(&mut log_attrs_json, payload_output);
    log_attrs_json.push_str(r#","source":"#);
    push_json_opt_str(&mut log_attrs_json, payload_source);
    log_attrs_json.push_str(r#","tags":"#);
    log_attrs_json.push_str(&tags_json);
    log_attrs_json.push_str(r#","output_fields":"#);
    log_attrs_json.push_str(output_fields_raw);
    log_attrs_json.push_str(r#"},"serviceradar.ingest":{"subject":"#);
    push_json_str(&mut log_attrs_json, subject);
    log_attrs_json.push_str(r#","source_kind":"falco"}}"#);

    let mut res_attrs_json = String::with_capacity(128);
    res_attrs_json.push('{');
    let mut first = true;
    if let Some(h) = payload_hostname {
        push_kv_str(&mut res_attrs_json, &mut first, "host.name", h);
    }
    if let Some(ns) = k8s_ns {
        push_kv_str(&mut res_attrs_json, &mut first, "k8s.namespace.name", ns);
    }
    if let Some(pod) = k8s_pod {
        push_kv_str(&mut res_attrs_json, &mut first, "k8s.pod.name", pod);
    }
    if let Some(cid) = container_id {
        push_kv_str(&mut res_attrs_json, &mut first, "container.id", cid);
    }
    if let Some(cname) = container_name {
        push_kv_str(&mut res_attrs_json, &mut first, "container.name", cname);
    }
    res_attrs_json.push('}');

    use crate::transforms::logs::nul;
    let priority_clean = nul::replace_nul_opt(priority);
    let message_clean = nul::replace_nul_cow(message);
    let rule_name_clean = nul::replace_nul_opt(rule_name);
    let hostname_clean = nul::replace_nul_opt(payload_hostname);
    let scope_attrs_clean = nul::replace_json_nul_cow(&scope_attrs_json);
    let log_attrs_clean = nul::replace_json_nul_cow(&log_attrs_json);
    let res_attrs_clean = nul::replace_json_nul_cow(&res_attrs_json);

    if let Some(log_sink) = sink_for(sinks, TableId::Logs)
        && let Err(err) = write_log_row(
            log_sink,
            ctx.msg_idx,
            &LogRowFields {
                id: log_uuid_bytes,
                timestamp_us: event_time_us,
                ingest_identity: msg.ingest_identity,
                severity_text: priority_clean.as_deref(),
                severity_number: Some(severity_to_otel_number(severity_id)),
                body: Some(message_clean.as_ref()),
                service_name: Some("falco"),
                source: Some("falco"),
                ingest_agent_id: msg.ingest_agent_id,
                ingest_partition: msg.ingest_partition,
                trace_id: None,
                span_id: None,
                event_name: rule_name_clean.as_deref(),
                source_ip: None,
                service_version: None,
                observed_timestamp_us: Some(msg.received_at_us),
                trace_flags: None,
                service_instance: hostname_clean.as_deref(),
                scope_name: Some("falcosidekick"),
                scope_version: None,
                scope_attributes_json: scope_attrs_clean.as_ref(),
                attributes_json: log_attrs_clean.as_ref(),
                resource_attributes_json: res_attrs_clean.as_ref(),
                created_at_us: msg.received_at_us,
            },
        )
    {
        return Ok(row_rejected(&err));
    }

    let (class_uid, device_json, event_meta_json, observables) =
        super::finding::project(msg, ctx, hostname, log_uuid_str, event_ts_ms);
    let type_uid = class_uid * 100 + OCSF_ACTIVITY_CREATE;
    let mut actor_json = String::with_capacity(96);
    actor_json.push_str(r#"{"app_name":"falco""#);
    if let Some(pn) = proc_name {
        actor_json.push_str(r#","process":{"name":"#);
        push_json_str(&mut actor_json, pn);
        actor_json.push('}');
    }
    if let Some(un) = user_name {
        actor_json.push_str(r#","user":{"name":"#);
        push_json_str(&mut actor_json, un);
        actor_json.push('}');
    }
    actor_json.push('}');

    let raw_utf8 = normalize_raw_utf8(msg.payload);
    let raw_clean = nul::replace_json_nul_cow(raw_utf8.as_ref());
    // The payload is a sonic-validated JSON object, so its text is the `unmapped` document.
    let raw_payload_str = std::str::from_utf8(msg.payload).unwrap_or("{}");
    let unmapped_with_agent = inject_falco_agent_id(raw_payload_str, falco_agent_id);
    let unmapped_clean = nul::replace_json_nul_cow(unmapped_with_agent.as_ref());
    let src_ip_clean = nul::replace_nul_opt(src_endpoint_ip);
    let src_endpoint_json = match src_ip_clean.as_deref() {
        Some(ip) => {
            let mut s = String::with_capacity(ip.len() + 12);
            s.push_str(r#"{"ip":"#);
            push_json_str(&mut s, ip);
            s.push('}');
            Cow::Owned(s)
        }
        None => Cow::Borrowed("{}"),
    };
    let event_meta_clean = nul::replace_json_nul_cow(&event_meta_json);
    let device_clean = nul::replace_json_nul_cow(&device_json);
    let observables_clean = nul::replace_json_nul_cow(&observables);
    let actor_clean = nul::replace_json_nul_cow(&actor_json);
    let event_row = EventRowFields {
        id: event_uuid_bytes,
        time_us: event_time_us,
        class_uid,
        category_uid: OCSF_CATEGORY_FINDINGS,
        type_uid,
        activity_id: OCSF_ACTIVITY_CREATE,
        severity_id,
        severity: Some(severity_name(severity_id)),
        source: Some("falco"),
        src_endpoint_ip: src_ip_clean.as_deref(),
        firewall_rule_name: None,
        source_type: Some("falco"),
        message: Some(message_clean.as_ref()),
        activity_name: Some("Create"),
        status: Some(status_name(status_id)),
        status_id: Some(status_id),
        log_name: Some(subject),
        log_provider: Some("falco"),
        trace_id: None,
        span_id: None,
        log_level: priority_clean.as_deref(),
        metadata_json: event_meta_clean.as_ref(),
        unmapped_json: unmapped_clean.as_ref(),
        device_json: device_clean.as_ref(),
        observables_json: observables_clean.as_ref(),
        status_code: None,
        status_detail: None,
        log_version: Some("1.0"),
        actor_json: actor_clean.as_ref(),
        src_endpoint_json: src_endpoint_json.as_ref(),
        dst_endpoint_json: "{}",
        raw_data: Some(raw_clean.as_ref()),
        created_at_us: msg.received_at_us,
        event_type: rule_name_clean.as_deref(),
    };

    if let Some(event_sink) = sink_for(sinks, TableId::Events)
        && let Err(err) = write_event_row(event_sink, ctx.msg_idx, &event_row)
    {
        return Ok(row_rejected(&err));
    }

    // Emit ServiceCatalogObservation state input for service "falco".
    outputs.emit_catalog(
        msg,
        &format!("svc:logs:falco:{event_uuid_str}"),
        "logs",
        "falco",
        Some(0),
    );

    match_row(ctx, &event_row, event_uuid_str, outputs);

    Ok(TransformOutcome::Stored)
}

fn inject_falco_agent_id<'a>(raw_json: &'a str, falco_agent_id: Option<&str>) -> Cow<'a, str> {
    let Some(agent_id) = falco_agent_id else {
        return Cow::Borrowed(raw_json);
    };
    let trimmed = raw_json.trim_end();
    let Some(prefix) = trimmed.strip_suffix('}') else {
        return Cow::Borrowed(raw_json);
    };
    if sonic_rs::to_object_iter(raw_json)
        .filter_map(Result::ok)
        .any(|(k, _)| k.as_ref() == "falco_agent_id")
    {
        return Cow::Borrowed(raw_json);
    }
    let has_fields = prefix
        .trim_start()
        .strip_prefix('{')
        .is_some_and(|inner| !inner.trim().is_empty());
    let mut out = String::with_capacity(trimmed.len() + agent_id.len() + 24);
    out.push_str(prefix);
    if has_fields {
        out.push(',');
    }
    out.push_str(r#""falco_agent_id":"#);
    push_json_str(&mut out, agent_id);
    out.push('}');
    Cow::Owned(out)
}
