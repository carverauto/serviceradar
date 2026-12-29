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
    let severity_id = if report.compatible { 1 } else { 3 };
    let status_id = if report.compatible { 1 } else { 2 };
    let status = if report.compatible {
        "Success"
    } else {
        "Failure"
    };
    let message = if report.compatible {
        format!(
            "gNMI Capabilities verified on {} (PROTO + openconfig-interfaces)",
            report.target
        )
    } else {
        format!(
            "gNMI Capabilities check failed on {}: {}",
            report.target,
            report.error.as_deref().unwrap_or("incompatible target")
        )
    };
    json!({
        "id": Uuid::new_v4().to_string(),
        "time": time_ms,
        "class_uid": 6007,
        "category_uid": 6,
        "activity_id": 1,
        "type_uid": 600701,
        "severity_id": severity_id,
        "status_id": status_id,
        "status": status,
        "status_detail": report.error,
        "source": "gnmi",
        "source_type": "gnmi-collector",
        "log_provider": "serviceradar-gnmi-collector",
        "log_name": OCSF_EVENT_SUBJECT,
        "message": message,
        "metadata": metadata_json(pool_id, replica_id),
        "device": {
            "uid": device_uid.unwrap_or(&report.target),
            "name": &report.target,
        },
        "dst_endpoint": {
            "svc_name": "gnmi",
            "hostname": &report.target,
        },
        "unmapped": {
            "pool_id": pool_id,
            "replica_id": replica_id,
            "gnmi_version": report.gnmi_version,
            "proto_supported": report.proto_supported,
            "openconfig_interfaces": report.openconfig_interfaces,
            "openconfig_qos": report.openconfig_qos,
            "openconfig_platform_transceiver": report.openconfig_platform_transceiver,
            "wjh_supported": report.wjh_supported,
            "supported_encodings": report.supported_encodings,
            "compatible": report.compatible,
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
    activity_id: i32,
    severity_id: i32,
    status_id: i32,
    message: &str,
    reason: &str,
    dropped_points: usize,
) -> Value {
    let time_ms = now_unix_ms();
    let status = if status_id == 1 { "Success" } else { "Failure" };
    json!({
        "id": Uuid::new_v4().to_string(),
        "time": time_ms,
        "class_uid": 1008,
        "category_uid": 1,
        "activity_id": activity_id,
        "type_uid": 100800 + activity_id,
        "severity_id": severity_id,
        "status_id": status_id,
        "status": status,
        "status_detail": reason,
        "source": "gnmi",
        "source_type": "gnmi-collector",
        "log_provider": "serviceradar-gnmi-collector",
        "log_name": OCSF_EVENT_SUBJECT,
        "message": message,
        "metadata": metadata_json(pool_id, replica_id),
        "device": {
            "uid": device_uid,
        },
        "unmapped": {
            "pool_id": pool_id,
            "replica_id": replica_id,
            "reason": reason,
            "dropped_points": dropped_points,
        }
    })
}

/// Build an OCSF v1.7.0 event (`4001` or `1008`) for an `ON_CHANGE` gNMI update or WJH hardware drop.
pub fn build_notification_ocsf_event(
    pool_id: &str,
    replica_id: &str,
    device_uid: &str,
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
                6,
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
                6,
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
    json!({
        "id": Uuid::new_v4().to_string(),
        "time": time_ms,
        "class_uid": class_uid,
        "category_uid": category_uid,
        "activity_id": activity_id,
        "type_uid": class_uid * 100 + activity_id,
        "severity_id": severity_id,
        "status_id": status_id,
        "status": if status_id == 1 { "Success" } else { "Failure" },
        "status_detail": value,
        "source": "gnmi",
        "source_type": "gnmi-collector",
        "log_provider": "serviceradar-gnmi-collector",
        "log_name": OCSF_EVENT_SUBJECT,
        "message": message,
        "metadata": metadata_json(pool_id, replica_id),
        "device": {
            "uid": device_uid,
        },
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
