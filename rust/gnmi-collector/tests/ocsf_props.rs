// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

//! Hegel property/fuzz tests for `ocsf::JsonWriter` RFC 8259 encoding and UUIDv7 monotonicity.

use bytes::BytesMut;
use hegel::{TestCase, generators as gs};
use serde_json::Value;
use serviceradar_gnmi_collector::{
    config::{CapabilitiesReport, OnChangeEventKind},
    ocsf::{
        OCSF_EVENT_SUBJECT, OCSF_VERSION, OcsfIdGenerator,
        build_notification_ocsf_event_with_id_gen, write_capabilities_probe_event,
        write_lifecycle_gap_event, write_notification_ocsf_event,
    },
};
use uuid::Uuid;

fn draw_json_adversarial_str(tc: &TestCase) -> String {
    match tc.draw(gs::integers::<u8>().max_value(4)) {
        0 => String::new(),
        1 => {
            // Mix quotes, backslashes, every ASCII control byte 0x00..=0x1F, and DEL.
            let len = tc.draw(gs::integers::<usize>().min_value(1).max_value(32));
            let mut s = String::with_capacity(len);
            for _ in 0..len {
                let ch = match tc.draw(gs::integers::<u8>().max_value(4)) {
                    0 => '"',
                    1 => '\\',
                    2 => char::from(tc.draw(gs::integers::<u8>().max_value(0x1f))),
                    3 => '\x7f',
                    _ => char::from(tc.draw(gs::integers::<u8>().min_value(0x20).max_value(0x7e))),
                };
                s.push(ch);
            }
            s
        }
        2 => {
            // Multibyte Unicode + emoji + line separators.
            let extra = tc.draw(gs::text().max_size(32));
            format!("é界🚀\u{2028}\u{2029}\"{extra}\\")
        }
        3 => tc.draw(gs::text().max_size(64)),
        _ => match tc.draw(gs::integers::<u8>().max_value(3)) {
            0 => "192.0.2.10:6030".into(),
            1 => "dialout://[2001:db8::1]:9339".into(),
            2 => "dialout://switch-01.example:6030".into(),
            _ => "   ".into(),
        },
    }
}

fn draw_i32_boundary(tc: &TestCase) -> i32 {
    match tc.draw(gs::integers::<u8>().max_value(5)) {
        0 => i32::MIN,
        1 => -1,
        2 => 0,
        3 => 1,
        4 => i32::MAX,
        _ => tc.draw(gs::integers::<i32>()),
    }
}

fn draw_u64_boundary(tc: &TestCase) -> u64 {
    match tc.draw(gs::integers::<u8>().max_value(4)) {
        0 => 0,
        1 => 1,
        2 => u64::MAX,
        3 => (1u64 << 48) - 2,
        _ => tc.draw(gs::integers::<u64>()),
    }
}

fn assert_rfc9562_uuidv7(id_str: &str) -> Uuid {
    assert_eq!(id_str.len(), 36, "UUIDv7 must be 36 ASCII bytes");
    for (i, b) in id_str.bytes().enumerate() {
        if matches!(i, 8 | 13 | 18 | 23) {
            assert_eq!(b, b'-', "missing hyphen at {i}");
        } else {
            assert!(
                b.is_ascii_digit() || matches!(b, b'a'..=b'f'),
                "non-lowercase hex at {i}: {b:#x}"
            );
        }
    }
    let parsed = Uuid::parse_str(id_str).expect("valid UUID syntax");
    let raw = parsed.as_bytes();
    assert_eq!(raw[6] >> 4, 0b0111, "RFC 9562 version must be 7");
    assert_eq!(raw[8] >> 6, 0b10, "RFC 9562 variant must be 10xx");
    parsed
}

#[hegel::test]
fn notification_ocsf_event_round_trips_rfc8259_json(tc: TestCase) {
    let seed = tc.draw(gs::integers::<u64>());
    let mut id_gen = OcsfIdGenerator::from_seed(seed);
    let pool_id = draw_json_adversarial_str(&tc);
    let replica_id = draw_json_adversarial_str(&tc);
    let device_uid = draw_json_adversarial_str(&tc);
    let endpoint = tc
        .draw(gs::booleans())
        .then(|| draw_json_adversarial_str(&tc));
    let kind = match tc.draw(gs::integers::<u8>().max_value(2)) {
        0 => OnChangeEventKind::InterfaceOperStatus,
        1 => OnChangeEventKind::BgpSessionState,
        _ => OnChangeEventKind::HardwareDropWjh,
    };
    let ts_ns = match tc.draw(gs::integers::<u8>().max_value(3)) {
        0 => 0,
        1 => 1_800_000_000_000_000_000,
        2 => u64::MAX,
        _ => tc.draw(gs::integers::<u64>()),
    };
    let value = draw_json_adversarial_str(&tc);
    let attr_count = tc.draw(gs::integers::<usize>().min_value(0).max_value(6));
    let mut owned_attrs = Vec::with_capacity(attr_count);
    for i in 0..attr_count {
        let key = if i == 0 {
            "interface".to_owned()
        } else if i == 1 {
            "neighbor".to_owned()
        } else {
            format!("k{i}_{}", draw_json_adversarial_str(&tc))
        };
        owned_attrs.push((key, draw_json_adversarial_str(&tc)));
    }
    let attr_refs: Vec<(&str, &str)> = owned_attrs
        .iter()
        .map(|(k, v)| (k.as_str(), v.as_str()))
        .collect();

    let mut out = BytesMut::with_capacity(1024);
    write_notification_ocsf_event(
        &mut out,
        &mut id_gen,
        &pool_id,
        &replica_id,
        &device_uid,
        endpoint.as_deref(),
        kind,
        ts_ns,
        &value,
        &attr_refs,
    );

    let parsed: Value = serde_json::from_slice(&out).expect("OCSF notification must be valid JSON");
    assert_rfc9562_uuidv7(parsed["id"].as_str().expect("id string"));
    assert_eq!(parsed["log_name"], OCSF_EVENT_SUBJECT);
    assert_eq!(parsed["metadata"]["version"], OCSF_VERSION);
    assert_eq!(parsed["metadata"]["product"]["uid"], replica_id);
    assert_eq!(parsed["metadata"]["extensions"][0]["uid"], pool_id);
    assert_eq!(parsed["device"]["uid"], device_uid);
    assert_eq!(parsed["status_detail"], value);
    assert_eq!(parsed["unmapped"]["pool_id"], pool_id);
    assert_eq!(parsed["unmapped"]["replica_id"], replica_id);
    assert_eq!(parsed["unmapped"]["state"], value);
    for (k, v) in &owned_attrs {
        assert_eq!(parsed["unmapped"]["attributes"][k.as_str()], v.as_str());
    }
    if ts_ns != 0 {
        assert_eq!(parsed["time"], ts_ns / 1_000_000);
    }
}

#[hegel::test]
fn capabilities_and_lifecycle_ocsf_events_round_trip_rfc8259_json(tc: TestCase) {
    let seed = tc.draw(gs::integers::<u64>());
    let mut id_gen = OcsfIdGenerator::from_seed(seed);
    let pool_id = draw_json_adversarial_str(&tc);
    let replica_id = draw_json_adversarial_str(&tc);
    let device_uid = draw_json_adversarial_str(&tc);
    let endpoint = draw_json_adversarial_str(&tc);
    let enc_count = tc.draw(gs::integers::<usize>().min_value(0).max_value(4));
    let mut encodings = Vec::with_capacity(enc_count);
    for _ in 0..enc_count {
        encodings.push(draw_json_adversarial_str(&tc));
    }
    let error_code = tc
        .draw(gs::booleans())
        .then(|| draw_json_adversarial_str(&tc));
    let error_detail = tc
        .draw(gs::booleans())
        .then(|| draw_json_adversarial_str(&tc));
    let latency_ms = draw_u64_boundary(&tc);
    let supported = tc.draw(gs::booleans());
    let report = CapabilitiesReport {
        endpoint: endpoint.clone(),
        supported,
        has_proto: tc.draw(gs::booleans()),
        openconfig_interfaces_supported: tc.draw(gs::booleans()),
        openconfig_qos: tc.draw(gs::booleans()),
        openconfig_platform_transceiver: tc.draw(gs::booleans()),
        wjh_supported: tc.draw(gs::booleans()),
        supported_encodings: encodings.clone(),
        supported_models: vec![],
        gnmi_version: draw_json_adversarial_str(&tc),
        latency_ms,
        error_code: error_code.clone(),
        error_detail: error_detail.clone(),
    };

    let mut out = BytesMut::with_capacity(1024);
    write_capabilities_probe_event(
        &mut out,
        &mut id_gen,
        &pool_id,
        &replica_id,
        Some(&device_uid),
        &report,
    );
    let cap_val: Value = serde_json::from_slice(&out).expect("OCSF 6007 must be valid JSON");
    assert_rfc9562_uuidv7(cap_val["id"].as_str().expect("id"));
    assert_eq!(cap_val["class_uid"], 6007);
    assert_eq!(cap_val["category_uid"], 6);
    assert_eq!(cap_val["device"]["uid"], device_uid);
    assert_eq!(cap_val["device"]["name"], endpoint);
    assert_eq!(cap_val["dst_endpoint"]["hostname"], endpoint);
    assert_eq!(cap_val["unmapped"]["latency_ms"], latency_ms);
    assert_eq!(cap_val["unmapped"]["gnmi_version"], report.gnmi_version);
    assert_eq!(
        cap_val["unmapped"]["supported_encodings"],
        serde_json::json!(encodings)
    );
    match &error_code {
        Some(ec) => assert_eq!(cap_val["unmapped"]["error_code"], ec.as_str()),
        None => assert!(cap_val["unmapped"]["error_code"].is_null()),
    }
    match &error_detail {
        Some(ed) => assert_eq!(cap_val["status_detail"], ed.as_str()),
        None => assert!(cap_val["status_detail"].is_null()),
    }

    let activity_id = draw_i32_boundary(&tc);
    let severity_id = draw_i32_boundary(&tc);
    let status_id = draw_i32_boundary(&tc);
    let message = draw_json_adversarial_str(&tc);
    let reason = draw_json_adversarial_str(&tc);
    let dropped_points = match tc.draw(gs::integers::<u8>().max_value(2)) {
        0 => 0,
        1 => usize::MAX,
        _ => tc.draw(gs::integers::<usize>()),
    };

    out.clear();
    write_lifecycle_gap_event(
        &mut out,
        &mut id_gen,
        &pool_id,
        &replica_id,
        &device_uid,
        Some(&endpoint),
        activity_id,
        severity_id,
        status_id,
        &message,
        &reason,
        dropped_points,
    );
    let gap_val: Value = serde_json::from_slice(&out).expect("OCSF 1008 must be valid JSON");
    assert_rfc9562_uuidv7(gap_val["id"].as_str().expect("id"));
    assert_eq!(gap_val["class_uid"], 1008);
    assert_eq!(gap_val["category_uid"], 1);
    assert_eq!(gap_val["activity_id"], activity_id);
    assert_eq!(
        gap_val["type_uid"],
        i64::from(1008) * 100 + i64::from(activity_id)
    );
    assert_eq!(gap_val["severity_id"], severity_id);
    assert_eq!(gap_val["status_id"], status_id);
    assert_eq!(gap_val["message"], message);
    assert_eq!(gap_val["status_detail"], reason);
    assert_eq!(gap_val["unmapped"]["reason"], reason);
    assert_eq!(gap_val["unmapped"]["dropped_points"], dropped_points as u64);
}

#[hegel::test]
fn uuidv7_generator_is_rfc9562_valid_and_strictly_monotonic(tc: TestCase) {
    let seed = tc.draw(gs::integers::<u64>());
    let mut id_gen = OcsfIdGenerator::from_seed(seed);
    let steps = tc.draw(gs::integers::<usize>().min_value(16).max_value(256));
    // Stay within RFC 9562 48-bit millisecond range with headroom for counter rollovers.
    let mut ts_ms = tc.draw(
        gs::integers::<u64>()
            .min_value(0)
            .max_value((1u64 << 48) - 1024),
    );
    let mut buf = [0u8; 36];
    let mut prev_str = String::new();
    let mut prev_bytes = [0u8; 16];

    for i in 0..steps {
        match tc.draw(gs::integers::<u8>().max_value(3)) {
            0 => {} // same-ms burst
            1 => ts_ms = ts_ms.saturating_sub(tc.draw(gs::integers::<u64>().max_value(50))), // backwards jump
            _ => ts_ms = ts_ms.saturating_add(tc.draw(gs::integers::<u64>().max_value(5))),
        }
        let cur_str = id_gen.next_uuidv7_into(ts_ms, &mut buf).to_owned();
        let cur_uuid = assert_rfc9562_uuidv7(&cur_str);
        let cur_bytes = *cur_uuid.as_bytes();
        if i > 0 {
            assert!(
                cur_str > prev_str,
                "UUIDv7 string regressed at {i}: {cur_str} <= {prev_str}"
            );
            assert!(
                cur_bytes > prev_bytes,
                "UUIDv7 bytes regressed at {i}: {cur_bytes:?} <= {prev_bytes:?}"
            );
        }
        prev_str = cur_str;
        prev_bytes = cur_bytes;
    }

    let mut pb_gen = OcsfIdGenerator::from_seed(seed);
    let mut pb_out = Vec::new();
    let mut prev_pb = Uuid::nil();
    let mut pb_ms = tc.draw(
        gs::integers::<u64>()
            .min_value(1)
            .max_value((1u64 << 48) - 1024),
    );
    for i in 0..steps.min(32) {
        match tc.draw(gs::integers::<u8>().max_value(3)) {
            0 => {}
            1 => {
                pb_ms = pb_ms
                    .saturating_sub(tc.draw(gs::integers::<u64>().max_value(50)))
                    .max(1)
            }
            _ => pb_ms = pb_ms.saturating_add(tc.draw(gs::integers::<u64>().max_value(5))),
        }
        pb_out.clear();
        let id = build_notification_ocsf_event_with_id_gen(
            &mut pb_out,
            &mut pb_gen,
            "pool",
            "rep",
            "dev",
            None,
            OnChangeEventKind::InterfaceOperStatus,
            pb_ms.saturating_mul(1_000_000),
            "DOWN",
            &[],
        )
        .expect("valid protobuf OCSF event");
        let id_str = id.to_string();
        assert_rfc9562_uuidv7(&id_str);
        if i > 0 {
            assert!(
                id > prev_pb,
                "protobuf UUIDv7 regressed at {i}: {id} <= {prev_pb}"
            );
        }
        prev_pb = id;
    }
}
