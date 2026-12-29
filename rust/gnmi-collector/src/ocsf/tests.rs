// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use addon_sdk::ocsf::common::{AnyValue, KeyValueList, any_value::Value as Field};
use hegel::{TestCase, generators as gs};
use prost::Message;
use serde_json::{Value, json};
use serviceradar_telemetry_writer::{AllocGuard, sealed};

use super::*;

#[global_allocator]
static ALLOCATOR: AllocGuard = AllocGuard;

// Inspect the generated protobuf before converting values for assertions. A map
// alone would conceal duplicate keys, field order and missing AnyValue wrappers.
fn check_object(list: &KeyValueList) {
    assert!(list.values.windows(2).all(|p| p[0].key < p[1].key));
    for kv in &list.values {
        assert!(!kv.key.is_empty());
        check_value(kv.value.as_ref().expect("missing field value"));
    }
}

fn check_value(value: &AnyValue) {
    match &value.value {
        Some(Field::KvlistValue(list)) => check_object(list),
        Some(Field::ArrayValue(items)) => items.values.iter().for_each(check_value),
        _ => (),
    }
}

fn decoded(bytes: &[u8], id: Uuid) -> Value {
    let list = KeyValueList::decode(bytes).expect("native OTLP KeyValueList");
    check_object(&list);
    assert_eq!(list.encode_to_vec(), bytes);
    let event = addon_sdk::ocsf::decode(bytes).unwrap();
    assert_eq!(event["id"], id.to_string());
    assert_eq!(id.get_version_num(), 7);
    assert_eq!(id.get_variant(), uuid::Variant::RFC4122);
    let ms = event["time"].as_u64().unwrap();
    assert!(ms > 0);
    assert_eq!(&id.as_bytes()[..6], &ms.to_be_bytes()[2..]);
    assert_eq!(event["log_name"], "events.ocsf.gnmi.v1");
    assert_eq!(event["metadata"]["version"], "1.7.0");
    assert_eq!(event["metadata"]["product"]["uid"], "replica");
    assert_eq!(
        event["metadata"]["extensions"],
        json!([{"name":"gnmi", "uid":"pool"}])
    );
    event
}

fn report() -> CapabilitiesReport {
    CapabilitiesReport {
        endpoint: "switch.example:9339".into(),
        supported: true,
        has_proto: true,
        openconfig_interfaces_supported: true,
        openconfig_qos: false,
        openconfig_platform_transceiver: true,
        wjh_supported: false,
        supported_encodings: vec!["PROTO".into(), "ASCII".into()],
        supported_models: vec![],
        gnmi_version: "0.10.0".into(),
        latency_ms: 0,
        error_code: None,
        error_detail: None,
    }
}

#[test]
fn probe_preserves_nulls_booleans_array_order_and_unsigned_boundaries() {
    let mut report = report();
    let mut out = Vec::new();
    for latency in [0, i64::MAX as u64, i64::MAX as u64 + 1, u64::MAX] {
        report.latency_ms = latency;
        out.clear();
        let id =
            build_capabilities_probe_event(&mut out, "pool", "replica", None, &report).unwrap();
        let event = decoded(&out, id);
        assert_eq!(event["type_uid"], 600702);
        assert_eq!(event["device"]["uid"], report.endpoint);
        assert_eq!(event["dst_endpoint"]["hostname"], report.endpoint);
        assert_eq!(event.get("status_detail"), Some(&Value::Null));
        let fields = &event["unmapped"];
        assert_eq!(fields.get("error_code"), Some(&Value::Null));
        assert_eq!(fields["supported_encodings"], json!(["PROTO", "ASCII"]));
        assert_eq!(fields["has_proto"], true);
        assert_eq!(fields["openconfig_qos"], false);
        if latency > i64::MAX as u64 {
            assert_eq!(fields["latency_ms"], latency.to_string());
        } else {
            assert_eq!(fields["latency_ms"], latency);
        }
    }
    report.supported = false;
    report.error_code = Some("unsupported".into());
    report.error_detail = Some("missing model".into());
    out.clear();
    let id =
        build_capabilities_probe_event(&mut out, "pool", "replica", Some("unit"), &report).unwrap();
    let event = decoded(&out, id);
    assert_eq!(event["type_uid"], 600706);
    assert_eq!(event["device"]["uid"], "unit");
    assert_eq!(event["status_detail"], "missing model");
    assert_eq!(event["unmapped"]["error_code"], "unsupported");
    assert_eq!(
        event["message"],
        "gNMI Capabilities check failed on switch.example:9339: missing model"
    );
}

fn notification(
    out: &mut Vec<u8>,
    ns: u64,
    state: &str,
    attrs: &[(String, String)],
) -> Result<Uuid> {
    build_notification_ocsf_event(
        out,
        "pool",
        "replica",
        "unit",
        Some("dialout://[2001:db8::5]:9339"),
        OnChangeEventKind::InterfaceOperStatus,
        ns,
        state,
        attrs,
    )
}

#[hegel::test]
fn notification_preserves_text_time_and_input_observable_order(tc: TestCase) {
    let ns = tc.draw(gs::integers::<u64>().min_value(1_000_000));
    let state = tc.draw(gs::text().max_size(128));
    let interface = format!("link/{}", tc.draw(gs::text().max_size(128)));
    // More than the current projector's inline count, intentionally not sorted.
    let attrs = [
        ("neighbor".into(), "192.0.2.6".into()),
        ("zone".into(), String::new()),
        ("interface".into(), interface.clone()),
        ("alpha".into(), state.clone()),
        ("detail".into(), "synthetic".into()),
    ];
    let mut out = Vec::new();
    let id = notification(&mut out, ns, &state, &attrs).unwrap();
    let event = decoded(&out, id);
    assert_eq!(event["time"], ns / 1_000_000);
    assert_eq!(
        event["message"],
        format!("gNMI interface oper-status transition on unit: {state}")
    );
    assert_eq!(event["unmapped"]["state"], state);
    let fields = event["unmapped"]["attributes"].as_object().unwrap();
    assert_eq!(fields.len(), attrs.len());
    for (key, value) in &attrs {
        assert_eq!(fields[key], value.as_str());
    }
    let items = event["observables"].as_array().unwrap();
    let values: Vec<_> = items.iter().map(|v| v["value"].as_str().unwrap()).collect();
    assert_eq!(
        values,
        ["unit", "2001:db8::5", "9339", "192.0.2.6", &interface]
    );
}

#[test]
fn independent_events_with_the_same_device_timestamp_do_not_share_a_dedupe_id() {
    let mut out = Vec::new();
    let down = notification(&mut out, 5_000_000, "DOWN", &[]).unwrap();
    let offset = out.len();
    let up = notification(&mut out, 5_000_000, "UP", &[]).unwrap();
    assert_ne!(down, up);
    assert_eq!(decoded(&out[..offset], down)["time"], 5);
    assert_eq!(decoded(&out[offset..], up)["time"], 5);
}

#[test]
fn notification_kind_and_state_determine_class_activity_severity_and_status() {
    use OnChangeEventKind::*;
    for (kind, state, event_type, severity, status) in [
        (InterfaceOperStatus, "down", 400104, 3, 2),
        (InterfaceOperStatus, "UP", 400106, 1, 1),
        (BgpSessionState, "IDLE", 400103, 4, 2),
        (BgpSessionState, "ESTABLISHED", 400106, 1, 1),
        (HardwareDropWjh, "drop", 100802, 4, 2),
    ] {
        let mut out = Vec::new();
        let id = build_notification_ocsf_event(
            &mut out,
            "pool",
            "replica",
            "unit",
            None,
            kind,
            0,
            state,
            &[] as &[(&str, &str)],
        )
        .unwrap();
        let event = decoded(&out, id);
        assert_eq!(event["type_uid"], event_type);
        assert_eq!(event["class_uid"], event_type / 100);
        assert_eq!(event["category_uid"], event_type / 100_000);
        assert_eq!(event["activity_id"], event_type % 100);
        assert_eq!(event["severity_id"], severity);
        assert_eq!(event["status_id"], status);
    }
}

fn gap(out: &mut Vec<u8>, message: &str) -> Result<Uuid> {
    build_lifecycle_gap_event(
        out, "pool", "replica", "unit", None, 2, 3, 2, message, "overflow", 37,
    )
}

#[test]
fn exact_size_limit_is_per_event_and_failure_preserves_the_buffer() {
    const LIMIT: usize = 64 * 1024;
    let mut out = b"prefix".to_vec();
    let prefix = out.len();
    // Both message lengths use the same three-byte protobuf length prefix.
    let mut message = "a".repeat(LIMIT - 4096);
    gap(&mut out, &message).unwrap();
    message.push_str(&"b".repeat(LIMIT - (out.len() - prefix)));
    out.truncate(prefix);
    let id = gap(&mut out, &message).unwrap();
    assert_eq!(out.len(), prefix + LIMIT);
    assert_eq!(&out[..prefix], b"prefix");
    let event = decoded(&out[prefix..], id);
    assert_eq!(event["message"], message);
    assert_eq!(event["type_uid"], 100802);
    assert_eq!(event["unmapped"]["reason"], "overflow");
    assert_eq!(event["unmapped"]["dropped_points"], 37);
    let (saved, capacity) = (out.clone(), out.capacity());
    message.push('x');
    assert!(
        gap(&mut out, &message)
            .unwrap_err()
            .to_string()
            .contains("exceeds")
    );
    assert_eq!(out, saved);
    assert_eq!(out.capacity(), capacity);
}

#[test]
fn invalid_attributes_and_submillisecond_events_never_append_partial_bytes() {
    let mut out = b"prefix".to_vec();
    for (ns, keys, cause) in [
        (0, vec!["a", "z", "a"], "duplicate"),
        (0, vec!["valid", ""], "empty"),
        (999_999, vec![], "timestamp"),
    ] {
        let attrs: Vec<_> = keys
            .into_iter()
            .map(|k| (k.to_owned(), "value".into()))
            .collect();
        let err = notification(&mut out, ns, "UP", &attrs).unwrap_err();
        assert!(err.to_string().contains(cause), "{err}");
        assert_eq!(out, b"prefix");
    }
}

#[test]
fn prepared_inputs_and_reused_output_need_no_heap_traffic() {
    let report = report();
    let attrs = [
        ("neighbor".into(), "192.0.2.6".into()),
        ("interface".into(), "link/1".into()),
        ("component".into(), "module".into()),
        ("zone".into(), "example".into()),
    ];
    let mut out = Vec::new();
    let mut emit = || {
        out.clear();
        build_capabilities_probe_event(&mut out, "pool", "replica", None, &report).unwrap();
        out.clear();
        gap(&mut out, "stream paused").unwrap();
        out.clear();
        notification(&mut out, 2_000_000, "DOWN", &attrs).unwrap();
    };
    emit();
    sealed(emit);
}
