// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! OCSF v1.7.0 JSON event builders published to `events.ocsf.gnmi.v1`.
//!
//! Emits:
//! - Class `6007` (`category_uid: 6`) for unary `Capabilities` probe results
//! - Class `1008` (`category_uid: 1`) for collector lifecycle, gap/fault events, and WJH hardware drops
//! - Class `4001` (`category_uid: 4`) for `ON_CHANGE` link (`oper-status`) and BGP (`session-state`) transitions.

use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::{Value, json};
use uuid::Uuid;

use crate::config::{CapabilitiesReport, OnChangeEventKind};

pub const OCSF_EVENT_SUBJECT: &str = "events.ocsf.gnmi.v1";
pub const OCSF_VERSION: &str = "1.7.0";

fn now_unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

fn ns_to_ms(ns: u64) -> u64 {
    if ns == 0 {
        now_unix_ms()
    } else {
        ns / 1_000_000
    }
}

fn uuidv7_at_ms(unix_ms: u64) -> String {
    let mut bytes = *Uuid::new_v4().as_bytes();
    let ts = unix_ms.to_be_bytes();
    bytes[0..6].copy_from_slice(&ts[2..8]);
    bytes[6] = (bytes[6] & 0x0f) | 0x70;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    Uuid::from_bytes(bytes).to_string()
}

fn severity_label(severity_id: i32) -> &'static str {
    match severity_id {
        1 => "Informational",
        2 => "Low",
        3 => "Medium",
        4 => "High",
        5 => "Critical",
        6 => "Fatal",
        _ => "Unknown",
    }
}

fn split_host_port(endpoint: &str) -> (Option<&str>, Option<u16>) {
    let trimmed = endpoint.trim();
    if trimmed.is_empty() {
        return (None, None);
    }
    if let Ok(sa) = trimmed.parse::<std::net::SocketAddr>() {
        if let Some(stripped) = trimmed.strip_prefix('[')
            && let Some((host, _)) = stripped.split_once(']')
        {
            return (Some(host), Some(sa.port()));
        }
        if let Some((host, _)) = trimmed.rsplit_once(':') {
            return (Some(host), Some(sa.port()));
        }
    }
    if let Some((host, port_str)) = trimmed.rsplit_once(':')
        && !host.contains(':')
        && let Ok(port) = port_str.parse::<u16>()
    {
        let h = host.trim_matches(|c| c == '[' || c == ']');
        return ((!h.is_empty()).then_some(h), Some(port));
    }
    (Some(trimmed), None)
}

fn push_observable(out: &mut Vec<Value>, name: &str, type_name: &str, type_id: i32, value: &str) {
    if value.is_empty() {
        return;
    }
    out.push(json!({
        "name": name,
        "type": type_name,
        "type_id": type_id,
        "value": value,
    }));
}

fn build_observables(
    device_uid: Option<&str>,
    endpoint: Option<&str>,
    attrs: &[(String, String)],
) -> Vec<Value> {
    let mut out = Vec::new();
    if let Some(uid) = device_uid.filter(|s| !s.is_empty()) {
        push_observable(&mut out, "device.uid", "Hostname", 1, uid);
    }
    if let Some(ep) = endpoint.and_then(|s| s.strip_prefix("dialout://").or(Some(s))) {
        let (host_opt, port_opt) = split_host_port(ep);
        if let Some(host) = host_opt {
            if host.parse::<std::net::IpAddr>().is_ok() {
                push_observable(&mut out, "dst_endpoint.ip", "IP Address", 2, host);
            } else {
                push_observable(&mut out, "dst_endpoint.hostname", "Hostname", 1, host);
            }
        }
        if let Some(port) = port_opt {
            push_observable(&mut out, "dst_endpoint.port", "Port", 8, &port.to_string());
        }
    }
    for (k, v) in attrs {
        match k.as_str() {
            "neighbor" | "ip" | "src_ip" | "dst_ip" if v.parse::<std::net::IpAddr>().is_ok() => {
                push_observable(&mut out, k, "IP Address", 2, v);
            }
            "mac" | "mac_address" => {
                push_observable(&mut out, k, "MAC Address", 3, v);
            }
            "interface" | "component" => {
                push_observable(&mut out, k, "Hostname", 1, v);
            }
            _ => {}
        }
    }
    out
}

fn metadata_json(pool_id: &str, replica_id: &str) -> Value {
    json!({
        "version": OCSF_VERSION,
        "product": {
            "name": "serviceradar-gnmi-collector",
            "vendor_name": "Carver Automation Corporation",
            "uid": replica_id,
        },
        "extensions": [{
            "name": "gnmi",
            "uid": pool_id,
        }]
    })
}

/// Build an OCSF v1.7.0 `6007` (`category_uid: 6`) event for a `Capabilities` probe.
pub fn build_capabilities_probe_event(
    pool_id: &str,
    replica_id: &str,
    device_uid: Option<&str>,
    report: &CapabilitiesReport,
) -> Value {
    let time_ms = now_unix_ms();
    let (activity_id, severity_id, status_id, status) = if report.supported {
        (2, 1, 1, "Success")
    } else {
        (6, 3, 2, "Failure")
    };
    let message = if report.supported {
        format!(
            "gNMI Capabilities verified on {} (PROTO + openconfig-interfaces)",
            report.endpoint
        )
    } else {
        format!(
            "gNMI Capabilities check failed on {}: {}",
            report.endpoint,
            report
                .error_detail
                .as_deref()
                .unwrap_or("incompatible target")
        )
    };
    let observables = build_observables(device_uid, Some(&report.endpoint), &[]);
    json!({
        "id": uuidv7_at_ms(time_ms),
        "time": time_ms,
        "class_uid": 6007,
        "category_uid": 6,
        "activity_id": activity_id,
        "type_uid": 600700 + activity_id,
        "severity_id": severity_id,
        "severity": severity_label(severity_id),
        "status_id": status_id,
        "status": status,
        "status_detail": report.error_detail,
        "source": "gnmi",
        "source_type": "gnmi-collector",
        "log_provider": "gnmi-capabilities",
        "log_name": OCSF_EVENT_SUBJECT,
        "message": message,
        "metadata": metadata_json(pool_id, replica_id),
        "device": {
            "uid": device_uid.unwrap_or(&report.endpoint),
            "name": &report.endpoint,
        },
        "dst_endpoint": {
            "svc_name": "gnmi",
            "hostname": &report.endpoint,
        },
        "observables": observables,
        "unmapped": {
            "pool_id": pool_id,
            "replica_id": replica_id,
            "gnmi_version": report.gnmi_version,
            "has_proto": report.has_proto,
            "openconfig_interfaces_supported": report.openconfig_interfaces_supported,
            "openconfig_qos": report.openconfig_qos,
            "openconfig_platform_transceiver": report.openconfig_platform_transceiver,
            "wjh_supported": report.wjh_supported,
            "supported_encodings": report.supported_encodings,
            "supported": report.supported,
            "latency_ms": report.latency_ms,
            "error_code": report.error_code,
        }
    })
}

/// Build an OCSF v1.7.0 `1008` (`category_uid: 1`) event for collector lifecycle,
/// gap, or fault notifications.
#[allow(clippy::too_many_arguments)]
pub fn build_lifecycle_gap_event(
    pool_id: &str,
    replica_id: &str,
    device_uid: &str,
    endpoint: Option<&str>,
    activity_id: i32,
    severity_id: i32,
    status_id: i32,
    message: &str,
    reason: &str,
    dropped_points: usize,
) -> Value {
    let time_ms = now_unix_ms();
    let status = if status_id == 1 { "Success" } else { "Failure" };
    let observables = build_observables(Some(device_uid), endpoint, &[]);
    json!({
        "id": uuidv7_at_ms(time_ms),
        "time": time_ms,
        "class_uid": 1008,
        "category_uid": 1,
        "activity_id": activity_id,
        "type_uid": 100800 + activity_id,
        "severity_id": severity_id,
        "severity": severity_label(severity_id),
        "status_id": status_id,
        "status": status,
        "status_detail": reason,
        "source": "gnmi",
        "source_type": "gnmi-collector",
        "log_provider": "gnmi-collector",
        "log_name": OCSF_EVENT_SUBJECT,
        "message": message,
        "metadata": metadata_json(pool_id, replica_id),
        "device": {
            "uid": device_uid,
        },
        "observables": observables,
        "unmapped": {
            "pool_id": pool_id,
            "replica_id": replica_id,
            "reason": reason,
            "dropped_points": dropped_points,
        }
    })
}

/// Build an OCSF v1.7.0 event (`4001` or `1008`) for an `ON_CHANGE` gNMI update or WJH hardware drop.
#[allow(clippy::too_many_arguments)]
pub fn build_notification_ocsf_event(
    pool_id: &str,
    replica_id: &str,
    device_uid: &str,
    endpoint: Option<&str>,
    kind: OnChangeEventKind,
    timestamp_ns: u64,
    value: &str,
    attrs: &[(String, String)],
) -> Value {
    let time_ms = ns_to_ms(timestamp_ns);
    let (class_uid, category_uid, activity_id, severity_id, status_id, message) = match kind {
        OnChangeEventKind::InterfaceOperStatus => {
            let down = value.eq_ignore_ascii_case("DOWN")
                || value.eq_ignore_ascii_case("LOWER_LAYER_DOWN")
                || value.eq_ignore_ascii_case("NOT_PRESENT");
            (
                4001,
                4,
                if down { 4 } else { 6 },
                if down { 3 } else { 1 },
                if down { 2 } else { 1 },
                format!("gNMI interface oper-status transition on {device_uid}: {value}"),
            )
        }
        OnChangeEventKind::BgpSessionState => {
            let est = value.eq_ignore_ascii_case("ESTABLISHED");
            (
                4001,
                4,
                if est { 6 } else { 3 },
                if est { 1 } else { 4 },
                if est { 1 } else { 2 },
                format!("gNMI BGP session-state transition on {device_uid}: {value}"),
            )
        }
        OnChangeEventKind::HardwareDropWjh => (
            1008,
            1,
            2,
            4,
            2,
            format!("gNMI hardware drop (WJH) on {device_uid}: {value}"),
        ),
    };
    let attr_map: serde_json::Map<String, Value> = attrs
        .iter()
        .map(|(k, v)| (k.clone(), Value::String(v.clone())))
        .collect();
    let observables = build_observables(Some(device_uid), endpoint, attrs);
    json!({
        "id": uuidv7_at_ms(time_ms),
        "time": time_ms,
        "class_uid": class_uid,
        "category_uid": category_uid,
        "activity_id": activity_id,
        "type_uid": class_uid * 100 + activity_id,
        "severity_id": severity_id,
        "severity": severity_label(severity_id),
        "status_id": status_id,
        "status": if status_id == 1 { "Success" } else { "Failure" },
        "status_detail": value,
        "source": "gnmi",
        "source_type": "gnmi-collector",
        "log_provider": "gnmi-collector",
        "log_name": OCSF_EVENT_SUBJECT,
        "message": message,
        "metadata": metadata_json(pool_id, replica_id),
        "device": {
            "uid": device_uid,
        },
        "observables": observables,
        "unmapped": {
            "pool_id": pool_id,
            "replica_id": replica_id,
            "state": value,
            "attributes": Value::Object(attr_map),
        }
    })
}

pub async fn publish_ocsf_event(client: &async_nats::Client, event: &Value) {
    if let Ok(bytes) = serde_json::to_vec(event)
        && let Err(err) = client.publish(OCSF_EVENT_SUBJECT, bytes.into()).await
    {
        tracing::warn!(subject = OCSF_EVENT_SUBJECT, error = %err, "failed to publish gNMI OCSF event");
    }
}
