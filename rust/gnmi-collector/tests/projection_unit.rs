// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

use std::time::Duration;

use bytes::BytesMut;
use prost::Message;
use serviceradar_gnmi_collector::{
    batch::{BatchBuilder, BatchConfig, BatchPushError, HEADER_OVERHEAD, Route},
    gnmi::{
        Notification, Path as GnmiPath, PathElem, SubscribeResponse, TypedValue, Update,
        subscribe_response::Response as Body, typed_value::Value,
    },
    projection::{
        Leaf, MAX_FRAME_BYTES, MAX_INTERFACE_BYTES, Response, Sample, VisitOutcome, parse,
        valid_interface, visit,
    },
};
use serviceradar_metric_proto::{MetricBatch, MetricKind, MetricTemporality, MetricValueType};

fn frame(body: Body) -> Vec<u8> {
    SubscribeResponse {
        response: Some(body),
        ..Default::default()
    }
    .encode_to_vec()
}

fn make_update(interface: &str, leaf: &str, split: usize, value: Value) -> (GnmiPath, Update) {
    let mut elements = vec!["interfaces", "interface", "state"];
    if leaf != "mtu" {
        elements.push("counters");
    }
    elements.push(leaf);
    let mut elem: Vec<_> = elements
        .into_iter()
        .map(|name| PathElem {
            name: name.into(),
            ..Default::default()
        })
        .collect();
    elem[1].key.insert("name".into(), interface.into());
    let relative = elem.split_off(split);
    (
        GnmiPath {
            origin: "openconfig".into(),
            elem,
            ..Default::default()
        },
        Update {
            path: Some(GnmiPath {
                elem: relative,
                ..Default::default()
            }),
            val: Some(TypedValue { value: Some(value) }),
            ..Default::default()
        },
    )
}

fn observation(interface: &str, leaf: &str, split: usize, value: Value) -> Notification {
    let (prefix, update) = make_update(interface, leaf, split, value);
    Notification {
        timestamp: 1_800_000_000_000_000_123,
        prefix: Some(prefix),
        update: vec![update],
        ..Default::default()
    }
}

#[test]
fn projects_generated_frames_at_each_prefix_boundary() {
    for (leaf, name, value, depth) in [
        (Leaf::InOctets, "in-octets", 9_007_199_254_740_993, 5),
        (Leaf::OutOctets, "out-octets", u64::MAX, 5),
        (Leaf::Mtu, "mtu", 1500, 4),
    ] {
        for split in 0..=depth {
            let input = frame(Body::Update(observation(
                "test/1",
                name,
                split,
                Value::UintVal(value),
            )));
            assert_eq!(
                parse(&input),
                Ok(Response::Sample(Sample {
                    interface: "test/1",
                    leaf,
                    value,
                    timestamp_ns: 1_800_000_000_000_000_123,
                }))
            );
        }
    }
}

#[test]
fn rejects_ambiguous_identity_invalid_types_and_multi_update_in_single_parse() {
    let valid = observation("test/2", "mtu", 2, Value::UintVal(1500));
    let mut cases = vec![
        observation("test/2", "mtu", 2, Value::UintVal(65_536)),
        observation("test/2", "mtu", 2, Value::JsonVal(b"1500".to_vec())),
        Notification {
            timestamp: -1,
            ..valid.clone()
        },
        Notification {
            atomic: true,
            update: vec![valid.update[0].clone(), valid.update[0].clone()],
            ..valid.clone()
        },
    ];
    for key in [
        "",
        " test/2",
        "test/2\u{2003}",
        "*",
        "test\0",
        &"x".repeat(MAX_INTERFACE_BYTES + 1),
    ] {
        cases.push(observation(key, "mtu", 2, Value::UintVal(1500)));
    }
    let mut extra_key = valid.clone();
    extra_key.prefix.as_mut().unwrap().elem[1]
        .key
        .insert("other".into(), "x".into());
    cases.push(extra_key);
    let mut wrong_origin = valid.clone();
    wrong_origin.update[0].path.as_mut().unwrap().origin = "other".into();
    cases.push(wrong_origin);
    let mut wrong_target = valid;
    wrong_target.prefix.as_mut().unwrap().target = "other".into();
    cases.push(wrong_target);
    for case in cases {
        assert!(parse(&frame(Body::Update(case))).is_err());
    }
}

#[test]
fn control_frames_cannot_be_mistaken_for_samples() {
    let sync = frame(Body::SyncResponse(true));
    assert_eq!(parse(&sync), Ok(Response::Sync));
    assert!(parse(&frame(Body::SyncResponse(false))).is_err());
    let input = observation("test/3", "in-octets", 2, Value::UintVal(0));
    let mut ambiguous = frame(Body::Update(input.clone()));
    ambiguous.extend_from_slice(&sync);
    assert!(parse(&ambiguous).is_err());

    let mut delete_only = input.clone();
    delete_only.update.clear();
    delete_only.delete.push(GnmiPath::default());
    assert_eq!(
        parse(&frame(Body::Update(delete_only))),
        Err("unsupported delete notification")
    );

    let mut mixed = input;
    mixed.delete.push(GnmiPath::default());
    assert_eq!(
        parse(&frame(Body::Update(mixed))),
        Err("unsupported delete notification")
    );

    assert_eq!(
        parse(&[0x18, 0x01, 0x2a, 0x01, 0xff]),
        Err("unsupported gNMI extension")
    );

    // Reject protobuf StartGroup (wire type 3) and EndGroup (wire type 4).
    assert_eq!(parse(&[0x0b, 0x0c]), Err("unsupported protobuf group"));
    // Reject truncated/overflow varint.
    assert!(
        parse(&[
            0x18, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x02
        ])
        .is_err()
    );
}

#[test]
fn rejects_truncation_and_skips_unknown_fields() {
    let mut input = frame(Body::Update(observation(
        "test/4",
        "out-octets",
        3,
        Value::UintVal(12),
    )));
    for end in 0..input.len() {
        assert!(parse(&input[..end]).is_err());
    }
    input.extend_from_slice(&[0xa2, 0x06, 2, 0xff, 0xff]); // unknown field 100
    assert!(matches!(
        parse(&input),
        Ok(Response::Sample(Sample { value: 12, .. }))
    ));
    input.resize(MAX_FRAME_BYTES + 1, 0);
    assert_eq!(parse(&input), Err("oversized gNMI frame"));
}

#[test]
fn valid_interface_matches_reference_for_ascii_and_unicode() {
    let reference = |name: &str| {
        !name.is_empty()
            && name.len() <= MAX_INTERFACE_BYTES
            && name != "*"
            && name.trim() == name
            && !name.chars().any(char::is_control)
    };
    for b in 0u8..=127u8 {
        let ch = b as char;
        for s in [
            format!("{ch}"),
            format!("{ch}eth0"),
            format!("eth0{ch}"),
            format!("eth{ch}0"),
        ] {
            assert_eq!(valid_interface(&s), reference(&s), "mismatch on {s:?}");
        }
    }
    for s in [
        "uplink/é-界/1",
        "port\u{0085}1",
        "\u{0085}port",
        "port\u{00a0}",
        "\u{2003}port",
        "port\u{0080}1",
        "port\u{009f}1",
        "port\u{00a0}1",
        "port 1/0",
        " port",
        "port ",
        "*",
        "",
    ] {
        assert_eq!(valid_interface(s), reference(s), "mismatch on {s:?}");
    }
}

#[test]
fn visit_validates_multi_update_and_large_notifications_atomically() {
    // 3-update mixed-leaf notification with prefix on wire after updates.
    let (prefix, u0) = make_update("port/1", "in-octets", 3, Value::UintVal(101));
    let (_, u1) = make_update("port/1", "out-octets", 3, Value::UintVal(202));
    let (_, u2) = make_update("port/1", "mtu", 3, Value::UintVal(9000));
    let mut raw = Notification {
        timestamp: 1_800_000_000_000_000_500,
        update: vec![u0.clone(), u1.clone(), u2.clone()],
        atomic: true,
        ..Default::default()
    }
    .encode_to_vec();
    Notification {
        prefix: Some(prefix.clone()),
        ..Default::default()
    }
    .encode(&mut raw)
    .unwrap();
    let mut wrapped = vec![0x0a];
    prost::encoding::encode_varint(raw.len() as u64, &mut wrapped);
    wrapped.extend_from_slice(&raw);

    let mut seen = Vec::new();
    let outcome = visit(&wrapped, &mut |s| {
        seen.push((s.interface.to_owned(), s.leaf, s.value));
        Ok(())
    })
    .unwrap();
    assert_eq!(
        outcome,
        VisitOutcome::Samples {
            count: 3,
            atomic: true
        }
    );
    assert_eq!(
        seen,
        vec![
            ("port/1".into(), Leaf::InOctets, 101),
            ("port/1".into(), Leaf::OutOctets, 202),
            ("port/1".into(), Leaf::Mtu, 9000),
        ]
    );

    // Invalid last update must prevent ANY callback invocation (both <=64 and >64 paths).
    let (_, bad_mtu) = make_update("port/1", "mtu", 3, Value::UintVal(70_000));
    let bad_frame = frame(Body::Update(Notification {
        timestamp: 1_800_000_000_000_000_500,
        prefix: Some(prefix.clone()),
        update: vec![u0.clone(), u1.clone(), bad_mtu.clone()],
        atomic: true,
        ..Default::default()
    }));
    let mut called = 0usize;
    assert!(
        visit(&bad_frame, &mut |_| {
            called += 1;
            Ok(())
        })
        .is_err()
    );
    assert_eq!(called, 0);

    // >64 updates (70 valid) exercises the two-pass zero-alloc path.
    let mut many = Vec::with_capacity(70);
    for i in 0..70u64 {
        let (_, u) = make_update("port/1", "in-octets", 3, Value::UintVal(i));
        many.push(u);
    }
    let big_frame = frame(Body::Update(Notification {
        timestamp: 1_800_000_000_000_000_500,
        prefix: Some(prefix.clone()),
        update: many.clone(),
        atomic: false,
        ..Default::default()
    }));
    let mut values = Vec::new();
    let outcome = visit(&big_frame, &mut |s| {
        values.push(s.value);
        Ok(())
    })
    .unwrap();
    assert_eq!(
        outcome,
        VisitOutcome::Samples {
            count: 70,
            atomic: false
        }
    );
    assert_eq!(values, (0..70u64).collect::<Vec<_>>());

    // >64 updates with invalid tail must still invoke 0 callbacks.
    many.push(bad_mtu);
    let big_bad = frame(Body::Update(Notification {
        timestamp: 1_800_000_000_000_000_500,
        prefix: Some(prefix),
        update: many,
        atomic: false,
        ..Default::default()
    }));
    called = 0;
    assert!(
        visit(&big_bad, &mut |_| {
            called += 1;
            Ok(())
        })
        .is_err()
    );
    assert_eq!(called, 0);
}

#[test]
fn canonical_route_and_batch_builder_preserve_counter_precision_and_rollback() {
    let route = Route::new("rack.a", "reader+1", "device/7").unwrap();
    assert_eq!(
        route.subject(),
        "metrics.v1.b022.gnmi.cmFjay5h.cmVhZGVyKzE.ZGV2aWNlLzc"
    );
    let mut out = BytesMut::with_capacity(Route::MAX_BATCH_BYTES);
    for (leaf, name, value, kind) in [
        (
            Leaf::InOctets,
            "gnmi.interface.in_octets",
            9_007_199_254_740_993,
            MetricKind::Sum,
        ),
        (
            Leaf::OutOctets,
            "gnmi.interface.out_octets",
            u64::MAX,
            MetricKind::Sum,
        ),
        (Leaf::Mtu, "gnmi.interface.mtu", 1500, MetricKind::Gauge),
        (
            Leaf::InOctets,
            "gnmi.interface.in_octets",
            0,
            MetricKind::Sum,
        ),
    ] {
        let sample = Sample {
            leaf,
            interface: "port/1",
            value,
            timestamp_ns: 123_456_789,
        };
        route
            .encode(sample, "event-1", 123_456_790, 123_456_791, &mut out)
            .unwrap();
        let batch = MetricBatch::decode(&out[..]).unwrap();
        let [metric] = &batch.metrics[..] else {
            panic!("expected one metric")
        };
        assert_eq!(metric.name, name);
        assert_eq!(metric.kind(), kind);
        if kind == MetricKind::Sum {
            assert_eq!(metric.temporality(), MetricTemporality::Cumulative);
            assert!(metric.is_monotonic);
            assert_eq!(metric.counter_width, 64);
        } else {
            assert!(!metric.is_monotonic);
            assert_eq!(metric.counter_width, 0);
        }
        let [point] = &metric.points[..] else {
            panic!("expected one point")
        };
        assert_eq!(point.value, value as f64);
        assert_eq!(point.raw_value, value.to_string());
        assert_eq!(point.raw_value_type(), MetricValueType::Uint64);
        assert_eq!(point.attributes[0].key, "interface");
        assert_eq!(point.attributes[0].value, "port/1");
    }

    // BatchBuilder multi-leaf assembly + atomic rollback + clamped_to_payload.
    let cfg = BatchConfig {
        max_points: 3,
        max_bytes: 8 * 1024,
        max_age: Duration::from_millis(50),
    }
    .clamped_to_payload(4096);
    assert_eq!(cfg.max_bytes, 4096 - HEADER_OVERHEAD);

    let mut builder = BatchBuilder::new(&route, cfg);
    let s1 = Sample {
        leaf: Leaf::InOctets,
        interface: "port/1",
        value: 10,
        timestamp_ns: 100,
    };
    let s2 = Sample {
        leaf: Leaf::Mtu,
        interface: "port/1",
        value: 1500,
        timestamp_ns: 100,
    };
    builder.push(s1, 110).unwrap();
    let cp = builder.begin_group();
    builder.push(s2, 111).unwrap();
    builder.push(s1, 111).unwrap();
    assert_eq!(builder.push(s2, 111), Err(BatchPushError::Full));
    builder.rollback_group(cp);
    assert_eq!(builder.len(), 1);
    assert_eq!(builder.first_received_ns(), Some(110));

    let mut multi_out = BytesMut::with_capacity(cfg.max_bytes);
    builder.push(s2, 112).unwrap();
    let count = builder
        .finish(&route, "batch-ml", 120, &mut multi_out)
        .unwrap();
    assert_eq!(count, 2);
    assert!(builder.is_empty());
    let decoded = MetricBatch::decode(&multi_out[..]).unwrap();
    assert_eq!(decoded.metrics.len(), 2);
    assert_eq!(decoded.metrics[0].name, "gnmi.interface.in_octets");
    assert_eq!(decoded.metrics[1].name, "gnmi.interface.mtu");
    assert_eq!(decoded.ingress_timestamp_unix_nano, 110);
    assert_eq!(decoded.emitted_at_unix_nano, 120);

    // Oversized check on empty batch.
    let tiny = BatchConfig {
        max_points: 4,
        max_bytes: 10,
        max_age: Duration::from_millis(50),
    };
    let mut tiny_builder = BatchBuilder::new(&route, tiny);
    assert_eq!(tiny_builder.push(s1, 1), Err(BatchPushError::Oversized));

    // Max envelope & short buffer safety.
    let id = "x".repeat(128);
    let interface = "a".repeat(MAX_INTERFACE_BYTES);
    let max_route = Route::new(&id, &id, &id).unwrap();
    let max_sample = Sample {
        leaf: Leaf::OutOctets,
        interface: &interface,
        value: u64::MAX,
        timestamp_ns: i64::MAX as u64,
    };
    max_route
        .encode(max_sample, &id, u64::MAX, u64::MAX, &mut out)
        .unwrap();
    let mut short = BytesMut::with_capacity(out.len() - 1);
    short.extend_from_slice(b"stale");
    assert!(
        max_route
            .encode(max_sample, &id, u64::MAX, u64::MAX, &mut short)
            .is_err()
    );
    assert!(short.is_empty());
}
