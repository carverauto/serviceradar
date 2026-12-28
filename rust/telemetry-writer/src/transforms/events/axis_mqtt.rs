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

//! AXIS MQTT camera events (`mqtt.events.>`) transform.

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
    EventRowFields, OCSF_ACTIVITY_CREATE, non_empty_trimmed, normalize_raw_utf8,
    parse_lazy_timestamp_micros, severity_name, sha256_hex, sink_for, status_name, write_event_row,
};
use super::lazy_json::{is_json_object, lazy_non_empty_str, normalize_mac, push_kv_str};
use super::match_row;

const OCSF_CLASS_EVENT_LOG_ACTIVITY: i32 = 1008;
const OCSF_CATEGORY_SYSTEM_ACTIVITY: i32 = 1;
const OCSF_STATUS_SUCCESS: i32 = 1;

#[derive(Deserialize)]
struct AxisMqttPayload<'a> {
    #[serde(borrow, default, deserialize_with = "super::lazy_json::optional_text")]
    topic: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    timestamp: Option<LazyValue<'a>>,
    #[serde(borrow, default, alias = "serialNumber", alias = "serial_number")]
    serial: Option<Cow<'a, str>>,
    #[serde(borrow, default, alias = "camera_id")]
    camera_id: Option<Cow<'a, str>>,
    #[serde(borrow, default, alias = "macAddress", alias = "mac_address")]
    mac: Option<Cow<'a, str>>,
    #[serde(
        borrow,
        default,
        alias = "ipAddress",
        alias = "ip_address",
        alias = "address"
    )]
    ip: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    message: Option<AxisMessageEnvelope<'a>>,
}

#[derive(Deserialize)]
struct AxisMessageEnvelope<'a> {
    #[serde(borrow, default)]
    source: Option<LazyValue<'a>>,
    #[serde(borrow, default)]
    data: Option<LazyValue<'a>>,
}

/// Transforms `mqtt.events.axis.<site>.<camera_id>.<topic...>` JSON payloads into
/// `TableId::Events` with AXIS attribution/rules from `ctx.snapshots.axis_mqtt`.
pub fn transform_axis_mqtt(
    msg: &MessageView<'_>,
    ctx: &TransformContext<'_>,
    arena: &mut ScratchArena,
    sinks: &mut [TableRowSink],
    outputs: &mut TransformOutputs,
) -> Result<TransformOutcome, TransformError> {
    // Parse `mqtt.events.axis.<site>.<camera_id>.<topic...>` from subject.
    let mut parts = msg.subject.split('.');
    let (Some("mqtt"), Some("events"), Some("axis"), Some(site_raw), Some(cam_raw), Some(_)) = (
        parts.next(),
        parts.next(),
        parts.next(),
        parts.next(),
        parts.next(),
        parts.next(),
    ) else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_subject".to_owned(),
            detail: msg.subject.to_owned(),
        });
    };
    let (Some(site), Some(subject_camera_id)) = (
        non_empty_trimmed(Some(site_raw)),
        non_empty_trimmed(Some(cam_raw)),
    ) else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_subject".to_owned(),
            detail: msg.subject.to_owned(),
        });
    };

    if !is_json_object(msg.payload) {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_json".to_owned(),
            detail: "AXIS payload must be a JSON object".to_owned(),
        });
    }
    let payload: AxisMqttPayload<'_> = match sonic_rs::from_slice(msg.payload) {
        Ok(p) => p,
        Err(err) => {
            return Ok(TransformOutcome::DeadLetter {
                reason: "invalid_json".to_owned(),
                detail: err.to_string(),
            });
        }
    };

    let Some(topic) = non_empty_trimmed(payload.topic.as_deref()) else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "missing_topic".to_owned(),
            detail: msg.subject.to_owned(),
        });
    };

    let Some(env) = payload.message.as_ref() else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_message_envelope".to_owned(),
            detail: "missing message envelope".to_owned(),
        });
    };
    let Some(data_lv) = env.data.as_ref().filter(|v| v.is_object()) else {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_message_envelope".to_owned(),
            detail: "message.data must be an object".to_owned(),
        });
    };
    let source_lv = env.source.as_ref();
    if source_lv.is_some_and(|v| !v.is_object()) {
        return Ok(TransformOutcome::DeadLetter {
            reason: "invalid_message_envelope".to_owned(),
            detail: "message.source must be an object".to_owned(),
        });
    }

    let src_serial_1 = source_lv.and_then(|m| m.get("serial"));
    let src_serial_2 = source_lv.and_then(|m| m.get("SerialNumber"));
    let src_mac_1 = source_lv.and_then(|m| m.get("mac"));
    let src_mac_2 = source_lv.and_then(|m| m.get("MACAddress"));
    let src_ip_1 = source_lv.and_then(|m| m.get("ip"));
    let src_ip_2 = source_lv.and_then(|m| m.get("address"));
    let data_msg_lv = data_lv.get("message");
    let data_state_lv = data_lv.get("state");

    let serial = non_empty_trimmed(payload.serial.as_deref())
        .or_else(|| lazy_non_empty_str(src_serial_1.as_ref()))
        .or_else(|| lazy_non_empty_str(src_serial_2.as_ref()));
    let camera_id = non_empty_trimmed(payload.camera_id.as_deref()).unwrap_or(subject_camera_id);
    let raw_mac = non_empty_trimmed(payload.mac.as_deref())
        .or_else(|| lazy_non_empty_str(src_mac_1.as_ref()))
        .or_else(|| lazy_non_empty_str(src_mac_2.as_ref()));
    let mut mac_buf = [0u8; 12];
    let mac = match raw_mac.or(serial) {
        Some(m) => normalize_mac(m, &mut mac_buf),
        None => None,
    };
    let ip = non_empty_trimmed(payload.ip.as_deref())
        .or_else(|| lazy_non_empty_str(src_ip_1.as_ref()))
        .or_else(|| lazy_non_empty_str(src_ip_2.as_ref()));

    let event_time_us = payload
        .timestamp
        .as_ref()
        .and_then(parse_lazy_timestamp_micros)
        .unwrap_or(msg.received_at_us);
    let unix_ms = event_time_us.div_euclid(1_000);

    // Deterministic UUIDv7: timestamp_ms + SHA-256("axis-mqtt:<subject>:<serial||camera_id>:<unix_ms>:<sha256_hex(raw_data)>")
    let raw_hash = sha256_hex(msg.payload);
    let raw_hash_str = std::str::from_utf8(&raw_hash).unwrap_or("");
    let id_key = serial.unwrap_or(camera_id);

    arena.reset_scratch();
    let _ = write!(
        arena.scratch_str,
        "axis-mqtt:{}:{}:{}:{}",
        msg.subject, id_key, unix_ms, raw_hash_str
    );
    let id_bytes = deterministic_uuid_v7_bytes(
        timestamp_ms_from_micros(event_time_us),
        arena.scratch_str.as_bytes(),
    );
    let mut id_buf = [0u8; 36];
    crate::transforms::ids::format_uuid_bytes_lower(&id_bytes, &mut id_buf);
    let id_str = std::str::from_utf8(&id_buf).unwrap_or("");

    // Resolve AXIS rules and device attribution from snapshot.
    let mut severity_id = 1i32;
    let mut event_type = "ip_camera";
    let mut resolved_device_uid: Option<String> = None;
    let axis_snap = ctx.snapshots.axis_mqtt.load();
    if let Some(axis_snap) = axis_snap.as_ref() {
        let rules = axis_snap.value.rules_for_topic(topic);
        if let Some(first) = rules.first() {
            if let Some(sev) = first.severity_id {
                severity_id = sev;
            }
            if let Some(et) = first.event_type.as_deref() {
                event_type = et;
            }
        }
        if let Some(dev) = serial
            .and_then(|s| axis_snap.value.device_for_client(s))
            .or_else(|| axis_snap.value.device_for_client(camera_id))
            .or_else(|| mac.and_then(|m| axis_snap.value.device_for_client(m)))
        {
            resolved_device_uid = Some(dev.device_uid.clone());
        }
    }
    if resolved_device_uid.is_none()
        && let Some(attr_snap) = ctx.snapshots.device_attribution.load().as_ref()
    {
        if let Some(addr) = ip
            && let Some(uid) = attr_snap
                .value
                .device_by_confirmed_ip_str(msg.ingest_partition, addr)
        {
            resolved_device_uid = Some(uid.to_owned());
        }
    }
    let resolved_device_uid = resolved_device_uid.unwrap_or_else(|| format!("axis:{id_key}"));
    let severity = severity_name(severity_id);
    let log_level = severity.to_ascii_lowercase();

    let mut device_json = String::with_capacity(160);
    device_json.push('{');
    let mut first = true;
    push_kv_str(&mut device_json, &mut first, "uid", &resolved_device_uid);
    push_kv_str(&mut device_json, &mut first, "type", "camera");
    push_kv_str(&mut device_json, &mut first, "name", camera_id);
    if let Some(s) = serial {
        push_kv_str(&mut device_json, &mut first, "serial", s);
    }
    if let Some(m) = mac {
        push_kv_str(&mut device_json, &mut first, "mac", m);
    }
    if let Some(addr) = ip {
        push_kv_str(&mut device_json, &mut first, "ip", addr);
    }
    device_json.push('}');

    let logged_time = chrono::DateTime::from_timestamp_micros(msg.received_at_us)
        .map(|dt| dt.to_rfc3339_opts(chrono::SecondsFormat::Micros, true))
        .unwrap_or_else(|| "1970-01-01T00:00:00.000000Z".to_owned());
    let mut metadata_json = String::with_capacity(420);
    metadata_json.push('{');
    let mut m_first = true;
    push_kv_str(&mut metadata_json, &mut m_first, "version", "1.7.0");
    push_kv_str(&mut metadata_json, &mut m_first, "event_type", event_type);
    metadata_json.push_str(r#","product":{"vendor_name":"AXIS","name":"AXIS OS MQTT"}"#);
    push_kv_str(
        &mut metadata_json,
        &mut m_first,
        "logged_time",
        &logged_time,
    );
    push_kv_str(
        &mut metadata_json,
        &mut m_first,
        "mqtt_subject",
        msg.subject,
    );
    push_kv_str(&mut metadata_json, &mut m_first, "axis_topic", topic);
    push_kv_str(&mut metadata_json, &mut m_first, "site", site);
    push_kv_str(&mut metadata_json, &mut m_first, "camera_id", camera_id);
    metadata_json.push_str(r#","service_radar":{"#);
    let mut sr_first = true;
    push_kv_str(
        &mut metadata_json,
        &mut sr_first,
        "source_type",
        "axis-camera",
    );
    push_kv_str(&mut metadata_json, &mut sr_first, "event_type", event_type);
    push_kv_str(
        &mut metadata_json,
        &mut sr_first,
        "ingest_transport",
        "nats_mqtt",
    );
    push_kv_str(&mut metadata_json, &mut sr_first, "camera_id", camera_id);
    push_kv_str(&mut metadata_json, &mut sr_first, "site", site);
    if let Some(s) = serial {
        push_kv_str(&mut metadata_json, &mut sr_first, "serial", s);
    }
    metadata_json.push_str("}}");

    let mut src_ep_json = String::with_capacity(64);
    src_ep_json.push('{');
    let mut se_first = true;
    if let Some(addr) = ip {
        push_kv_str(&mut src_ep_json, &mut se_first, "ip", addr);
    }
    if let Some(m) = mac {
        push_kv_str(&mut src_ep_json, &mut se_first, "mac", m);
    }
    src_ep_json.push('}');

    let mut observables_json = String::with_capacity(144);
    observables_json.push('[');
    let mut obs_first = true;
    if let Some(addr) = ip {
        obs_first = false;
        observables_json.push_str(r#"{"name":"ip","type":"IP Address","type_id":2,"value":"#);
        push_json_str(&mut observables_json, addr);
        observables_json.push('}');
    }
    if let Some(m) = mac {
        if !obs_first {
            observables_json.push(',');
        }
        observables_json.push_str(r#"{"name":"mac","type":"MAC Address","type_id":21,"value":"#);
        push_json_str(&mut observables_json, m);
        observables_json.push('}');
    }
    observables_json.push(']');

    // Every fragment below is sonic-validated JSON of the expected type:
    // the payload and `message.data` are objects, `message.source` is an
    // object or absent, and `timestamp` is any JSON value.
    let data_raw = data_lv.as_raw_str();
    let src_raw = source_lv.map_or("{}", LazyValue::as_raw_str);
    let ts_raw = payload
        .timestamp
        .as_ref()
        .map_or("null", LazyValue::as_raw_str);
    let raw_payload = std::str::from_utf8(msg.payload).unwrap_or("{}");
    let mut unmapped_json = String::with_capacity(
        128 + raw_payload.len() + topic.len() + src_raw.len() + data_raw.len(),
    );
    unmapped_json.push_str(r#"{"axis_mqtt_payload":"#);
    unmapped_json.push_str(raw_payload);
    unmapped_json.push_str(r#","notification":{"topic":"#);
    push_json_str(&mut unmapped_json, topic);
    unmapped_json.push_str(r#","timestamp":"#);
    unmapped_json.push_str(ts_raw);
    unmapped_json.push_str(r#","serial":"#);
    match serial {
        Some(s) => push_json_str(&mut unmapped_json, s),
        None => unmapped_json.push_str("null"),
    }
    unmapped_json.push_str(r#","source":"#);
    unmapped_json.push_str(src_raw);
    unmapped_json.push_str(r#","data":"#);
    unmapped_json.push_str(data_raw);
    unmapped_json.push_str("}}");

    use crate::transforms::logs::nul;
    let raw_utf8 = normalize_raw_utf8(msg.payload);
    let raw_clean = nul::replace_json_nul_cow(raw_utf8.as_ref());
    let actor_json = r#"{"app_name":"axis-camera"}"#;

    let msg_text = nul::replace_nul_cow(
        lazy_non_empty_str(data_msg_lv.as_ref())
            .or_else(|| lazy_non_empty_str(data_state_lv.as_ref()))
            .unwrap_or(topic),
    );
    let ip_clean = nul::replace_nul_opt(ip);
    let metadata_clean = nul::replace_json_nul_cow(&metadata_json);
    let unmapped_clean = nul::replace_json_nul_cow(&unmapped_json);
    let device_clean = nul::replace_json_nul_cow(&device_json);
    let observables_clean = nul::replace_json_nul_cow(&observables_json);
    let src_ep_clean = nul::replace_json_nul_cow(&src_ep_json);

    let row = EventRowFields {
        id: id_bytes,
        time_us: event_time_us,
        class_uid: OCSF_CLASS_EVENT_LOG_ACTIVITY,
        category_uid: OCSF_CATEGORY_SYSTEM_ACTIVITY,
        type_uid: OCSF_CLASS_EVENT_LOG_ACTIVITY * 100 + OCSF_ACTIVITY_CREATE,
        activity_id: OCSF_ACTIVITY_CREATE,
        severity_id,
        severity: Some(severity),
        source: Some("axis-camera"),
        src_endpoint_ip: ip_clean.as_deref(),
        firewall_rule_name: None,
        source_type: Some("axis-camera"),
        message: Some(msg_text.as_ref()),
        activity_name: Some("Create"),
        status: Some(status_name(OCSF_STATUS_SUCCESS)),
        status_id: Some(OCSF_STATUS_SUCCESS),
        log_name: Some("mqtt_events"),
        log_provider: Some("axis-camera"),
        trace_id: None,
        span_id: None,
        log_level: Some(&log_level),
        metadata_json: metadata_clean.as_ref(),
        unmapped_json: unmapped_clean.as_ref(),
        device_json: device_clean.as_ref(),
        observables_json: observables_clean.as_ref(),
        status_code: None,
        status_detail: None,
        log_version: Some("1.0"),
        actor_json,
        src_endpoint_json: src_ep_clean.as_ref(),
        dst_endpoint_json: "{}",
        raw_data: Some(raw_clean.as_ref()),
        created_at_us: msg.received_at_us,
        event_type: Some(event_type),
    };

    if let Some(sink) = sink_for(sinks, TableId::Events)
        && let Err(err) = write_event_row(sink, ctx.msg_idx, &row)
    {
        return Ok(row_rejected(&err));
    }

    match_row(ctx, &row, id_str, outputs);

    Ok(TransformOutcome::Stored)
}
